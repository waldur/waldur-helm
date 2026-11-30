#!/usr/bin/env bash
# Boot the bundled RabbitMQ, as the chart renders it by default, on a throwaway
# kind cluster of one IP family, and check that it becomes ready with the Erlang
# distribution that family needs.
#
#   scripts/test-bundled-rabbitmq-kind.sh <ipv4|ipv6|dual>
#
# Why a real cluster: the IPv6 wiring in templates/config-rabbitmq-ipv6.yaml is
# decided at container start from the pod's own addressing, and a broker image
# bump changes the Erlang release underneath it. Rendering cannot catch either:
# rabbitmq 4.4 (Erlang/OTP 29) aborted with `epmd_error ... nxdomain` on every
# IPv4-only cluster while every render and unit test passed (#22).
#
# Needs docker, kind, kubectl and helm on PATH, and chart dependencies in
# waldur/charts (helm dependency update waldur/). KIND_API_HOST/KIND_API_PORT
# say where this shell reaches the kind API server: "docker" under GitLab's
# docker-in-docker service, 127.0.0.1 (the default) on a workstation.
set -euo pipefail

family=${1:?usage: $0 <ipv4|ipv6|dual>}
case "$family" in ipv4 | ipv6 | dual) ;; *) echo "unknown IP family: $family" >&2; exit 2 ;; esac
api_host=${KIND_API_HOST:-127.0.0.1}
api_port=${KIND_API_PORT:-6443}
cluster=waldur-rmq-$family
ns=rmq
chart_dir=$(cd "$(dirname "$0")/../waldur" && pwd)
work=$(mktemp -d)
export KUBECONFIG=$work/kubeconfig

cleanup() {
    kind delete cluster --name "$cluster" >/dev/null 2>&1 || true
    rm -rf "$work"
}
trap cleanup EXIT

dump() {
    echo "----- diagnostics -----"
    kubectl -n "$ns" get pods -o wide || true
    kubectl -n "$ns" describe pod waldur-rabbitmq-0 | tail -n 30 || true
    kubectl -n "$ns" logs waldur-rabbitmq-0 -c rabbitmq --previous --tail=60 2>/dev/null || true
    kubectl -n "$ns" logs waldur-rabbitmq-0 -c rabbitmq --tail=60 || true
}

fail() {
    echo "FAIL ($family): $*" >&2
    dump
    exit 1
}

# Under docker-in-docker the API server must listen beyond the daemon's own
# loopback; on a workstation keep it on loopback.
api_listen=127.0.0.1
[ "$api_host" = 127.0.0.1 ] || [ "$api_host" = localhost ] || api_listen=0.0.0.0

cat >"$work/kind.yaml" <<EOF
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
networking:
  ipFamily: $family
  apiServerAddress: "$api_listen"
  apiServerPort: $api_port
kubeadmConfigPatches:
  - |
    kind: ClusterConfiguration
    apiServer:
      certSANs: ["$api_host", "127.0.0.1", "localhost"]
EOF

echo "Creating $family kind cluster"
kind create cluster --name "$cluster" --config "$work/kind.yaml" --kubeconfig "$KUBECONFIG" --wait 180s ||
    { echo "FAIL ($family): kind could not create the cluster" >&2; exit 1; }
kubectl config set-cluster "kind-$cluster" --server "https://$api_host:$api_port" >/dev/null
kubectl -n kube-system wait pod -l k8s-app=kube-dns --for=condition=Ready --timeout=180s ||
    { echo "FAIL ($family): cluster DNS not ready" >&2; kubectl get pods -A -o wide || true; exit 1; }

# Only the broker: the subchart's objects and the chart's IPv6 wiring, from the
# chart's default values (so the default image tag is what gets tested).
helm template waldur "$chart_dir" --namespace "$ns" \
    --set rabbitmq.enabled=true \
    --set postgresql.enabled=false \
    --set rabbitmq.resources.requests.cpu=250m \
    --set rabbitmq.resources.requests.memory=512Mi >"$work/all.yaml"
awk '
    /^---/ { if (keep) printf "%s", doc; doc = ""; keep = 0 }
    { doc = doc $0 "\n" }
    /^# Source: waldur\/charts\/rabbitmq\/templates\// && !/\/tests\// { keep = 1 }
    /^# Source: waldur\/templates\/config-rabbitmq-ipv6\.yaml/ { keep = 1 }
    END { if (keep) printf "%s", doc }
' "$work/all.yaml" >"$work/rabbitmq.yaml"
grep -q "kind: StatefulSet" "$work/rabbitmq.yaml" || fail "no RabbitMQ StatefulSet in the render"
grep -q "name: waldur-rabbitmq-ipv6" "$work/rabbitmq.yaml" || fail "no IPv6 wiring ConfigMap in the render"
echo "Broker image: $(grep -m1 -o 'image: .*rabbitmq:[^"]*' "$work/rabbitmq.yaml")"

kubectl create namespace "$ns" >/dev/null
kubectl -n "$ns" apply -f "$work/rabbitmq.yaml"
kubectl -n "$ns" rollout status statefulset/waldur-rabbitmq --timeout=6m || fail "broker did not become ready"

exec_rmq() { kubectl -n "$ns" exec waldur-rabbitmq-0 -c rabbitmq -- "$@"; }

restarts=$(kubectl -n "$ns" get pod waldur-rabbitmq-0 -o 'jsonpath={.status.containerStatuses[?(@.name=="rabbitmq")].restartCount}')
[ "$restarts" = 0 ] || fail "broker restarted $restarts time(s) before becoming ready"
if kubectl -n "$ns" logs waldur-rabbitmq-0 -c rabbitmq | grep -E "BOOT FAILED|nxdomain"; then
    fail "boot errors in the broker log"
fi

exec_rmq rabbitmq-diagnostics -q check_running
exec_rmq rabbitmq-diagnostics -q check_port_connectivity

# IPv6-only pods need the inet6 distribution; IPv4-only and dual-stack pods
# must keep the default, or Erlang/OTP 28+ cannot resolve the node's name.
# The oldest beam.smp is the broker; probes start CLI beams of their own.
dist=$(exec_rmq sh -c 'tr "\0" " " </proc/$(pgrep -o -f beam.smp)/cmdline' | grep -o -- '-proto_dist inet6_tcp' || true)
if [ "$family" = ipv6 ]; then
    [ -n "$dist" ] || fail "IPv6-only broker runs without -proto_dist inet6_tcp"
else
    [ -z "$dist" ] || fail "$family broker runs with -proto_dist inet6_tcp"
fi

echo "OK ($family): broker ready on $(kubectl -n "$ns" get pod waldur-rabbitmq-0 -o 'jsonpath={.status.podIPs[*].ip}'), distribution ${dist:-inet_tcp}"
