# Waldur Helm Chart — Development Guide

Helm chart that packages Waldur (mastermind API + worker + beat, homeport SPA, supporting services) for Kubernetes. The published chart at `https://waldur.github.io/waldur-helm/` is the upstream-supported way to install Waldur on a cluster.

## Repository layout

```text
waldur-helm/
├── waldur/                       # The chart itself
│   ├── Chart.yaml                # apiVersion: v2 — name "waldur", version + appVersion tracked together
│   ├── values.yaml               # Default values (image tags, replica counts, resource limits, SAML, SMTP, etc.)
│   ├── templates/                # 61 templates: deployments, services, ingresses, configmaps, cronjobs, HPAs, network policies, secrets
│   ├── tests/                    # helm-unittest specs (config-whitelabeling_test.yaml, deployment-homeport_test.yaml)
│   └── test/                     # Test values + fixtures (values.yaml, k8s/, images/, ssh/, mastermind_templates/)
├── docs/                         # Operator documentation (synced into waldur-docs)
├── scripts/
│   ├── set-version.sh            # Bumps Chart.yaml + waldur.imageTag + waldur.homeport.imageTag
│   └── test-bundled-rabbitmq-kind.sh  # Boots the bundled broker on a kind cluster of one IP family (CI)
├── postgresql-values.yaml        # Reference values for PostgreSQL as a separate release
├── rmq-values.yaml               # Reference values for RabbitMQ as a separate release
└── README.md                     # User-facing install instructions
```

## Chart structure

- Single chart `waldur` (no umbrella, no subcharts beyond the two backing-service dependencies).
- Two optional dependencies declared in `Chart.yaml`, gated by conditions in values, both
  from CloudPirates (`oci://registry-1.docker.io/cloudpirates`) on official upstream images:
  - `postgres` aliased `postgresql` (cond `postgresql.enabled`) — single-node Postgres for dev/test.
  - `rabbitmq` (cond `rabbitmq.enabled`) — task queue for Celery workers.
- The aliases are load-bearing: they make the subchart fullnames `<release>-postgresql` /
  `<release>-rabbitmq`, which `_helpers.tpl` derives Service and Secret names from.
- For production use `externalDB` with a Postgres operator (`docs/postgres-operator.md`) and an
  operator-managed broker (`docs/rabbitmq-operator.md`). There is no in-chart HA path.
- Mastermind image: `waldur.imageName` / `waldur.imageTag` (defaults to `opennode/waldur-mastermind`).
- Homeport image: `waldur.homeport.imageName` / `waldur.homeport.imageTag`.

## Key template families

- **Deployments**: `deployment-api.yaml`, `deployment-worker.yaml`, `deployment-beat.yaml`, `deployment-homeport.yaml`, `deployment-metrics-exporter.yaml`, `deployment-uvk-everypay.yaml`, `deployment-waldur-db-restore.yaml`.
- **Cronjobs**: `cronjob-waldur-cleanup.yaml`, `cronjob-waldur-db-backup.yaml` + `-rotation`, `cronjob-waldur-saml2-metadata-sync.yaml`.
- **Configmaps** (`config-*.yaml`): every server-side config file is rendered into a configmap and mounted into the pod. Adding a new config file means adding both the configmap template and the volume mount in the relevant deployment.
- **Init jobs**: `job-init-whitelabeling.yaml` is a `post-install,post-upgrade` hook with `before-hook-creation` delete policy, so Helm replaces it on every upgrade; nothing has to be deleted by hand first. `helm uninstall` leaves hook Jobs behind, which is why CI's cleanup deletes it explicitly.
- **Ingresses**: separate ingresses per surface (`ingress-api.yaml`, `ingress-api-admin.yaml`, `ingress-homeport.yaml`, `ingress-rmq-ws.yaml`, `ingress-uvk-everypay.yaml`). Cert-manager `letsencrypt-issuer.yaml` and `certificate-*.yaml` for TLS.
- **Network policies** are opt-in; gate by values when adding new ones.
- **HPAs**: `hpa-api.yaml`, `hpa-worker.yaml` — only rendered when `hpa.api.enabled` / `hpa.celery.enabled` is true.
- **Kubernetes floor**: `kubeVersion: ">=1.23.0-0"` in `Chart.yaml` (autoscaling/v2, Job TTL, dual-stack Services). Do not add `.Capabilities.KubeVersion` fallbacks for older APIs; raise the floor instead.
- **Traefik middlewares** (`traefik-middleware-*.yaml`): rendered only when the cluster uses Traefik as its ingress controller.

## Local development workflow

```bash
# Pull chart dependencies
helm dependency update waldur/

# Lint
helm lint waldur/
helm lint waldur/ -f waldur/test/values.yaml

# Render templates without installing
helm template waldur waldur/ -f waldur/test/values.yaml --output-dir /tmp/rendered --debug

# Unit tests (helm-unittest plugin required)
helm plugin install https://github.com/helm-unittest/helm-unittest.git --version v0.8.2
helm unittest waldur/

# Dry-run install
helm install waldur waldur/ -f waldur/test/values.yaml --dry-run --debug

# Full install on a test cluster (minikube/etc.)
helm install waldur waldur/ -f waldur/test/values.yaml --wait --timeout 20m0s
```

`waldur/test/values.yaml` is the canonical fixture for CI tests — keep it install-able so `Test release installation and readiness` passes.

## Version bumping

```bash
./scripts/set-version.sh 8.0.10
```

Updates atomically:

- `waldur/Chart.yaml` → `version` and `appVersion`
- `waldur/values.yaml` → `waldur.imageTag` (mastermind)
- `waldur/values.yaml` → `waldur.homeport.imageTag`

Always use the script (BSD/GNU-portable sed) rather than hand-editing.

## CI behaviour

CI pulls templates from `waldur/waldur-pipelines`. Jobs:

| Job | When | What |
|---|---|---|
| `Run linter` | MRs, master, tags | `helm dep update` + `helm lint` (twice: default & test values) + `helm unittest`, then renders templates and `py_compile`s the rendered override config |
| `Validate release installation (dry-run)` | MRs, master, tags | `helm install --dry-run --debug` against the test k8s cluster |
| `Test release installation and readiness` | MRs / scheduled / triggered, when `waldur/**` changed | Cleans up the previous test release and its Matrix state (`helm uninstall --wait`, leftover jobs/PVCs, the Matrix setup Secret and settings), then a real `helm install --wait --timeout 20m0s` on the test cluster, then `helm list`; one job, so the `waldur-helm-test` resource group keeps pipelines from interleaving |
| `Test bundled RabbitMQ on kind` | master, tags, scheduled; MRs touching chart deps, values, the RabbitMQ IPv6 wiring or the script | `scripts/test-bundled-rabbitmq-kind.sh` per IP family (`ipv4`, `ipv6`, `dual`): a kind cluster in the job's docker-in-docker, the default-values broker applied, then readiness, no restarts or boot errors, listener connectivity, and `-proto_dist inet6_tcp` on IPv6-only only. Run it locally with `KIND_API_PORT=16443 scripts/test-bundled-rabbitmq-kind.sh ipv4` |
| `Test bundled RabbitMQ upgrade on kind` | scheduled (nightly); MRs touching chart deps, values, the RabbitMQ IPv6 wiring or the script | Same script with `--upgrade-from latest-stable` (override with `UPGRADE_FROM=<chart version>`): the latest stable published chart's broker, loaded with persistent messages in a classic and a quorum queue and a user, is upgraded to this checkout's broker, which must come up ready with the data intact |
| `Publish new chart version and update docs on github` | on tag | Packages the chart, pushes to the `gh-pages` branch (the `waldur.github.io/waldur-helm/` index) |
| `Check for deprecated Kubernetes resources` | periodic | Catches drift against current k8s APIs |
| `Scan images` | master / tags / scheduled; MRs touching chart values, templates or deps | Grype scan of every image in a render with all image-bearing components on (`waldur/test/values-image-scan.yaml`); fixable High+ findings fail it, `allow_failure`. Enable new optional images in that file. Accepted findings go in `.grype.yaml` |

CI cluster credentials are in `K8S_CONFIG_WALDUR_HELM_TEST` (GitLab CI variable).

## Conventions / gotchas

- **Configmap + volume mount**: new server-side config files require (a) `config-*.yaml` template, (b) volume + volumeMount in every relevant deployment, (c) corresponding entry in `values.yaml`.
- **override.conf.py lives in `_override-conf.tpl`** (`waldur.overrideConf`), not inline in `config-override.yaml`, so Deployments can hash it. A new Deployment that mounts `api-override-config` needs `checksum/override-config: {{ include "waldur.overrideConf" . | sha256sum }}` on its pod template, or it keeps stale settings across upgrades (`tests/config-override-checksum_test.yaml` lists the current ones).
- **Subchart upgrades**: bump the version in `Chart.yaml` only after testing locally, then run `helm dep update waldur/` and inspect `Chart.lock`. The CloudPirates charts release very frequently and pin images by digest, so a chart bump is also an image bump.
- **`externalDB` wins**: when `externalDB.enabled` is true the bundled `postgresql` subchart is ignored by the helpers, so do not enable both and expect the subchart to be used.
- **`docs/` content is synced** into the `waldur-docs` repo via `external-sources.yml` there. Edit here; don't edit the synced copy in waldur-docs.
- **Test values matter**: `waldur/test/values.yaml` is what CI installs. New required values must land there too or the install job fails.
- **Skip flags**: most CI jobs honour `SKIP_TESTS=true|yes` to bail out — useful for docs-only changes.

## When to invoke this chart from the workspace

`waldur-mastermind`, `waldur-homeport`, and `js-client` are the source repos that produce the Docker images this chart consumes. When a backend or frontend MR adds a new mandatory configuration option, this chart needs a matching update:

1. Add the option to `waldur/values.yaml` with a safe default.
2. Render it into the appropriate `config-*.yaml` configmap (or env var on the deployment).
3. Add a unit test in `waldur/tests/` if the value affects rendered output.
4. Document it in `docs/components.md` (or the relevant section under `docs/`).

For Docker-only deployments (no Kubernetes), the analogous changes live in `waldur-docker-compose`.
