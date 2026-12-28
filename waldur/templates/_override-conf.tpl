{{- /*
  The body of override.conf.py, indented for the ConfigMap's block scalar.
  A named template rather than inline in config-override.yaml so that the
  Deployments that mount the file can hash it (checksum/override-config)
  and roll when it changes.
*/}}
{{- define "waldur.overrideConf" }}
    #
    # Configuration for Waldur plugins
    #
    # Django
    #

    import os
    from datetime import timedelta
    from urllib.parse import quote_plus

    SECRET_KEY = os.environ.get('GLOBAL_SECRET_KEY')

    DATABASES = {
        'default': {
            'ENGINE': 'django.db.backends.postgresql',
            'NAME': os.environ.get('POSTGRESQL_NAME'),
            'HOST': os.environ.get('POSTGRESQL_HOST'),
            'PORT': os.environ.get('POSTGRESQL_PORT'),
            'USER': os.environ.get('POSTGRESQL_USER'),
            'PASSWORD': os.environ.get('POSTGRESQL_PASSWORD'),
            'DISABLE_SERVER_SIDE_CURSORS': {{ if eq (.Values.externalDB.disableServerSideCursors | toString) "true" }}True{{ else }}False{{ end }},
            'OPTIONS': {
                'prepare_threshold': None,
            },
        },
    }

    {{- if .Values.readonlyDB.enabled }}
    # connection intended for /api/query/ requests
    DATABASES['readonly'] = {
        'ENGINE': 'django.db.backends.postgresql',
        'NAME': os.environ.get('POSTGRESQL_NAME'),
        'HOST': os.environ.get('POSTGRESQL_HOST'),
        'PORT': os.environ.get('POSTGRESQL_PORT'),
        'USER': os.environ.get('POSTGRESQL_READONLY_USER'),
        'PASSWORD': os.environ.get('POSTGRESQL_READONLY_PASSWORD'),
        'OPTIONS': {
            'options': '-c default_transaction_read_only=on'
        }
    }
    {{- end }}

    {{- if .Values.readonlyDBReplica.enabled }}
    DATABASES['read_db'] = {
        'ENGINE': 'django.db.backends.postgresql',
        'NAME': os.environ.get('POSTGRESQL_NAME'),
        'HOST': "{{ .Values.readonlyDBReplica.replicaHost }}",
        'PORT': os.environ.get('POSTGRESQL_PORT'),
        'USER': os.environ.get('POSTGRESQL_USER'),
        'PASSWORD': os.environ.get('POSTGRESQL_PASSWORD'),
        'DISABLE_SERVER_SIDE_CURSORS': {{ if eq (.Values.externalDB.disableServerSideCursors | toString) "true" }}True{{ else }}False{{ end }},
        'OPTIONS': {
            'prepare_threshold': None,
        },
    }
    DATABASE_ROUTERS = [
    'waldur_core.core.database_routers.ReadOnlyReplicaRouter',
    ]
    {{- end }}

    CACHES = {
        'default': {
            'BACKEND': 'django.core.cache.backends.db.DatabaseCache',
            'LOCATION': 'waldur_cache',
            'OPTIONS': {
                'MAX_ENTRIES': {{ .Values.waldur.cacheMaxEntries | default 100000 | int }},
            },
        }
    }

    rabbitmq_host = os.environ.get('RABBITMQ_HOSTNAME')
    rabbitmq_port = 5672
    rabbitmq_username = os.environ.get('RABBITMQ_USERNAME')
    rabbitmq_password = os.environ.get('RABBITMQ_PASSWORD')

    CELERY_BROKER_URL = f"amqp://{quote_plus(rabbitmq_username)}:{quote_plus(rabbitmq_password)}@{rabbitmq_host}:{rabbitmq_port}"

    postgresql_host = os.environ.get('POSTGRESQL_HOST')
    postgresql_port = os.environ.get('POSTGRESQL_PORT')
    postgresql_user = os.environ.get('POSTGRESQL_USER')
    postgresql_password = os.environ.get('POSTGRESQL_PASSWORD')
    postgresql_name = '{{ .Values.celery.resultDatabase | default "celery_results" }}'

    {{- if .Values.readonlyDBReplica.enabled }}
    # Force Celery to use primary database when read replica is enabled
    CELERY_RESULT_BACKEND = f'db+postgresql+psycopg://{quote_plus(postgresql_user)}:{quote_plus(postgresql_password)}@{postgresql_host}:{postgresql_port}/{postgresql_name}?target_session_attrs=read-write'
    {{- else }}
    CELERY_RESULT_BACKEND = f'db+postgresql+psycopg://{quote_plus(postgresql_user)}:{quote_plus(postgresql_password)}@{postgresql_host}:{postgresql_port}/{postgresql_name}'
    {{- end }}
    CELERY_RESULT_ENGINE_OPTIONS = {'pool_recycle': 60, 'pool_pre_ping': True, 'pool_use_lifo': True}

    RABBITMQ = {
        "HOST": {{ include "waldur.rabbitmq.rmqHost" . | quote }},
        {{ if .Values.waldur.rabbitmqEvents.stompEnabled }}
        "STOMP_PORT": 61613,
        {{ else }}
        "STOMP_PORT": None,
        {{ end }}
        "USER": rabbitmq_username,
        "PASSWORD": rabbitmq_password,
        "MANAGEMENT_PORT": 15672,
    }

    EMAIL_HOST = '{{ .Values.waldur.mail.host }}'
    EMAIL_PORT = {{ .Values.waldur.mail.port | default 25 | int }}
    # Default to '' rather than None: Django only calls SMTP.login() when both are truthy,
    # and '' is the documented empty value for these settings.
    EMAIL_HOST_USER = os.environ.get('EMAIL_USER', '')
    EMAIL_HOST_PASSWORD = os.environ.get('EMAIL_PASSWORD', '')
    EMAIL_USE_TLS = {{ .Values.waldur.mail.useTLS | default "False" | camelcase }}
    EMAIL_USE_SSL = {{ .Values.waldur.mail.useSSL | default "False" | camelcase }}

    {{ if .Values.waldur.notificationSubject }}
    WALDUR_CORE['NOTIFICATION_SUBJECT'] = '{{ .Values.waldur.notificationSubject }}'
    {{ end }}

    {{- /*
      Chart defaults that differ from Waldur's own, made Waldur's defaults
      rather than rendered into a settings file: a rendered setting is locked
      in the admin UI, while these stay with administrators.
    */}}
    {{- if not (kindIs "string" .Values.waldur.homeport.docsLink) }}
    CONSTANCE_CONFIG['DOCS_URL'] = ('https://docs.waldur.com',) + CONSTANCE_CONFIG['DOCS_URL'][1:]
    {{- end }}
    {{- if and (not (has "support" .Values.waldur.features)) (not .Values.waldur.support.existingSecret.name) }}
    CONSTANCE_CONFIG['WALDUR_SUPPORT_ENABLED'] = (False,) + CONSTANCE_CONFIG['WALDUR_SUPPORT_ENABLED'][1:]
    {{- end }}

    {{ if .Values.waldur.timeZone }}
    # Local time zone to use. See all at https://en.wikipedia.org/wiki/List_of_tz_database_time_zones
    TIME_ZONE = '{{ .Values.waldur.timeZone }}'
    {{ end }}

    WALDUR_CORE['AUTHENTICATION_METHODS'] = {{ .Values.waldur.authMethods | toJson }}

    {{- $passkey := .Values.waldur.passkey | default dict }}
    {{- if or (has "PASSKEY_SIGNIN" .Values.waldur.authMethods) (has "PASSKEY_MFA" .Values.waldur.authMethods) }}
    {{- /*
      Derived from the homeport hostnames unless overridden, so a standard
      deployment configures nothing. Waldur validates all of this at startup
      (waldur.passkeys.E001-E006) and refuses to boot on a mismatch rather
      than presenting a sign-in button that cannot work.
    */}}
    {{- $rpId := $passkey.rpId | default .Values.homeportHostname }}
    {{- $origins := $passkey.allowedOrigins }}
    {{- if not $origins }}
    {{- $scheme := .Values.homeportScheme | default "https" }}
    {{- $hosts := prepend .Values.homeportExtraHosts .Values.homeportHostname }}
    {{- $origins = list }}
    {{- range $hosts }}
    {{- $origins = append $origins (printf "%s://%s" $scheme .) }}
    {{- end }}
    {{- end }}
    {{- /*
      A passkey is bound to one RP ID, and a browser only runs a ceremony from
      an origin that the RP ID covers. Catching a mismatch here fails
      `helm install` with an actionable message; Waldur would otherwise catch
      it at pod startup (waldur.passkeys.E006), which is later and noisier.
    */}}
    {{- range $origins }}
    {{- $host := . | trimPrefix "https://" | trimPrefix "http://" | splitList ":" | first }}
    {{- if not (or (eq $host $rpId) (hasSuffix (printf ".%s" $rpId) $host)) }}
    {{- fail (printf "waldur.passkey: origin %s is not covered by the passkey RP ID %s, so passkeys cannot work there. The portal is served from several hostnames; set waldur.passkey.rpId to a domain that is a parent of all of them (e.g. the shared registrable domain), or drop that hostname from waldur.passkey.allowedOrigins to leave passkeys enabled only on %s. A single RP ID cannot span two different registrable domains." $host $rpId $rpId) }}
    {{- end }}
    {{- end }}
    WALDUR_CORE['PASSKEY_RP_ID'] = '{{ $rpId }}'
    {{- if $passkey.rpName }}
    WALDUR_CORE['PASSKEY_RP_NAME'] = '{{ $passkey.rpName }}'
    {{- end }}
    WALDUR_CORE['PASSKEY_ALLOWED_ORIGINS'] = {{ $origins | toJson }}
    {{- if $passkey.enforcedForStaff }}
    WALDUR_CORE['PASSKEY_ENFORCED_FOR_STAFF'] = True
    {{- end }}
    {{- end }}

    {{- /* An explicit false is rendered too, so it holds whatever mastermind's
    default is. Anything but a boolean is refused: a typo must not leave the
    check off unnoticed. */}}
    {{- $enforcedForIdpStaff := .Values.waldur.reauthenticationEnforcedForIdpStaff }}
    {{- if include "waldur.isSet" $enforcedForIdpStaff }}
    {{- if not (has (toString $enforcedForIdpStaff) (list "true" "false")) }}
    {{- fail (printf "waldur.reauthenticationEnforcedForIdpStaff must be true or false, got %q" (toString $enforcedForIdpStaff)) }}
    {{- end }}

    WALDUR_CORE['REAUTHENTICATION_ENFORCED_FOR_IDP_STAFF'] = {{ toString $enforcedForIdpStaff | title }}
    {{- end }}

    {{ if .Values.waldur.remoteEduteams }}
    WALDUR_AUTH_SOCIAL.update({
        'REMOTE_EDUTEAMS_REFRESH_TOKEN': os.environ.get("REMOTE_EDUTEAMS_REFRESH_TOKEN", '{{ .Values.waldur.remoteEduteams.refreshToken | default "" }}'),
        'REMOTE_EDUTEAMS_CLIENT_ID': os.environ.get("REMOTE_EDUTEAMS_CLIENT_ID", '{{ .Values.waldur.remoteEduteams.clientID | default "" }}'),
        'REMOTE_EDUTEAMS_SECRET': os.environ.get("REMOTE_EDUTEAMS_SECRET", '{{ .Values.waldur.remoteEduteams.clientSecret | default "" }}'),
        'REMOTE_EDUTEAMS_USERINFO_URL': os.environ.get("REMOTE_EDUTEAMS_USERINFO_URL", '{{ .Values.waldur.remoteEduteams.userinfoUrl | default "" }}'),
        'REMOTE_EDUTEAMS_TOKEN_URL': os.environ.get("REMOTE_EDUTEAMS_TOKEN_URL", '{{ .Values.waldur.remoteEduteams.tokenUrl | default "" }}'),
        'REMOTE_EDUTEAMS_SSH_API_URL': os.environ.get("REMOTE_EDUTEAMS_SSH_API_URL", '{{ .Values.waldur.remoteEduteams.sshApiUrl | default "" }}'),
        'REMOTE_EDUTEAMS_SSH_API_USERNAME': os.environ.get("REMOTE_EDUTEAMS_SSH_API_USERNAME", '{{ .Values.waldur.remoteEduteams.sshApiUsername | default "" }}'),
        'REMOTE_EDUTEAMS_SSH_API_PASSWORD': os.environ.get("REMOTE_EDUTEAMS_SSH_API_PASSWORD", '{{ .Values.waldur.remoteEduteams.sshApiPassword | default "" }}'),
        {{ if .Values.waldur.remoteEduteams.enableSync }}
        'ENABLE_EDUTEAMS_SYNC': True,
        {{ end }}
        {{ if or .Values.waldur.remoteEduteams.existingSecret.name (and (.Values.waldur.remoteEduteams.clientID) (.Values.waldur.remoteEduteams.clientSecret)) }}
        'REMOTE_EDUTEAMS_ENABLED': True,
        {{ end }}
    })
    {{ end }}

    {{ if has "LDAP" .Values.waldur.authMethods }}
    #
    # LDAP
    #
    import ldap
    from django_auth_ldap.config import LDAPSearch, GroupOfNamesType

    # LDAP authentication.
    # See also: https://django-auth-ldap.readthedocs.io/en/latest/authentication.html
    AUTHENTICATION_BACKENDS += (
        'django_auth_ldap.backend.LDAPBackend',
    )

    AUTH_LDAP_SERVER_URI = '{{ .Values.waldur.ldap.host }}'

    # Following variables are not used by django-auth-ldap,
    # they are used as templates for other variables
    AUTH_LDAP_BASE = '{{ .Values.waldur.ldap.baseDN }}'
    AUTH_LDAP_USER_BASE = '{{ .Values.waldur.ldap.userDN }}'

    # Format authenticating user's distinguished name using template
    AUTH_LDAP_USER_DN_TEMPLATE = 'uid=%(user)s,' + AUTH_LDAP_USER_BASE

    # Credentials for admin user
    AUTH_LDAP_BIND_DN = 'uid={{ .Values.waldur.ldap.user }},' + AUTH_LDAP_USER_BASE
    AUTH_LDAP_BIND_PASSWORD = os.environ.get("AUTH_LDAP_BIND_PASSWORD", '{{ .Values.waldur.ldap.password | default "" }}')

    # Populate the Django user from the LDAP directory.
    AUTH_LDAP_USER_ATTR_MAP = {
        'full_name': 'displayName',
        'email': 'mail'
    }

    # Set up the basic group parameters.
    AUTH_LDAP_GROUP_BASE = "cn=groups," + AUTH_LDAP_BASE
    AUTH_LDAP_GROUP_FILTER = "(objectClass=groupOfNames)"
    AUTH_LDAP_GROUP_SEARCH = LDAPSearch(AUTH_LDAP_GROUP_BASE,
        ldap.SCOPE_SUBTREE, AUTH_LDAP_GROUP_FILTER)
    AUTH_LDAP_GROUP_TYPE = GroupOfNamesType(name_attr="cn")

    AUTH_LDAP_USER_FLAGS_BY_GROUP = {
        'is_staff': '{{ .Values.waldur.ldap.admins }},' + AUTH_LDAP_GROUP_BASE,
        'is_support': '{{ .Values.waldur.ldap.support }},' + AUTH_LDAP_GROUP_BASE,
    }
    {{ end }}


    {{ if (has "VALIMO" .Values.waldur.authMethods) }}
    WALDUR_AUTH_VALIMO.update({
        'AP_ID': '{{ .Values.waldur.valimo.apId }}',
        'AP_PWD': '{{ .Values.waldur.valimo.apPwd }}',
        'DNSName': '{{ .Values.waldur.valimo.dnsname }}',
        'cert_path': '/etc/waldur/valimo/valimo-client.crt',
        'key_path': '/etc/waldur/valimo/valimo-client.key',
        'URL': '{{ .Values.waldur.valimo.url }}',
        'SignatureProfile': '{{ .Values.waldur.valimo.signatureProfile }}',
    {{ if .Values.waldur.valimo.label }}
        'LABEL': '{{ .Values.waldur.valimo.label }}',
    {{ end }}
    {{ if .Values.waldur.valimo.mobilePrefix }}
        'MOBILE_PREFIX': '{{ .Values.waldur.valimo.mobilePrefix }}',
    {{ end }}
        'USER_MANAGEMENT_URL': '{{ .Values.waldur.valimo.managementUrl }}',
        'USER_PROTECTED_FIELDS': {{ .Values.waldur.valimo.protectedFields | toJson }},
    })
    {{ end }}

    #
    # waldur-core
    {{ if .Values.waldur.homeport.userMandatoryFields }}
    WALDUR_CORE["USER_MANDATORY_FIELDS"] = {{ .Values.waldur.homeport.userMandatoryFields | toJson }}
    {{ end }}

    {{ if .Values.waldur.homeport.userRegistrationHiddenFields }}
    WALDUR_CORE["USER_REGISTRATION_HIDDEN_FIELDS"] = {{ .Values.waldur.homeport.userRegistrationHiddenFields | toJson }}
    {{ end }}

    {{ if has "create_default_project_on_organization_creation" .Values.waldur.features }}
    WALDUR_CORE['CREATE_DEFAULT_PROJECT_ON_ORGANIZATION_CREATION'] = True
    {{ end }}

    {{ if has "only_staff_can_invite_users" .Values.waldur.features }}
    WALDUR_CORE['ONLY_STAFF_CAN_INVITE_USERS'] = True
    {{ end }}

    {{ if has "invitation_create_missing_users" .Values.waldur.features }}
    WALDUR_CORE['INVITATION_CREATE_MISSING_USER'] = True
    {{ end }}

    {{ if has "invitation_disable_multiple_roles" .Values.waldur.features }}
    WALDUR_CORE['INVITATION_DISABLE_MULTIPLE_ROLES'] = True
    {{ end }}

    {{ if has "invitation_use_webhooks" .Values.waldur.features }}
    WALDUR_CORE["INVITATION_USE_WEBHOOKS"] = True
    WALDUR_CORE["INVITATION_WEBHOOK_URL"] = {{ default "" .Values.waldur.customInvitations.webhookUrl | quote }}
    WALDUR_CORE["INVITATION_WEBHOOK_TOKEN_URL"] = {{ default "" .Values.waldur.customInvitations.tokenUrl | quote }}
    WALDUR_CORE["INVITATION_WEBHOOK_TOKEN_CLIENT_ID"] = {{ default "" .Values.waldur.customInvitations.tokenClientId | quote }}
    WALDUR_CORE["INVITATION_WEBHOOK_TOKEN_SECRET"] = {{ default "" .Values.waldur.customInvitations.tokenSecret | quote }}
    {{ end }}

    {{ if and (hasKey .Values.waldur "serviceAccountApiIntegration") (.Values.waldur.serviceAccountApiIntegration.enabled) }}
    WALDUR_CORE["SERVICE_ACCOUNT_USE_API"] = True
    WALDUR_CORE["SERVICE_ACCOUNT_TOKEN_URL"] = {{ .Values.waldur.serviceAccountApiIntegration.tokenUrl | quote }}
    WALDUR_CORE["SERVICE_ACCOUNT_URL"] = {{ .Values.waldur.serviceAccountApiIntegration.managementUrl | quote }}
    WALDUR_CORE["SERVICE_ACCOUNT_TOKEN_CLIENT_ID"] = {{ .Values.waldur.serviceAccountApiIntegration.tokenClientId | quote }}
    WALDUR_CORE["SERVICE_ACCOUNT_TOKEN_SECRET"] = {{ .Values.waldur.serviceAccountApiIntegration.tokenSecret | quote }}
    {{ end }}

    {{ if and (hasKey .Values.waldur "courseAccountApiIntegration") (.Values.waldur.courseAccountApiIntegration.enabled) }}
    WALDUR_CORE["ENABLE_PROJECT_KIND_COURSE"] = True
    WALDUR_CORE["COURSE_ACCOUNT_USE_API"] = True
    WALDUR_CORE["COURSE_ACCOUNT_TOKEN_URL"] = {{ .Values.waldur.courseAccountApiIntegration.tokenUrl | quote }}
    WALDUR_CORE["COURSE_ACCOUNT_URL"] = {{ .Values.waldur.courseAccountApiIntegration.managementUrl | quote }}
    WALDUR_CORE["COURSE_ACCOUNT_TOKEN_CLIENT_ID"] = {{ .Values.waldur.courseAccountApiIntegration.tokenClientId | quote }}
    WALDUR_CORE["COURSE_ACCOUNT_TOKEN_SECRET"] = {{ .Values.waldur.courseAccountApiIntegration.tokenSecret | quote }}
    {{ end }}

    {{- /* Rendered into Python, so only plain decimals: float64 alone also
    parses NaN and Inf, which render as invalid Python. Capped at 30 because
    some of these calls run inside API requests, under gunicorn's 30-second
    worker timeout. */}}
    {{ with .Values.waldur.userManagementApiTimeout }}
    {{ if or (not (regexMatch "^[0-9]+(\\.[0-9]+)?$" (toString .))) (le (float64 .) 0.0) (gt (float64 .) 30.0) }}{{ fail "waldur.userManagementApiTimeout must be a number of seconds greater than 0 and at most 30" }}{{ end }}
    WALDUR_CORE["USER_MANAGEMENT_API_TIMEOUT"] = {{ float64 . }}
    {{ end }}

    {{- /* Rendered into Python, so only whole non-negative numbers. 0 keeps
    events forever, as an unset value does. */}}
    {{ with .Values.waldur.eventRetentionDays }}
    {{- /* values.yaml numbers arrive as float64, which toString prints as
    1e+06 from a million up; print whole floats as plain digits instead.
    A leading zero is refused rather than read as octal. */}}
    {{ $days := toString . }}
    {{ if kindIs "float64" . }}{{ if ne (floor .) . }}{{ fail "waldur.eventRetentionDays must be a whole number of days, 0 to keep events forever" }}{{ end }}{{ $days = printf "%.0f" . }}{{ end }}
    {{ if not (regexMatch "^(0|[1-9][0-9]*)$" $days) }}{{ fail "waldur.eventRetentionDays must be a whole number of days, 0 to keep events forever" }}{{ end }}
    WALDUR_CORE["EVENT_RETENTION_DAYS"] = {{ $days }}
    {{ end }}

    {{- /* Rendered into Python, so only whole non-negative numbers. Unlike
    events, unset keeps the image default of 365 days, so 0 (keep forever) is
    rendered too: the test is whether the key is set, not its truth. */}}
    {{ if not (kindIs "invalid" .Values.waldur.notificationRetentionDays) }}
    {{ $value := .Values.waldur.notificationRetentionDays }}
    {{ $days := toString $value }}
    {{ if kindIs "float64" $value }}{{ if ne (floor $value) $value }}{{ fail "waldur.notificationRetentionDays must be a whole number of days, 0 to keep the records forever" }}{{ end }}{{ $days = printf "%.0f" $value }}{{ end }}
    {{ if not (regexMatch "^(0|[1-9][0-9]*)$" $days) }}{{ fail "waldur.notificationRetentionDays must be a whole number of days, 0 to keep the records forever" }}{{ end }}
    WALDUR_CORE["NOTIFICATION_DELIVERY_RETENTION_DAYS"] = {{ $days }}
    {{ end }}

    {{ if has "protect_freeipa_user_details" .Values.waldur.features }}
    WALDUR_CORE['PROTECT_USER_DETAILS_FOR_REGISTRATION_METHODS'] = ['FREEIPA']
    {{ end }}

    {{ if has "protect_keycloak_user_details" .Values.waldur.features }}
    WALDUR_CORE['PROTECT_USER_DETAILS_FOR_REGISTRATION_METHODS'].append('keycloak')
    {{ end }}

    {{ if has "enable_accounting_start_date" .Values.waldur.features }}
    WALDUR_CORE['ENABLE_ACCOUNTING_START_DATE'] = True
    {{ end }}

    {{ if .Values.waldur.homeport.matomoUrlBase }}
    WALDUR_CORE['MATOMO_URL_BASE'] = {{ .Values.waldur.homeport.matomoUrlBase | quote }}
    {{ end }}

    {{ if .Values.waldur.homeport.matomoSiteId }}
    WALDUR_CORE['MATOMO_SITE_ID'] = {{ .Values.waldur.homeport.matomoSiteId | quote }}
    {{ end }}

    #
    # waldur-mastermind
    #
    {{ if has "billing" .Values.waldur.features }}
    WALDUR_INVOICES['ISSUER_DETAILS'].update({
        'company': '{{ .Values.waldur.invoice.company }}',
        'address': '{{ .Values.waldur.invoice.address }}',
        'country': '{{ .Values.waldur.invoice.country }}',
        'email': '{{ .Values.waldur.invoice.email }}',
        'postal': '{{ .Values.waldur.invoice.postalCode }}',
        'phone': {
            'country_code': '{{ .Values.waldur.invoice.phoneCountryCode }}',
            'national_number': '{{ .Values.waldur.invoice.phoneNationalNumber }}',
        },
        'bank': '{{ .Values.waldur.invoice.bank }}',
        'account': '{{ .Values.waldur.invoice.bankAccount }}',
        'vat_code': '{{ .Values.waldur.invoice.vatCode }}',
    {{- $issuerCountryCode := .Values.waldur.invoice.countryCode }}
    {{- if include "waldur.isSet" $issuerCountryCode }}
    {{- if not (regexMatch "^[A-Z]{2}$" (toString $issuerCountryCode)) }}
    {{- fail (printf "waldur.invoice.countryCode must be a two-letter uppercase country code such as EE, got %q" (toString $issuerCountryCode)) }}
    {{- end }}
        'country_code': '{{ $issuerCountryCode }}',
    {{- end }}
    })
    {{ end }}

    {{ if has "send_customer_invoices" .Values.waldur.features }}
    WALDUR_INVOICES['SEND_CUSTOMER_INVOICES'] = True
    {{ end }}

    {{- $paymentInterval := .Values.waldur.invoice.paymentInterval }}
    {{- if include "waldur.isSet" $paymentInterval }}
    {{- if not (regexMatch "^[0-9]+$" (toString $paymentInterval)) }}
    {{- fail (printf "waldur.invoice.paymentInterval must be a non-negative integer, got %q" (toString $paymentInterval)) }}
    {{- end }}

    WALDUR_INVOICES['PAYMENT_INTERVAL'] = {{ $paymentInterval | int }}
    {{- end }}

    {{- $gracePeriodHours := .Values.waldur.invoice.finalizationGracePeriodHours }}
    {{- if include "waldur.isSet" $gracePeriodHours }}
    {{- if not (regexMatch "^[0-9]+$" (toString $gracePeriodHours)) }}
    {{- fail (printf "waldur.invoice.finalizationGracePeriodHours must be a non-negative integer, got %q" (toString $gracePeriodHours)) }}
    {{- end }}

    WALDUR_INVOICES['INVOICE_FINALIZATION_GRACE_PERIOD_HOURS'] = {{ $gracePeriodHours | int }}
    {{- end }}

    # Enable reporting of accounting data
    {{ if .Values.waldur.invoice_reporting.enabled }}
    WALDUR_INVOICES['INVOICE_REPORTING'].update({
        'ENABLE': True,
        'EMAIL': '{{ .Values.waldur.invoice_reporting.email }}',
        'USE_SAP': True,
        'SAP_PARAMS': {
            'KM_KOOD': '{{ .Values.waldur.invoice_reporting.sap_params.km_kood }}',
            'ORG_CODE': '{{ .Values.waldur.invoice_reporting.sap_params.org_code }}',
            'MAKSET': '{{ .Values.waldur.invoice_reporting.sap_params.makset }}',
            'FUNKA': '{{ .Values.waldur.invoice_reporting.sap_params.funka }}',
            'FUND': '{{ .Values.waldur.invoice_reporting.sap_params.fund }}',
            'EELUKS': '{{ .Values.waldur.invoice_reporting.sap_params.eeluks }}',
            'KULUUKSUS': '{{ .Values.waldur.invoice_reporting.sap_params.kuluuksus }}',
        },
    })
    {{ end }}

    {{ if has "openportal" .Values.waldur.features }}
    WALDUR_OPENPORTAL.update({
        'ENABLED': True,
    })
    {{ end }}

    #
    # waldur-openstack
    #
    {{ if has "show_openstack_credentials" .Values.waldur.features }}
    WALDUR_OPENSTACK.update({
        'TENANT_CREDENTIALS_VISIBLE': True,  # enable display of OpenStack credentials to users
    })
    {{ else }}
    WALDUR_OPENSTACK.update({
        'TENANT_CREDENTIALS_VISIBLE': False,  # disable display of OpenStack credentials to users
    })
    {{ end }}

    {{ if has "allow_direct_external_network_connection" .Values.waldur.features }}
    WALDUR_OPENSTACK.update({
        'ALLOW_DIRECT_EXTERNAL_NETWORK_CONNECTION': True,
    })
    {{ end }}

    {{ if (has "show_openstack_console" .Values.waldur.features) }}
    WALDUR_OPENSTACK.update({
        'ALLOW_CUSTOMER_USERS_OPENSTACK_CONSOLE_ACCESS': True,
    })
    {{ end }}

    {{ if (has "disable_openstack_private_offering_creation" .Values.waldur.features) }}
    WALDUR_MARKETPLACE_OPENSTACK.update({
        'AUTOMATICALLY_CREATE_PRIVATE_OFFERING': False,
    })
    {{ end }}

    {{ if .Values.waldur.mail.from }}
    DEFAULT_FROM_EMAIL = '{{ .Values.waldur.mail.from }}'
    {{ end }}

    {{ if .Values.waldur.mail.hookFrom }}
    EMAIL_HOOK_FROM_EMAIL = '{{ .Values.waldur.mail.hookFrom }}'
    {{ end }}

    {{ if .Values.waldur.mail.replyTo }}
    DEFAULT_REPLY_TO_EMAIL = '{{ .Values.waldur.mail.replyTo }}'
    {{ end }}

    {{ if .Values.waldur.languageChoices }}
    LANGUAGE_CHOICES = (
        "en",
    {{- range .Values.waldur.languageChoices }}
    {{ . | quote | indent 4 }},
    {{- end }}
    )
    {{ end }}


    {{ if has "pid_datacite" .Values.waldur.features }}
    WALDUR_PID['DATACITE'].update({
        'REPOSITORY_ID': '{{ .Values.waldur.pid_datacite.repository_id }}',
        'PASSWORD': os.environ.get("DATACITE_PASSWORD", ''),
        'PREFIX': '{{ .Values.waldur.pid_datacite.prefix }}',
        'API_URL': '{{ .Values.waldur.pid_datacite.url }}',
        'PUBLISHER': '{{ .Values.waldur.pid_datacite.publisher }}',
        'COLLECTION_DOI': '{{ .Values.waldur.pid_datacite.collection_doi }}',
    })
    {{ end }}

    {{ if has "academic_domain" .Values.waldur.features }}
    WALDUR_CORE["TRANSLATION_DOMAIN"] = "academic"
    {{ end }}

    {{ if has "academic_shared_domain" .Values.waldur.features }}
    WALDUR_CORE["TRANSLATION_DOMAIN"] = "academic_shared"
    {{ end }}

    {{ if .Values.waldur.defaultLanguage }}
    LANGUAGE_CODE = {{ .Values.waldur.defaultLanguage | quote }}
    {{ end }}

    {{ if .Values.waldur.homeport.invitationCivilCodeHelpText }}
    WALDUR_CORE["INVITATION_CIVIL_CODE_HELP_TEXT"] = {{ .Values.waldur.homeport.invitationCivilCodeHelpText | quote }}
    {{ end }}

    {{ if .Values.waldur.sentryDSN }}
    WALDUR_CORE["HOMEPORT_SENTRY_DSN"] = {{ .Values.waldur.sentryDSN | quote }}
    {{ end }}

    WALDUR_CORE["HOMEPORT_SENTRY_ENVIRONMENT"] = os.environ.get("SENTRY_ENVIRONMENT", "production")

    WALDUR_CORE.update({
        'LOCAL_IDP_NAME': '{{ .Values.waldur.localIdp.name }}',
        'LOCAL_IDP_LABEL': '{{ .Values.waldur.localIdp.label }}',
        'LOCAL_IDP_MANAGEMENT_URL': '{{ .Values.waldur.localIdp.managementUrl }}',
        'LOCAL_IDP_PROTECTED_FIELDS': {{ .Values.waldur.localIdp.protectedFields | toJson }},
    })

    {{ if .Values.waldur.overrideSubnetBlacklist }}
    WALDUR_CORE['SUBNET_BLACKLIST'] = {{ .Values.waldur.overrideSubnetBlacklist | toJson }}
    {{ end }}

    {{ if .Values.proxy.connectByHostname }}
    WALDUR_CORE['OUTBOUND_PROXY_CONNECT_BY_HOSTNAME'] = True
    {{ end }}

    {{ if .Values.waldur.mastermindUrl }}
    WALDUR_CORE["MASTERMIND_URL"] = {{ .Values.waldur.mastermindUrl | quote }}
    {{ end }}
    {{- $trustedProxyCount := .Values.waldur.trustedProxyCount }}
    {{- if include "waldur.isSet" $trustedProxyCount }}
    {{- if not (regexMatch "^[0-9]+$" (toString $trustedProxyCount)) }}
    {{- fail (printf "waldur.trustedProxyCount must be a non-negative integer, got %q" (toString $trustedProxyCount)) }}
    {{- end }}

    WALDUR_CORE["TRUSTED_PROXY_COUNT"] = {{ $trustedProxyCount | int }}
    {{- end }}

    WALDUR_CORE['INVITATION_LIFETIME'] = timedelta(weeks={{ default 1 .Values.waldur.invitationDuration.individual }})
    WALDUR_CORE['GROUP_INVITATION_LIFETIME'] = timedelta(weeks={{ default 1 .Values.waldur.invitationDuration.group }})

    # Added to handle CORS - see
    # https://github.com/waldur/waldur-homeport?tab=readme-ov-file#backend-configuration
    from corsheaders.defaults import default_headers
    INSTALLED_APPS += ('corsheaders',)
    MIDDLEWARE = ('corsheaders.middleware.CorsMiddleware',) + MIDDLEWARE
    # Scheme comes from homeportScheme, not a hardcoded https: on a plain-http
    # deployment the browser sends `Origin: http://<homeportHostname>`, which a
    # hardcoded https entry does not match, so django-cors-headers emits no
    # Access-Control-Allow-Origin and every API call fails as a CORS error.
    CORS_ALLOWED_ORIGINS = [
        '{{ .Values.homeportScheme }}://{{ .Values.homeportHostname }}',
        {{- range .Values.homeportExtraHosts }}
        '{{ $.Values.homeportScheme }}://{{ . }}',
        {{- end }}
    ]
    CORS_EXPOSE_HEADERS = (
        'x-result-count',
        'Link',
        'x-impersonated-user-uuid',
    )
    # enable support for impersonation and step-up re-authentication headers
    CORS_ALLOW_HEADERS = (
        *default_headers,
        "X-Impersonated-User-Uuid",
        "X-Reauthentication-Grant",
    )
    {{- /*
      Last, so it can change anything above. Verbatim rather than through
      tpl: Python's dicts and f-strings would otherwise collide with Helm's
      template syntax.
    */}}
    {{- with .Values.waldur.extraSettings }}
    {{- if not (kindIs "string" .) }}
    {{- fail "waldur.extraSettings must be a string of Python: write it as a block scalar (extraSettings: |), not as a map or list" }}
    {{- end }}
    {{- /* YAML refuses control characters other than tab and line breaks,
    and nindent indents only after \n: any other line break would start a line
    at column 0 and end the ConfigMap's block scalar. Catch both here, with a
    message that names the value, rather than as a manifest parse error. */}}
    {{- if regexMatch `[\x00-\x08\x0b-\x1f\x7f-\x9f\x{2028}\x{2029}\x{feff}]` . }}
    {{- fail "waldur.extraSettings may contain only printable characters, tabs and \\n line endings: it contains a carriage return, a form feed, a byte-order mark or another control character or line separator" }}
    {{- end }}

    #
    # waldur.extraSettings
    #
    {{- . | trimSuffix "\n" | nindent 4 }}
    {{- end }}
{{- end }}
