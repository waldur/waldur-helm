# Waldur Components Architecture

## Overview

Waldur is a cloud marketplace platform deployed on Kubernetes. This document
describes the main components launched by the Waldur Helm chart, their roles,
and how they interact with each other.

## High-Level Architecture

```mermaid
graph TB
    subgraph External["External Users"]
        User["Users/Browsers"]
        API["API Clients"]
    end

    subgraph Ingress["Ingress Layer"]
        ING["Ingress Controller"]
    end

    subgraph Frontend["Frontend Layer"]
        HP["Homeport<br/>(React UI)"]
    end

    subgraph Backend["Backend Services"]
        MAPI["Mastermind API<br/>(Django REST)"]
        MW["Mastermind Worker<br/>(Celery Workers)"]
        MB["Mastermind Beat<br/>(Celery Scheduler)"]
    end

    subgraph Optional["Optional Services"]
        ME["Metrics Exporter<br/>(Prometheus)"]
        UVK["UVK Everypay<br/>(Payment Gateway)"]
    end

    subgraph Data["Data Layer"]
        PG["PostgreSQL<br/>(Database)"]
        RMQ["RabbitMQ<br/>(Message Broker)"]
    end

    User --> ING
    API --> ING
    ING --> HP
    ING --> MAPI
    ING --> UVK

    HP --> MAPI
    MAPI --> PG
    MW --> PG
    MB --> PG

    MAPI --> RMQ
    MW --> RMQ
    MB --> RMQ

    ME --> MAPI
    UVK --> MAPI

    style HP fill:#e1f5fe
    style MAPI fill:#c8e6c9
    style MW fill:#c8e6c9
    style MB fill:#c8e6c9
    style PG fill:#fff3e0
    style RMQ fill:#fff3e0
    style ME fill:#f3e5f5
    style UVK fill:#f3e5f5
```

## Core Components

| Deployment | Purpose |
|------------|---------|
| `waldur-homeport` | React-based frontend UI for the cloud marketplace |
| `waldur-mastermind-api` | Django REST API backend handling all API requests, authentication, and resource orchestration |
| `waldur-mastermind-worker` | Celery workers processing background tasks, provisioning, and long-running operations |
| `waldur-mastermind-beat` | Celery scheduler managing periodic tasks, cleanup operations, and recurring jobs. When `waldur.initdbEnabled` is true, its init container runs database migrations (`initdb`) |

When `waldur.initdbEnabled` is true, the API, worker, web-shell, and MCP Deployments start a `wait-for-migrations` init container before their main process. It polls `waldur migrate --check` and exits only after the beat pod has applied every migration in the new image. Until then the new pods are not Ready, so the Service keeps sending traffic to the previous API pods and new workers do not consume tasks. The wait is bounded by `waldur.initdbWaitTimeout` (default 45 minutes). After that check passes, the previous API pods still serve until the new ones are Ready, so a migration that drops or renames a column can still fail on those old pods. The cleanup and SAML metadata CronJobs are not gated. Set `waldur.initdbEnabled` to false only when migrations are applied out of band before the new pods start; the chart then does not wait.

## Optional Components

### 5. Metrics Exporter

**Deployment:** `waldur-metrics-exporter`
**Container:** Prometheus metrics exporter
**Enabled by:** `waldur.metricsExporter.enabled`

- **Responsibilities:**

  - Exposes Waldur metrics in Prometheus format

  - Provides monitoring data

  - Integrates with monitoring stack

- **Configuration:**

  - Requires API token for authentication

  - Exposes metrics on port 8080

  - `waldur.metricsExporter.serviceMonitor.enabled` adds a ServiceMonitor for
    the Prometheus Operator; the Matrix chat alert rules are under "Monitoring" in
    [Matrix chat](matrix-chat.md)

### 6. UVK Everypay Integration

**Deployment:** `waldur-uvk-everypay`
**Container:** Payment gateway integration
**Enabled by:** `waldur.uvkEverypay.enabled`

- **Components:**

  - Main container: UVK payment processor

  - Sidecar container: HTTP API bridge

- **Images:** `opennode/waldur-uvk-everypay` and
  `opennode/waldur-uvk-everypay-sidecar`, both at `waldur.uvkEverypay.imageTag`
  (a release such as `0.2.0`). The newest release is rebuilt weekly in place,
  and `waldur.uvkEverypay.imagePullPolicy` (default `Always`) makes each pod
  start pick up the rebuild.

- **Responsibilities:**

  - Processes payments through Everypay

  - Integrates with Azure AD

  - Handles payment notifications

  - Email notifications for transactions

### 7. Remote MCP Server

**Deployment:** `waldur-mastermind-mcp`
**Container:** `waldur mcp_server` from the mastermind image
**Enabled by:** `waldur.mcp.enabled`

- **Responsibilities:**

  - Serves `/mcp` and its OAuth resource metadata on the API host, for AI
    agent clients acting as the signed-in user

- **Configuration:**

  - Each pod holds up to `waldur.mcp.dbThreads` Postgres connections, so
    `replicas × dbThreads` counts against `max_connections`

  - Runs read-only, without a service account token. Its environment holds
    only the database, broker, key, Sentry and proxy credentials; the shared
    settings file can hold more ([Remote MCP server](mcp.md))

  - Routes, CORS and the `MCP_ENABLED` setting: [Remote MCP server](mcp.md)

## Dependencies

### PostgreSQL Database

**Chart:** CloudPirates `postgres` (bundled subchart, `postgresql.enabled`)
**Enabled by:** `postgresql.enabled`
**Images:** Official upstream images (`docker.io/postgres`, `docker.io/rabbitmq`)
**Environment:** Demo/Development only

⚠️ **Production Recommendation:** Use [CloudNativePG Operator](postgres-operator.md) for production deployments

- **Options:**

  - Simple PostgreSQL deployment

  - External database configuration

  - **Production:** CloudNativePG operator with automated failover

- **Purpose:**

  - Primary data storage

  - User accounts and permissions

  - Resource state management

  - Billing and accounting data

  - Audit logs

### RabbitMQ Message Broker

**Chart:** CloudPirates `rabbitmq` (bundled subchart, `rabbitmq.enabled`)
**Enabled by:** `rabbitmq.enabled`
**Images:** Official upstream images (`docker.io/postgres`, `docker.io/rabbitmq`)
**Environment:** Demo/Development only

⚠️ **Production Recommendation:** Use [RabbitMQ Cluster Operator](rabbitmq-operator.md) for production deployments

- **Purpose:**

  - Message queue for Celery

  - Task distribution to workers

  - Asynchronous communication

  - Event-driven architecture support

## Scheduled Tasks (CronJobs)

```mermaid
graph LR
    subgraph CronJobs["Scheduled Tasks"]
        BK["Database Backup<br/>(Daily)"]
        BR["Backup Rotation<br/>(Weekly)"]
        CL["Session Cleanup<br/>(Daily)"]
        SM["SAML2 Sync<br/>(Configurable)"]
    end

    subgraph Targets["Target Systems"]
        DB[(PostgreSQL)]
        S3[Object Storage]
        IDP[Identity Provider]
    end

    BK --> DB
    BK --> S3
    BR --> S3
    CL --> DB
    SM --> IDP

    style BK fill:#fce4ec
    style BR fill:#fce4ec
    style CL fill:#fce4ec
    style SM fill:#fce4ec
```

### Database Backup

**CronJob:** `cronjob-waldur-db-backup.yaml`
**Schedule:** Daily (configurable)

- Creates PostgreSQL dumps

- Uploads to object storage

- Configurable retention

### Backup Rotation

**CronJob:** `cronjob-waldur-db-backup-rotation.yaml`
**Schedule:** Weekly (configurable)

- Manages backup retention

- Removes old backups

- Maintains backup history

### Session Cleanup

**CronJob:** `cronjob-waldur-cleanup.yaml`
**Schedule:** Daily

- Cleans expired sessions

- Removes old audit logs

- Database maintenance tasks

### SAML2 Metadata Sync

**CronJob:** `cronjob-waldur-saml2-metadata-sync.yaml`
**Schedule:** Configurable

- Synchronizes SAML2 metadata

- Updates identity provider configurations

- Maintains SSO configurations

## Data Flow

```mermaid
sequenceDiagram
    participant U as User
    participant H as Homeport
    participant A as API
    participant W as Worker
    participant Q as RabbitMQ
    participant D as Database
    participant E as External Service

    U->>H: Access UI
    H->>A: API Request
    A->>D: Check Permissions
    D->>A: Return Data
    A->>Q: Queue Task
    Q->>W: Deliver Task
    W->>E: Provision Resource
    E->>W: Return Status
    W->>D: Update Status
    W->>Q: Task Complete
    A->>H: Return Response
    H->>U: Display Result
```

## Service Communication

### Internal Services

- **waldur-mastermind-api:** ClusterIP service on port 80

- **waldur-homeport:** ClusterIP service on port 80

- **waldur-metrics-exporter:** ClusterIP service on port 8080

- **waldur-uvk-everypay:** ClusterIP service on port 8000

- **waldur-mastermind-mcp:** ClusterIP service on port 80

### External Access

- Ingress controller routes traffic to services

- TLS termination at ingress level

- Support for multiple hostnames per service

## Configuration Management

### ConfigMaps

- **api-override-config:** Django settings overrides

- **api-celery-config:** Celery configuration

- **mastermind-config-features-json:** Feature flags

- **mastermind-config-auth-yaml:** Authentication settings

- **mastermind-config-permissions-override-yaml:** Permission overrides

- **mastermind-config-custom-roles-yaml:** Custom (non-built-in) role definitions

- **mastermind-config-offerings-yaml:** Offerings `initdb` loads (only when `waldur.offerings` is set)

- **icons-config:** Custom icons and branding

### Secrets

- **waldur-secret:** Database credentials, API tokens

- **waldur-saml2-secret:** SAML2 certificates

- **waldur-valimo-secret:** Valimo authentication certificates

- **waldur-script-kubeconfig:** Kubernetes config for script execution

### Field encryption

Secret DB columns are encrypted at rest with Fernet: resource API keys, service
settings credentials (`password`, `token`, and the credential values inside
`options`), and offering secret options. The key comes from
`waldur.fieldEncryptionKey`, injected into every mastermind pod as
`FIELD_ENCRYPTION_KEY` via a secret reference — it is never rendered into a
ConfigMap or pod spec.

Leaving it empty is supported but not advisable in production: mastermind then
derives the key from `waldur.secretKey` and logs a warning at startup. That
leaves every backend credential in the deployment protected by a value that
lives in plaintext in `values.yaml` and is commonly shared or committed, which
is the separation this key exists to provide. Set a dedicated one:

```yaml
waldur:
  fieldEncryptionKey: "<output of Fernet.generate_key()>"
  # or point at a secret you manage yourself:
  fieldEncryptionKeyExistingSecret:
    name: my-vault-secret
    key: fernet-key
```

Back the key up separately from the database and at least as carefully: a
database backup without it is unreadable for these columns, and losing it loses
the data they hold.

To rotate the key without downtime, promote a new one and keep the previous
key(s) readable through `waldur.fieldEncryptionKeyFallbacks`. Decryption is
attempted against the primary and every fallback; only the primary is used for
new writes:

```yaml
waldur:
  fieldEncryptionKey: "<new key>"
  fieldEncryptionKeyFallbacks:
    - "<previous key>"
```

Then re-encrypt every stored row under the new primary, from any mastermind pod:

```bash
kubectl exec -it deploy/waldur-mastermind-api -- waldur reencrypt_fields
```

Only once that reports every row rotated is the old key safe to remove from
`fieldEncryptionKeyFallbacks`. **Do not wait for rows to re-encrypt themselves.**
A value is only rewritten when something happens to rewrite it, so there is no
point at which you could tell the old key had become unnecessary — dropping it
early makes every row still holding it unrecoverable.

`waldur reencrypt_fields --dry-run` reports the same counts without writing, and
in particular how many rows *no* configured key can decrypt. Worth running on its
own: such rows are invisible until something tries to read them.

A deployment that started without a dedicated key can adopt one at any time —
the `secretKey`-derived key stays an implicit last-resort fallback, so rows
written before the switch keep decrypting with no fallback entry needed.

### Event retention

Every event in the event log (a resource created, a role granted, a sign-in)
stays in the database for the life of the deployment unless
`waldur.eventRetentionDays` is set. With a period set, a daily Celery beat task
(`delete-expired-events`, 04:30) deletes events older than that many days,
together with their feed entries:

```yaml
waldur:
  eventRetentionDays: 365
```

- Whole days. Unset or `0` keeps events forever, which is the default; the
  chart refuses to render anything but a whole number.
- It is rendered into `override.conf.py` as
  `WALDUR_CORE["EVENT_RETENTION_DAYS"]`. It is a deployment setting: it does
  not appear in the administration settings, and staff cannot change it from
  the UI or through `waldur.settingsOverrides`.
- **Deletion is permanent.** The event log is the audit trail users,
  organization owners and auditors read, so choose the period by your
  audit-retention policy, and back up or export the events first if they must
  be kept elsewhere.
- Pods do not restart when only this value changes. After the `helm upgrade`,
  run `kubectl rollout restart deploy/waldur-mastermind-worker
  deploy/waldur-mastermind-beat deploy/waldur-mastermind-api` so the worker
  picks up the new period.

See the event retention page of the Waldur admin guide for how the cleanup
runs on a large table and how to choose a period.

### Notification record retention

Waldur keeps a record of each notification per recipient: what each user was
sent, or would have been sent had the notification been switched on, and
whether they read it in the portal. A daily Celery beat task deletes records
older than `waldur.notificationRetentionDays`, which defaults to 365 days in
the image:

```yaml
waldur:
  notificationRetentionDays: 90
```

- Whole days. Unset keeps the image default of 365; `0` keeps the records
  forever. The chart refuses to render anything but a whole number.
- It is rendered into `override.conf.py` as
  `WALDUR_CORE["NOTIFICATION_DELIVERY_RETENTION_DAYS"]`. It is a deployment
  setting: staff cannot change it from the UI or through
  `waldur.settingsOverrides`.
- A user's records are deleted with the user, whatever the period.
- As with event retention, restart the worker, beat and API deployments after
  changing only this value.

### Re-authentication of identity provider staff

Users confirm their identity again, with a password or a passkey, before
sensitive changes such as setting another user's password. Staff who sign in
only through an identity provider have neither, so by default these changes go
through for them without confirmation, and each is logged as
`reauthentication_waived`. To refuse the changes instead:

```yaml
waldur:
  reauthenticationEnforcedForIdpStaff: true
```

- `true` or `false`. Unset keeps the image default, `false`. The chart refuses
  to render anything else.
- While it is off, whoever holds such a staff member's session can make these
  changes too.
- With it on, keep at least one staff account that has a password it can sign
  in with, or a passkey: the others cannot set passwords or register a first
  passkey.
- With `waldur.passkey.enforcedForStaff` on and a passkey method in
  `waldur.authMethods`, staff always need a passkey, whatever this value says.
- It is rendered into `override.conf.py` as
  `WALDUR_CORE["REAUTHENTICATION_ENFORCED_FOR_IDP_STAFF"]`. It is a deployment
  setting: staff cannot change it from the UI or through
  `waldur.settingsOverrides`.

## High Availability Considerations

1. **API Layer:**

- Supports multiple replicas
- Horizontal Pod Autoscaling available
- Load balanced through service

1. **Worker Layer:**

- Horizontally scalable
- Multiple workers can process tasks in parallel
- HPA support for automatic scaling

1. **Beat Scheduler:**

- Single instance only (by design)
- Handles scheduling, not processing

1. **Database:**

- PostgreSQL HA option available
- Supports external managed databases
- Regular backup strategy

1. **Message Queue:**

- RabbitMQ clustering supported
- External message broker option

### Passive standby site

On a standby site whose database is a read-only replica (for example a
CloudNativePG replica cluster), stop the components that write to the database
and turn them back on at failover:

```yaml
replicaCount:
  api: 0
  worker: 0
  beat: 0       # beat is a singleton: only 0 or 1
  homeport: 1   # homeport does not touch the database and can stay up
waldur:
  initdbEnabled: false  # skips the whitelabeling PostSync Job; also disables beat's migrations
```

At failover, set the replica counts and `waldur.initdbEnabled: true` back together.

Caveats:

- `waldur.initdbEnabled: false` fails to render when Matrix chat is enabled with `matrixChat.setup.enabled`.
- An HPA does not scale a deployment up from 0, so it stays inactive while its deployment is at 0.
  The chart still renders `replicas: 0` with the HPA enabled; any other count is left to the HPA (see [HPA](hpa.md)).
- The CronJobs keep running and have no switch:
  - The cleanup CronJob's deletes fail against the replica. Its Job still reports Complete, so the errors appear only in the pod log.
  - With `SAML2` in `waldur.authMethods`, the hourly metadata sync fails whenever the fetched metadata differs from what the replica holds.
- With Matrix chat enabled, the Matrix bot (always 1 replica) takes a database lease when it starts.

## Tuning and Extension Hooks

The chart exposes Bitnami-style extension hooks on the `api`, `worker`, `beat`, and `homeport` deployments so operators can inject site-specific configuration without forking. All defaults are empty — the rendered output is unchanged when the values are not set.

### Per-deployment hooks

Available on each of `api`, `worker`, `beat`, `homeport`:

| Value | Type | Purpose |
|---|---|---|
| `<component>.extraEnvVars` | list of EnvVar | Extra container env vars (supports `value` and `valueFrom`) |
| `<component>.extraEnvVarsCM` | string | Single ConfigMap name, rendered as `envFrom.configMapRef` |
| `<component>.extraEnvVarsSecret` | string | Single Secret name, rendered as `envFrom.secretRef` |
| `<component>.extraVolumes` | list of Volume | Extra volumes appended to the pod spec |
| `<component>.extraVolumeMounts` | list of VolumeMount | Extra mounts appended to the main container |
| `<component>.podAnnotations` | object | Merged onto the pod template metadata |
| `<component>.podLabels` | object | Merged onto the pod template metadata |

For `beat`, hooks affect only the main beat container — the migration / DB-bootstrap init containers are left untouched. Variables for the migrations go into `waldur.initdbExtraEnvVars`, for example to confirm that an upgrade may delete the records of AWS and DigitalOcean machines, which stops otherwise:

```yaml
waldur:
  initdbExtraEnvVars:
    - name: WALDUR_FORGET_AWS_DIGITALOCEAN_RESOURCES
      value: "true"
```

Example: scrape the API pod with Prometheus and mount a shared scratch PVC.

```yaml
api:
  podAnnotations:
    prometheus.io/scrape: "true"
    prometheus.io/port: "8080"
  extraVolumes:
    - name: scratch
      persistentVolumeClaim:
        claimName: waldur-api-scratch
  extraVolumeMounts:
    - name: scratch
      mountPath: /scratch
```

### Gunicorn process tuning (api only)

The `gunicorn:` block translates into a `GUNICORN_CMD_ARGS` env var on the api container; gunicorn reads it at startup and appends it to its own argv. Any value left empty falls back to the gunicorn defaults baked into the image (`/etc/waldur/gunicorn.conf.py`).

```yaml
gunicorn:
  timeout: 120           # --timeout
  gracefulTimeout: 60    # --graceful-timeout
  workers: 6             # --workers
  keepalive: 5           # --keep-alive
  maxRequests: 1000      # --max-requests (recycle worker after N requests)
  maxRequestsJitter: 50  # --max-requests-jitter
  extraArgs: ""          # raw passthrough appended verbatim
```

### Celery worker concurrency

```yaml
celery:
  concurrency: 32        # CELERYD_CONCURRENCY (default 10)
```

This sets the number of child processes per worker pod. Combine with `replicaCount.worker` (and HPA, if enabled) to scale total parallelism. Note: increasing `concurrency` raises per-pod memory; size `workerResources` accordingly.

### Memory tuning

The mastermind image already ships two memory optimisations enabled by default, so the lower footprint applies without any chart change:

- **gunicorn preload** — the API master imports the application once and forks workers, which then share that import footprint copy-on-write instead of each holding a private copy. This is the dominant saving for the API pod.
- **jemalloc** — preloaded via `LD_PRELOAD` in the image to curb allocator fragmentation in long-running prefork workers.

Two values let operators retune:

```yaml
gunicorn:
  preload: "false"         # GUNICORN_PRELOAD; disable preloading (default: enabled in the image)
celery:
  maxMemoryPerChild: 400000  # CELERY_WORKER_MAX_MEMORY_PER_CHILD (KB): recycle a child once it exceeds this
```

`gunicorn.preload` renders the `GUNICORN_PRELOAD` env var on the api pod; leave it empty to keep the image default (enabled). `celery.maxMemoryPerChild` renders `CELERY_WORKER_MAX_MEMORY_PER_CHILD` on the worker pod — a hard per-child ceiling that recycles a child once it crosses the limit; empty or `0` disables it (the default).

### Ingress annotations

`ingress.annotations` is a free-form map merged onto **every** ingress this chart renders — `api`, `api-admin`, `homeport`, `rmq-ws`, and `uvk-everypay`. It sits alongside the className-specific annotations the chart already templates (nginx, haproxy, traefik, openshift-default) and the cert-manager `cluster-issuer` annotation; ingress-controller and cert-manager keys should stay in their own values so they keep their conditional logic.

The canonical use case is [external-dns](https://github.com/kubernetes-sigs/external-dns), which reads annotations on Ingress objects to manage DNS records:

```yaml
ingress:
  annotations:
    external-dns.alpha.kubernetes.io/ttl: "60"           # low TTL for fast cut-over during deploys
    external-dns.alpha.kubernetes.io/hostname: "api.example.com"
    external-dns.alpha.kubernetes.io/cloudflare-proxied: "false"
```

A 60-second TTL is a common operator choice for production rollouts: short enough that resolvers pick up an IP change within a minute, long enough to avoid hammering the upstream DNS provider during steady state. The external-dns default is 300 seconds; set it explicitly per environment.

All values must be strings (Kubernetes annotation requirement) — quote numeric and boolean values. Leaving the map empty (the default) keeps the rendered ingresses byte-identical to the baseline chart.
