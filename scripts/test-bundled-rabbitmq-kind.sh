#!/usr/bin/env bash
# Boot the bundled RabbitMQ, as the chart renders it by default, on a throwaway
# kind cluster of one IP family, and check that it becomes ready with the Erlang
# distribution that family needs.
#
#   scripts/test-bundled-rabbitmq-kind.sh <ipv4|ipv6|dual>
#   scripts/test-bundled-rabbitmq-kind.sh <ipv4|ipv6|dual> --upgrade-from <version|latest-stable>
#
# With --upgrade-from, the broker of that published chart version
# (https://waldur.github.io/waldur-helm, "latest-stable" = newest non-prerelease)
# is started first and loaded with persistent messages in a classic and a quorum
# queue plus a user; then this checkout's broker is applied over it, and the same
# checks run, plus that the messages and the user survived. That is the path an
# operator takes with `helm upgrade`, and the one a broker bump can break for
# existing installs while fresh installs still boot.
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
#
# Images come from Docker Hub unless redirected: KIND_NODE_IMAGE names the kind
# node image (pass kind's own pinned one through a mirror), and
# BROKER_IMAGE_REGISTRY a Docker Hub mirror (e.g. registry.hpc.ut.ee/mirror)
# for the broker's images, rabbitmq and its busybox init container. It is set
# as global.imageRegistry, which the chart sets and which wins over the
# subchart's image.registry.
set -euo pipefail

usage="usage: $0 <ipv4|ipv6|dual> [--upgrade-from <version|latest-stable>]"
family=${1:?$usage}
case "$family" in ipv4 | ipv6 | dual) ;; *) echo "unknown IP family: $family" >&2; exit 2 ;; esac
upgrade_from=
if [ $# -gt 1 ]; then
    [ "$2" = --upgrade-from ] && [ -n "${3:-}" ] || { echo "$usage" >&2; exit 2; }
    upgrade_from=$3
fi
chart_repo=${WALDUR_CHART_REPO:-https://waldur.github.io/waldur-helm}
messages=50
api_host=${KIND_API_HOST:-127.0.0.1}
api_port=${KIND_API_PORT:-6443}
cluster=waldur-rmq-$family
ns=rmq
chart_dir=$(cd "$(dirname "$0")/../waldur" && pwd)
work=$(mktemp -d)
export KUBECONFIG=$work/kubeconfig
# Keep the chart repository this script adds out of the user's helm config, so
# "latest-stable" always comes from a fresh index.
export HELM_REPOSITORY_CONFIG=$work/helm/repositories.yaml
export HELM_REPOSITORY_CACHE=$work/helm/cache

pf_pid=
cleanup() {
    [ -z "$pf_pid" ] || kill "$pf_pid" 2>/dev/null || true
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

phase=install
fail() {
    echo "FAIL ($family, $phase): $*" >&2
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
kind create cluster --name "$cluster" --config "$work/kind.yaml" --kubeconfig "$KUBECONFIG" --wait 180s \
    ${KIND_NODE_IMAGE:+--image "$KIND_NODE_IMAGE"} ||
    { echo "FAIL ($family): kind could not create the cluster" >&2; exit 1; }
kubectl config set-cluster "kind-$cluster" --server "https://$api_host:$api_port" >/dev/null
kubectl -n kube-system wait pod -l k8s-app=kube-dns --for=condition=Ready --timeout=180s ||
    { echo "FAIL ($family): cluster DNS not ready" >&2; kubectl get pods -A -o wide || true; exit 1; }

# Only the broker: the subchart's objects and the chart's IPv6 wiring, from the
# chart's default values (so the default image tag is what gets tested).
image_overrides=()
if [ -n "${BROKER_IMAGE_REGISTRY:-}" ]; then
    image_overrides=(--set "global.imageRegistry=$BROKER_IMAGE_REGISTRY")
fi
render_broker() { # render_broker <chart dir> <output file>
    helm template waldur "$1" --namespace "$ns" ${image_overrides[@]+"${image_overrides[@]}"} \
        --set rabbitmq.enabled=true \
        --set postgresql.enabled=false \
        --set rabbitmq.resources.requests.cpu=250m \
        --set rabbitmq.resources.requests.memory=512Mi >"$2.all"
    awk '
        /^---/ { if (keep) printf "%s", doc; doc = ""; keep = 0 }
        { doc = doc $0 "\n" }
        /^# Source: waldur\/charts\/rabbitmq\/templates\// && !/\/tests\// { keep = 1 }
        /^# Source: waldur\/templates\/config-rabbitmq-ipv6\.yaml/ { keep = 1 }
        END { if (keep) printf "%s", doc }
    ' "$2.all" >"$2"
    grep -q "kind: StatefulSet" "$2" || fail "no RabbitMQ StatefulSet in the render of $1"
    grep -q "name: waldur-rabbitmq-ipv6" "$2" || fail "no IPv6 wiring ConfigMap in the render of $1"
}

broker_image() { grep -m1 -o 'image: .*rabbitmq:[^"]*' "$1" | sed 's/^image: "*//'; }

exec_rmq() { kubectl -n "$ns" exec waldur-rabbitmq-0 -c rabbitmq -- "$@"; }

# The management API through a port-forward on a free local port (a fixed one
# could reach a RabbitMQ already running on a workstation). It follows the pod,
# so it is restarted after the broker pod is replaced.
api_port_local=
start_api() {
    if [ -n "$pf_pid" ]; then
        kill "$pf_pid" 2>/dev/null || true
        wait "$pf_pid" 2>/dev/null || true
    fi
    # Created here, not by the redirect below: the background child opens that
    # one, so the sed in the loop could otherwise run before the file exists
    # and, under set -e and pipefail, end the script without a word.
    : >"$work/port-forward.log"
    kubectl -n "$ns" port-forward pod/waldur-rabbitmq-0 :15672 >>"$work/port-forward.log" 2>&1 &
    pf_pid=$!
    for _ in $(seq 1 30); do
        kill -0 "$pf_pid" 2>/dev/null || break
        api_port_local=$(sed -n 's/^Forwarding from 127\.0\.0\.1:\([0-9]*\) .*/\1/p' "$work/port-forward.log" | head -n1)
        if [ -n "$api_port_local" ] &&
            curl -fsS -o /dev/null -u waldur:waldur "http://127.0.0.1:$api_port_local/api/overview" 2>/dev/null; then
            return 0
        fi
        sleep 2
    done
    cat "$work/port-forward.log" >&2
    fail "management API not reachable through the port-forward"
}
api() { # api <method> <path> [json]
    curl -fsS -u waldur:waldur -X "$1" -H 'content-type: application/json' \
        "http://127.0.0.1:$api_port_local/api$2" ${3:+-d "$3"}
}
queue_messages() { api GET "/queues/%2F/$1" | grep -o '"messages":[0-9]*' | head -n1 | cut -d: -f2; }
wait_for_messages() { # the management stats lag behind publishing and restarts
    local queue=$1 count=
    for _ in $(seq 1 30); do
        count=$(queue_messages "$queue" || true)
        [ "$count" = "$messages" ] && return 0
        sleep 2
    done
    fail "queue $queue holds ${count:-no} messages, expected $messages"
}

seed() {
    start_api
    api PUT /queues/%2F/upgrade_classic '{"durable":true}' >/dev/null
    api PUT /queues/%2F/upgrade_quorum '{"durable":true,"arguments":{"x-queue-type":"quorum"}}' >/dev/null
    for i in $(seq 1 "$messages"); do
        for queue in upgrade_classic upgrade_quorum; do
            api POST /exchanges/%2F/amq.default/publish \
                "{\"properties\":{\"delivery_mode\":2},\"routing_key\":\"$queue\",\"payload\":\"m$i\",\"payload_encoding\":\"string\"}" |
                grep -q '"routed":true' || fail "message $i was not routed to $queue"
        done
    done
    api PUT /users/upgrade_probe '{"password":"upgrade-probe","tags":""}' >/dev/null
    wait_for_messages upgrade_classic
    wait_for_messages upgrade_quorum
    echo "Seeded $messages persistent messages into a classic and a quorum queue, and a user"
}

verify_data() {
    start_api
    wait_for_messages upgrade_classic
    wait_for_messages upgrade_quorum
    api GET /users/upgrade_probe | grep -q '"name":"upgrade_probe"' || fail "user upgrade_probe is gone"
    echo "Data kept: $messages messages in each queue, user upgrade_probe"
}

# kubectl apply, not helm upgrade: the broker objects are the same, but objects a
# newer chart drops are not pruned, which helm would do.
deploy() { # deploy <rendered file>
    kubectl -n "$ns" apply -f "$1" >"$work/apply.log" 2>&1 ||
        { cat "$work/apply.log" >&2; fail "the cluster rejected the broker objects"; }
    kubectl -n "$ns" rollout status statefulset/waldur-rabbitmq --timeout=6m || fail "broker did not become ready"
}

check_broker() { # check_broker <expected image> [baseline]
    local image restarts dist
    image=$(kubectl -n "$ns" get pod waldur-rabbitmq-0 -o 'jsonpath={.spec.containers[?(@.name=="rabbitmq")].image}')
    [ "$image" = "$1" ] || fail "broker pod runs $image, expected $1"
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
    if [ "${2:-}" = baseline ]; then
        : # charts before #22 run inet6 on IPv4 pods too; it worked up to OTP 27
    elif [ "$family" = ipv6 ]; then
        [ -n "$dist" ] || fail "IPv6-only broker runs without -proto_dist inet6_tcp"
    else
        [ -z "$dist" ] || fail "$family broker runs with -proto_dist inet6_tcp"
    fi
    echo "Broker ready: $image on $(kubectl -n "$ns" get pod waldur-rabbitmq-0 -o 'jsonpath={.status.podIPs[*].ip}'), distribution ${dist:-inet_tcp}"
}

kubectl create namespace "$ns" >/dev/null
render_broker "$chart_dir" "$work/rabbitmq.yaml"
target_image=$(broker_image "$work/rabbitmq.yaml")

if [ -z "$upgrade_from" ]; then
    echo "Broker image: $target_image"
    deploy "$work/rabbitmq.yaml"
    check_broker "$target_image"
    echo "OK ($family): fresh install of $target_image"
    exit 0
fi

if [ "$upgrade_from" = latest-stable ]; then
    helm repo add waldur-upgrade-test "$chart_repo" >/dev/null
    upgrade_from=$(helm search repo waldur-upgrade-test/waldur | awk 'NR == 2 { print $2 }')
    [ -n "$upgrade_from" ] || fail "no stable waldur chart in $chart_repo"
fi
helm pull waldur --repo "$chart_repo" --version "$upgrade_from" --untar --untardir "$work/from" ||
    fail "cannot fetch waldur chart $upgrade_from from $chart_repo"
render_broker "$work/from/waldur" "$work/rabbitmq-from.yaml"
from_image=$(broker_image "$work/rabbitmq-from.yaml")
echo "Upgrade: chart $upgrade_from ($from_image) -> this checkout ($target_image)"

phase="baseline $upgrade_from"
deploy "$work/rabbitmq-from.yaml"
check_broker "$from_image" baseline
old_uid=$(kubectl -n "$ns" get pod waldur-rabbitmq-0 -o 'jsonpath={.metadata.uid}')
seed

phase=upgrade
deploy "$work/rabbitmq.yaml"
new_uid=$(kubectl -n "$ns" get pod waldur-rabbitmq-0 -o 'jsonpath={.metadata.uid}')
if [ "$new_uid" = "$old_uid" ]; then
    echo "Note: the broker StatefulSet did not change between the two charts; the pod was not replaced"
fi
check_broker "$target_image"
verify_data
exec_rmq rabbitmqctl -q list_feature_flags name state | awk '$1 != "name" && $2 != "enabled" { print "Feature flag left for the operator to enable: " $1 }'
echo "OK ($family): upgrade from chart $upgrade_from ($from_image) to $target_image"
