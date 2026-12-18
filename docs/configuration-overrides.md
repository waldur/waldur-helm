# Additional settings overrides, feature flags, and custom roles

The chart exposes a dedicated value for most commonly configured
admin-configurable runtime settings (`waldur.support`,
`waldur.marketplace.countries`, `waldur.mail`, and so on) and most feature
flags (`waldur.features`). For anything not covered by a dedicated value, use
the generic escape hatches below instead of running a separate one-off job.

## Arbitrary settings overrides

`waldur.settingsOverrides` is a free-form map of
[runtime setting](https://github.com/waldur/waldur-mastermind/blob/develop/src/waldur_core/server/constance_settings.py)
names to values:

```yaml
waldur:
  settingsOverrides:
    SCIM_INBOUND_ENABLED: true
    OIDC_MATCHMAKING_BY_EMAIL: true
    WALDUR_AUTH_SOCIAL_ROLE_CLAIM: "roles"
    SERVICE_ACCESS_MODE: "both"
    MARKETPLACE_LANDING_PAGE: "Catalog"
    DISCLAIMER_AREA_TEXT: "Internal use only"
    ATLASSIAN_DEFAULT_OFFERING_ISSUE_TYPE: "Service Request"
    USER_ACTIONS_DEFAULT_EXPIRATION_REMINDERS: [30, 14, 7, 1]
```

Like `waldur.marketplace.countries`, these values are applied by the
`init-whitelabeling` post-install/post-upgrade hook: the chart becomes the
source of truth and reapplies the value on every `helm upgrade`. Mastermind
locks such settings, so the admin UI shows them as managed by the deployment
and refuses changes that the next upgrade would revert. Removing a key from
`settingsOverrides` hands the setting back to administrators with its current
value.

## Arbitrary Django settings

`waldur.settingsOverrides` reaches only the settings administrators can change
at runtime. Django settings, which are read once at startup, come from
`override.conf.py`, which the chart generates. For a Django setting that no
dedicated value covers, `waldur.extraSettings` takes a fragment of Python and
appends it to the end of that file:

```yaml
waldur:
  extraSettings: |
    SESSION_COOKIE_AGE = 8 * 60 * 60
```

The fragment is copied verbatim. Helm does not evaluate it as a template, so
`{{ }}`, f-strings and dict literals need no escaping, and values from
`values.yaml` cannot be referenced in it. It runs after every setting the
chart generates, so it can also change those settings. Use it only when no
dedicated value exists, since a setting set this way is no longer kept in
step with the chart.

### Example: an LDAP directory not laid out like FreeIPA

With `LDAP` in `waldur.authMethods`, the chart configures django-auth-ldap
for a FreeIPA layout: users are bound as `uid=<username>,<waldur.ldap.userDN>`,
and groups are `groupOfNames` entries under `cn=groups,<waldur.ldap.baseDN>`.
For Active Directory, find users by search and read group membership the AD
way:

```yaml
waldur:
  authMethods:
    - LOCAL_SIGNIN
    - LDAP
  ldap:
    host: "ldaps://ad.example.org"
    baseDN: "dc=example,dc=org"
    userDN: "ou=people,dc=example,dc=org"
    passwordExistingSecret:
      name: waldur-ldap
      key: password
  extraSettings: |
    from django_auth_ldap.config import ActiveDirectoryGroupType

    # Active Directory answers searches from the domain root with referrals,
    # which python-ldap would otherwise follow anonymously and fail on.
    AUTH_LDAP_CONNECTION_OPTIONS = {ldap.OPT_REFERRALS: 0}

    # Search for the user rather than building the DN from a template.
    AUTH_LDAP_USER_DN_TEMPLATE = None
    AUTH_LDAP_USER_SEARCH = LDAPSearch(
        AUTH_LDAP_USER_BASE, ldap.SCOPE_SUBTREE, "(sAMAccountName=%(user)s)"
    )
    # The chart builds the bind DN as uid=<waldur.ldap.user>,<userDN>, so
    # waldur.ldap.user is left unset and the full DN is given here instead.
    AUTH_LDAP_BIND_DN = "cn=waldur-bind,ou=service,dc=example,dc=org"

    AUTH_LDAP_GROUP_BASE = "ou=groups," + AUTH_LDAP_BASE
    AUTH_LDAP_GROUP_SEARCH = LDAPSearch(
        AUTH_LDAP_GROUP_BASE, ldap.SCOPE_SUBTREE, "(objectClass=group)"
    )
    AUTH_LDAP_GROUP_TYPE = ActiveDirectoryGroupType()
    AUTH_LDAP_USER_FLAGS_BY_GROUP = {
        "is_staff": "cn=waldur-admins," + AUTH_LDAP_GROUP_BASE,
        "is_support": "cn=waldur-support," + AUTH_LDAP_GROUP_BASE,
    }
```

The chart's LDAP block already imports `ldap` and `LDAPSearch` and defines
`AUTH_LDAP_BASE` and `AUTH_LDAP_USER_BASE`, which the fragment reuses. Without
`LDAP` in `waldur.authMethods` that block is not rendered, so the fragment
must import and define what it uses itself. The
[django-auth-ldap documentation](https://django-auth-ldap.readthedocs.io/en/latest/)
lists the available settings.

### Secrets

The fragment is stored in a ConfigMap, so do not write secrets into it. Put
them in a Secret, expose it to the pods with `api.extraEnvVarsSecret`,
`worker.extraEnvVarsSecret`, `beat.extraEnvVarsSecret` and, with Matrix chat,
`matrixChat.bot.extraEnvVarsSecret`, and read them with `os.environ.get`:

```yaml
api:
  extraEnvVarsSecret: waldur-extra-settings
worker:
  extraEnvVarsSecret: waldur-extra-settings
beat:
  extraEnvVarsSecret: waldur-extra-settings
matrixChat:
  bot:
    extraEnvVarsSecret: waldur-extra-settings
waldur:
  extraSettings: |
    SOME_API_TOKEN = os.environ.get("SOME_API_TOKEN", "")
```

The MCP server, the web shell, the init jobs and the SAML2 metadata sync
cron job also load `override.conf.py`, but have no such setting, so the
variable is unset there. Always give `os.environ.get` a default:
`os.environ["NAME"]` raises `KeyError` in those pods and stops them from
starting.

Pods read these variables only when they start. Changing the Secret does not
change `override.conf.py`, so it does not restart them (see below): after
rotating a value, restart the Deployments that use it, for example
`kubectl rollout restart deployment/waldur-mastermind-api`, and likewise for
the worker, beat and Matrix bot.

### When it goes wrong, and rollout

Every Waldur pod executes the fragment at startup. A syntax error or an
exception in it stops all of them from starting; the error names
`/etc/waldur/override.conf.py`. Check the syntax by rendering the file and
compiling it before you upgrade:

```bash
helm template waldur waldur/waldur -f my-values.yaml \
  --show-only templates/config-override.yaml \
  | yq e '.data."override.conf.py"' - > override.conf.py
python3 -m py_compile override.conf.py
```

Compiling does not run the file, so it does not catch a `NameError` or an
`ImportError`. The likeliest one is using `ldap` or `LDAPSearch` without
`LDAP` in `waldur.authMethods`, when the chart's LDAP block, which imports
them, is not rendered. `pyflakes override.conf.py` reports the names a
fragment uses without defining or importing them; names it reports that
mastermind's base settings define, such as `WALDUR_CORE`, are fine.

The Deployments that load `override.conf.py` carry a checksum of it, so a
`helm upgrade` that changes the fragment restarts them, and a broken fragment
shows up as failing pods during that upgrade rather than at some later
restart. Upgrade with `--wait` (or `--atomic`, which also rolls back) so that
Helm reports those pods failing; without it the upgrade reports success
whatever the pods do. The API and the workers keep their old pods until new
ones are ready, but the scheduler (beat), the Matrix bot and the web shell
are replaced by stopping the old pod first, so they are down until the
fragment is fixed or the release is rolled back with
`helm rollback <release>`.

## Arbitrary feature flags

`waldur.featureFlags` is a free-form map of dotted `"section.key"` feature
names (the same keys accepted by the `load_features` management command) to
booleans:

```yaml
waldur:
  featureFlags:
    marketplace.conceal_offering_pricing_tab_in_public_view: true
    support.pricelist: true
    invitations.show_service_accounts: true
    project.estimated_cost: false
```

Unlike `waldur.settingsOverrides`, these are merged into `features.json` and applied
on every pod start, so there is no separate job to run or clean up. This also
lets you override the handful of flags the chart otherwise hardcodes, such as
`project.estimated_cost` (defaults to `true`).

Listing `billing` in `waldur.features` sets `customer.show_invoices_with_vat`,
so the portal shows costs with VAT included and monthly invoices instead of
accounting records. Set `customer.show_invoices_with_vat: false` in
`featureFlags` to keep accounting records while still using the invoice issuer
details that `billing` configures.

## Custom roles

`waldur.customRoleDescriptions` and `waldur.customRolePermissions` let you
tweak the description or add/drop individual permissions on the built-in
roles (`CUSTOMER.OWNER`, `PROJECT.ADMIN`, and so on). For a role that isn't
one of the built-in ones at all, use `waldur.customRoles` instead — a list of
full role definitions:

```yaml
waldur:
  customRoles:
    - role: CUSTOMER.AUDITOR
      scope: customer
      description: "Read-only auditor"
      permissions:
        - CUSTOMER.LIST_USERS
        - PROJECT.LIST
```

`scope` is one of the `TYPE_MAP` keys in waldur-mastermind's
`waldur_core/permissions/enums.py` (`customer`, `service_provider`,
`call_organizer`, `project`, `offering`, `resource`, `resource_project`,
`call`, `proposal`) — the chart rejects the render if it isn't. Unlike the
add/drop deltas above, `permissions` here is the role's *complete* permission
list, since there's no built-in baseline to diff against — and each name is
taken as given: a misspelled permission is silently dropped rather than
rejected, since it isn't validated against `PermissionEnum`.

This requires a waldur-mastermind image whose `initdb` step loads
`custom-roles.yaml`, shipped from `8.1.3-rc.11`; earlier images render the
value but nothing consumes it.

**Reusing a built-in role's name** (e.g. `CUSTOMER.OWNER`) is also valid, and
is how you fully replace that role's permission set rather than adding to
it — `custom-roles.yaml` is imported right after the built-in `permissions.yaml`,
so your list wins. This is a one-way handover: any permission mastermind
adds to that role in a later release is loaded and then immediately
overwritten again by your list on every deployment, until you add it
yourself.

**Removing an entry does not delete or deactivate the role.** A role loaded
this way is a system role, so the API won't delete or rename it, and there's
no equivalent of `drop_stale_permissions` for roles — it just stops being
managed. Set `is_active: false` on the entry instead (requires a
waldur-mastermind image with waldur/waldur-mastermind!6317 — earlier images
silently ignore `is_active: false`).

## Offerings

`waldur.offerings` declares marketplace offerings the deployment owns. The
chart mounts the list as `/etc/waldur/offerings.yaml` into the `initdb` init
container of the beat pod, and `initdb` loads it: an offering is created when
an entry is added and updated when its entry changes. Changing the list
restarts beat, so the change is loaded by the `helm upgrade` that brings it.

```yaml
waldur:
  offerings:
    - uuid: "f3000000000000000000000000000001"
      provider:
        slug: hpc-centre
        name: HPC Centre
      category: HPC
      state: active
      document:
        offering:
          name: Batch compute
          type: Marketplace.Basic
        components:
          - type: cpu
            name: CPU
            billing_type: usage
            measured_unit: hours
        plans:
          - name: Default
            unit: month
            components:
              - component_type: cpu
                price: 0.5
  offeringsPrune: none
```

Quote each `uuid`: one made of digits alone is otherwise read as a number. To
start from offerings that exist, run `waldur export_offerings` in a mastermind
pod and put the entries it writes under `waldur.offerings`. The keys of an
entry are described in waldur-mastermind's
[Offering Catalog File](https://docs.waldur.com/latest/admin-guide/mastermind-configuration/offering-catalog/).

`waldur.offeringsPrune` says what happens to an offering the list loaded once
its entry is gone, or says `state: absent`:

| Value | What happens |
|-------|--------------|
| `none` (default) | The load reports it and changes nothing. |
| `archive` | The offering is archived: it takes no new orders, and its resources keep running and billing. |
| `delete` | The offering is deleted when no resource ever used it, and archived otherwise. |

- **Emptying the list withdraws nothing.** With no entries the chart mounts no
  file and `initdb` loads nothing. To withdraw the last offering, leave its
  entry with `state: absent` and set `offeringsPrune`.
- **Do not put secrets in an entry.** The list is stored in a ConfigMap, and
  the loader ignores `secret_options`, so the chart rejects an entry that has
  them; set them in the portal.
- **Size.** A ConfigMap holds at most 1 MiB, so leave out screenshots and files
  (`export_offerings` does, unless it is run with `--include-media`).
- A bad entry is reported in the `waldur-mastermind-migrate` container's log
  and the others load; the deployment goes on.

This requires a waldur-mastermind image newer than `8.1.5-rc.13` and
`waldur.initdbEnabled: true`; an earlier image ignores the file.
