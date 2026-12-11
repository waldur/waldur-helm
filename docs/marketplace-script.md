# Waldur Marketplace script plugin setup

Available options in `values.yaml`:

- `waldur.marketplace.script.enabled` - enable/disable plugin

- `waldur.marketplace.script.dockerImages` - images the scripts run in. Each key is the name an
  offering refers to in its `language` option; each value is a map with the `image` to run and
  the `command` that executes the script file:

    ```yaml
    waldur:
      marketplace:
        script:
          dockerImages:
            python:
              image: "python:3.12-alpine"
              command: python
            shell:
              image: "alpine:3"
              command: sh
            ansible:
              image: "alpine/ansible:2.18.6"
              command: ansible-playbook
    ```

    When set, the value replaces Waldur's built-in `python`, `shell` and `ansible` entries
    rather than adding to them, so list every entry your offerings use. The value is applied on
    every install and upgrade and locked against changes in the Waldur configuration UI; add
    entries here, not in the UI. Left empty (`{}`), it changes nothing: a fresh install keeps the
    built-in entries, and clearing a value set earlier does not restore them. An entry that is
    not a map with `image` and `command` fails the chart rendering.

- `waldur.marketplace.script.k8sNamespace` - Kubernetes namespace, where jobs will be executed; default: `default`
- `waldur.marketplace.script.kubeconfigPath` - path to local file with kubeconfig content

- `waldur.marketplace.script.kubeconfig` - kubeconfig file content takes precedence over `.kubeconfigPath` option

- `waldur.marketplace.script.jobTimeout` - timeout for Kubernetes jobs

## Isolating script Jobs

Service providers run code of their choosing in these Jobs, with the variables of their
offering's `environ` (often API tokens) set in the Job spec. Recent Waldur versions do not mount
a ServiceAccount token into the Jobs and run them without privilege escalation, but where they
run and what they can reach is up to the cluster:

- Set `waldur.marketplace.script.k8sNamespace` to a namespace used only for script Jobs. The
  default is `default`; an empty value means the namespace Waldur itself runs in, next to its
  database and broker. The chart does not create the namespace.
- Give Waldur's kubeconfig user a Role in that namespace and no ClusterRole. These are the calls
  Waldur makes:

    ```yaml
    apiVersion: rbac.authorization.k8s.io/v1
    kind: Role
    metadata:
      name: waldur-script-runner
      namespace: waldur-scripts
    rules:
      - apiGroups: ["batch"]
        resources: [jobs]
        verbs: [create, list, delete]
      - apiGroups: ["batch"]
        resources: [jobs/status]
        verbs: [get]
      - apiGroups: [""]
        resources: [configmaps]
        verbs: [create, list, delete]
      - apiGroups: [""]
        resources: [pods]
        verbs: [list]
      - apiGroups: [""]
        resources: [pods/log]
        verbs: [get]
    ```

  Anyone else who may read Jobs or Pods there, including a cluster-wide `view` binding, can
  read the `environ` values.
- Enforce Pod Security `baseline` on the namespace (`restricted` refuses the built-in images,
  which run as root), and consider a ResourceQuota on the number of Jobs.
- Deny traffic the scripts do not need. A default-deny policy for the Jobs' pods, with DNS and
  HTTPS to public addresses added back, for example:

    ```yaml
    apiVersion: networking.k8s.io/v1
    kind: NetworkPolicy
    metadata:
      name: waldur-script-jobs
      namespace: waldur-scripts
    spec:
      podSelector:
        matchLabels:
          app: waldur-marketplace-script-job
      policyTypes: [Ingress, Egress]
      egress:
        - to:
            - namespaceSelector:
                matchLabels:
                  kubernetes.io/metadata.name: kube-system
              podSelector:
                matchLabels:
                  k8s-app: kube-dns
          ports:
            - {protocol: UDP, port: 53}
            - {protocol: TCP, port: 53}
        - to:
            - ipBlock:
                cidr: 0.0.0.0/0
                except:
                  - 10.0.0.0/8
                  - 172.16.0.0/12
                  - 192.168.0.0/16
                  - 100.64.0.0/10
                  - 169.254.0.0/16
            - ipBlock:
                cidr: ::/0
                except: [fc00::/7, fe80::/10]
          ports:
            - {protocol: TCP, port: 443}
    ```

    It blocks the usual private, carrier-grade NAT and link-local ranges, which covers the
    cloud metadata endpoint. If your cluster's pod or Service ranges fall outside them, add those
    ranges to `except`. A managed cluster's public API endpoint stays reachable on 443, but the
    Jobs carry no token for it. The DNS rule matches CoreDNS with its usual labels; NodeLocal
    DNSCache or OpenShift DNS need their own rule. A policy takes effect only with a network
    plugin that enforces NetworkPolicy.
