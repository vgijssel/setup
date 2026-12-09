#!/usr/bin/env bash
# Port-forward the Rancher UI to localhost.
#
# Rancher runs INSIDE the k3k virtual cluster, so there is no Ingress or
# LoadBalancer on the host to aim a browser at — and since the 2026-12-08 rebuild
# there is no working external exposure at all: `rancher-exposure` is delivered by
# a GitRepo that no longer exists, so nothing claims 192.168.20.8. This is the way
# in until that is restored, and it stays useful afterwards as the path that does
# not depend on DNS, on the VIP, or on the exposure bundle being correct.
#
# What it forwards. k3k syncs the virtual cluster's `cattle-system/rancher` Service
# onto the host as a ClusterIP in the k3k namespace, under a generated name. That
# host copy is what this forwards, found BY ANNOTATION (`k3k.io/name: rancher`)
# rather than by name, because the generated name changes whenever the Service is
# recreated — as it just was.
#
# WHY NOT `ssh -L`, which would need no kubectl at all: the Harvester nodes run
# `AllowTcpForwarding no`, so ssh port forwarding is refused outright and fails as
# a silent connection timeout rather than an error. Measured 2026-12-09. The
# kubeconfig path below is the way that works.
#
# The kubeconfig is fetched over SSH on every run and deleted on exit, so nothing
# persists locally and there is no stale context to aim at the wrong cluster. It is
# the node's own /etc/rancher/rke2/rke2.yaml with the server rewritten from
# 127.0.0.1 to a reachable address, which is the only edit it needs.
#
# This is cluster-admin on Harvester for as long as it runs. It binds 127.0.0.1
# only, never a LAN interface.
#
# Usage:
#   moon run hypervisor:rancher_forward                 # https://127.0.0.1:8443
#   moon run hypervisor:rancher_forward -- --port 9443  # a different local port
#
# Press Ctrl-C to stop. Expect a browser TLS warning: Rancher presents its own
# dynamiclistener certificate, whose SANs name the service and the VIP, never
# 127.0.0.1. That warning is the expected state here, not a sign of interception.
#
# Environment:
#   HARVESTER_NODES        seed node addresses to find a live one through
#   HARVESTER_SSH_USER     SSH user on the nodes (default: rancher)
#   HARVESTER_API          API address to point the kubeconfig at (default the VIP)
#   HARVESTER_K3K_NAMESPACE  namespace holding the synced Service (default rancher-k3k)
#   RANCHER_FORWARD_PORT   local port to bind (default 8443)

# SC2310: kubectl_local() is deliberately called in `if` conditions — whether an
# API address answers is something this script tests rather than asserts.
# shellcheck disable=SC2310
set -euo pipefail

SEED_NODES="${HARVESTER_NODES:-192.168.20.10 192.168.20.11 192.168.20.12}"
SSH_USER="${HARVESTER_SSH_USER:-rancher}"
REMOTE_KUBECONFIG="${HARVESTER_KUBECONFIG:-/etc/rancher/rke2/rke2.yaml}"
# The management VIP. Tried first because it is the documented management address
# and survives a node being down; the control node is the fallback below.
API_ADDRESS="${HARVESTER_API:-192.168.20.9:6443}"
K3K_NAMESPACE="${HARVESTER_K3K_NAMESPACE:-rancher-k3k}"
LOCAL_PORT="${RANCHER_FORWARD_PORT:-8443}"

while [[ $# -gt 0 ]]; do
  case "$1" in
  --port)
    LOCAL_PORT="${2:?--port needs a value}"
    shift
    ;;
  -h | --help)
    # Two expressions, not one `# \?`: BSD sed's BRE has no optional operator, so
    # `\?` would be matched literally and nothing would be stripped.
    sed -n '2,43p' "${BASH_SOURCE[0]}" | sed -e 's|^# ||' -e 's|^#||'
    exit 0
    ;;
  *)
    echo "ERROR: unknown argument '$1' (try --help)" >&2
    exit 2
    ;;
  esac
  shift
done

log() { echo "==> $*"; }
die() {
  echo "ERROR: $*" >&2
  exit 1
}

require() { command -v "$1" >/dev/null 2>&1 || {
  echo "ERROR: '$1' is required but not found" >&2
  exit 1
}; }
require ssh
require jq

# Unlike shutdown.sh and resume.sh, this one DOES need a local kubectl: the whole
# point is a local listening socket, which a kubectl running on the node cannot
# give us. Prefer the hermit-pinned binary over whatever is on PATH.
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
if [[ -x "${REPO_ROOT}/bin/kubectl" ]]; then
  KUBECTL="${REPO_ROOT}/bin/kubectl"
else
  require kubectl
  KUBECTL="$(command -v kubectl)"
fi

SSH_OPTS=(-n -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10)

log "Looking for a reachable node among: ${SEED_NODES}"
CONTROL_NODE=""
for seed in ${SEED_NODES}; do
  if ssh "${SSH_OPTS[@]}" "${SSH_USER}@${seed}" true >/dev/null 2>&1; then
    CONTROL_NODE="${seed}"
    break
  fi
  echo "      ${seed} unreachable"
done
[[ -n "${CONTROL_NODE}" ]] ||
  die "cannot SSH to any node as '${SSH_USER}' (tried: ${SEED_NODES})"

ssh "${SSH_OPTS[@]}" "${SSH_USER}@${CONTROL_NODE}" sudo -n true >/dev/null 2>&1 ||
  die "passwordless sudo unavailable for ${SSH_USER} on ${CONTROL_NODE}; it is needed to read ${REMOTE_KUBECONFIG}"

# mktemp then chmod before writing: the file carries cluster-admin credentials, so
# it must never exist group- or world-readable even briefly.
KUBECONFIG_TMP="$(mktemp "${TMPDIR:-/tmp}/harvester-kubeconfig.XXXXXX")"
chmod 600 "${KUBECONFIG_TMP}"
# Stops the forward as well as removing the credentials. Both halves matter: a
# kubectl left running holds the cluster-admin kubeconfig open even after the file
# is unlinked.
cleanup() {
  if [[ -n "${PF_PID:-}" ]]; then kill "${PF_PID}" 2>/dev/null || true; fi
  rm -f "${KUBECONFIG_TMP}"
}
trap cleanup EXIT INT TERM

log "Fetching the node kubeconfig from ${CONTROL_NODE}"
# SC2029: expanding client-side is intended — REMOTE_KUBECONFIG is a local setting
# and the remote shell should receive the resolved path.
# shellcheck disable=SC2029
ssh "${SSH_OPTS[@]}" "${SSH_USER}@${CONTROL_NODE}" "sudo -n cat ${REMOTE_KUBECONFIG}" >"${KUBECONFIG_TMP}" 2>/dev/null
[[ -s "${KUBECONFIG_TMP}" ]] || die "fetched an empty kubeconfig from ${CONTROL_NODE}"

kubectl_local() { "${KUBECTL}" --kubeconfig "${KUBECONFIG_TMP}" "$@"; }

# The node's copy points at 127.0.0.1, which means the node itself. Rewrite it to
# something reachable from here, trying the VIP first and falling back to the node
# we already reached — a VIP that has not come back after a restart is exactly the
# situation in which this script is most needed.
retarget() { sed -i.bak "s|server: https://127.0.0.1:6443|server: https://$1|" "${KUBECONFIG_TMP}" && rm -f "${KUBECONFIG_TMP}.bak"; }

retarget "${API_ADDRESS}"
if kubectl_local get --raw /version >/dev/null 2>&1; then
  log "Kubernetes API reachable at ${API_ADDRESS}"
else
  log "API not reachable at ${API_ADDRESS}; falling back to ${CONTROL_NODE}:6443"
  sed -i.bak "s|server: https://${API_ADDRESS}|server: https://${CONTROL_NODE}:6443|" "${KUBECONFIG_TMP}"
  rm -f "${KUBECONFIG_TMP}.bak"
  kubectl_local get --raw /version >/dev/null 2>&1 ||
    die "Kubernetes API unreachable at both ${API_ADDRESS} and ${CONTROL_NODE}:6443"
fi

# By annotation, not by name. See the header.
log "Finding the synced Rancher Service in ${K3K_NAMESPACE}"
RANCHER_SVC="$(kubectl_local -n "${K3K_NAMESPACE}" get svc -o json 2>/dev/null |
  jq -r '.items[]
    | select(.metadata.annotations."k3k.io/name" == "rancher")
    | select(.metadata.annotations."k3k.io/namespace" == "cattle-system")
    | .metadata.name' | head -1)"

[[ -n "${RANCHER_SVC}" ]] ||
  die "no Service in ${K3K_NAMESPACE} is annotated k3k.io/name=rancher.
If the rancher-k3k addon is disabled or still installing, Rancher is not running
yet — check 'kubectl -n ${K3K_NAMESPACE} get pods' and the addon status."

# An unready endpoint forwards to a socket that resets, which reads as a browser
# error rather than as "Rancher is still starting". Say which it is.
READY="$(kubectl_local -n "${K3K_NAMESPACE}" get endpointslice \
  -l "kubernetes.io/service-name=${RANCHER_SVC}" -o json 2>/dev/null |
  jq -r '[.items[].endpoints[]? | select(.conditions.ready == true)] | length' || echo 0)"
[[ "${READY}" -gt 0 ]] ||
  die "Service ${RANCHER_SVC} has no ready endpoints — Rancher is not serving yet.
Wait for the rancher pod in ${K3K_NAMESPACE} to be Running and retry."

cat <<EOF

==> Rancher UI:  https://127.0.0.1:${LOCAL_PORT}/dashboard/

    service    ${K3K_NAMESPACE}/${RANCHER_SVC}
    via        ${CONTROL_NODE} (kubeconfig fetched over SSH, deleted on exit)
    endpoints  ${READY} ready

    Expect a TLS warning: the certificate's SANs do not name 127.0.0.1. That is
    expected here.

    On a freshly rebuilt Rancher the first-login password is the literal declared
    in ../src/harvester-addons/addon-rancher-k3k.yaml. CHANGE IT IMMEDIATELY —
    it is committed in a public repository and is a bootstrap credential only.

    Ctrl-C to stop.

EOF

# Backgrounded and waited on, rather than run in the foreground, and that is not
# stylistic. Two traps are being avoided:
#
#   - `exec kubectl` would replace this shell, so the EXIT trap would never run and
#     a cluster-admin kubeconfig would be left in TMPDIR — the one thing this script
#     must not do.
#   - a plain foreground `kubectl` is barely better. Bash DEFERS trap handlers while
#     it waits on a foreground child, so a signal delivered to this shell alone is
#     not acted on until the child exits, and the child never saw it. Measured:
#     SIGINT to the script left kubectl running and the kubeconfig on disk. Ctrl-C
#     in a terminal happens to work because the tty signals the whole process group,
#     but `moon run` and anything else that signals one pid would leak.
#
# With `&` plus `wait`, the INT/TERM trap runs immediately and kills the child.
# `|| true` keeps the interrupted wait (130) from reporting as a failure.
"${KUBECTL}" --kubeconfig "${KUBECONFIG_TMP}" -n "${K3K_NAMESPACE}" \
  port-forward "svc/${RANCHER_SVC}" "${LOCAL_PORT}:443" &
PF_PID=$!
wait "${PF_PID}" || true
