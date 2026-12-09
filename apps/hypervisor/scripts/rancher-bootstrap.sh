#!/usr/bin/env bash
# Restore GitOps in the Rancher virtual cluster after it has been rebuilt: label the
# Fleet local cluster, then apply the two GitRepos. Fleet takes it from there.
#
# Both halves are needed and neither is optional:
#
#   1. `cluster.blueora.ng/name=rancher` on fleet-local/local. Every bundle this
#      repo targets at Rancher selects on that label and ends with a terminal
#      doNotDeploy catch-all, so WITHOUT THE LABEL THE GITREPO DEPLOYS NOTHING. It
#      is a hand-applied bootstrap step, not declared in git — a bundle cannot label
#      the cluster it is selected onto. ../src/rancher-config/fleet.yaml documents it.
#   2. The GitRepos themselves, which a rebuilt Rancher has none of.
#
# It applies into the K3K VIRTUAL CLUSTER, not the host. Its API is a ClusterIP with
# no route from a workstation, so kubectl runs on a node against the kubeconfig k3k
# publishes as a Secret, and the manifests are piped in over stdin.
#
# THIS ALSO RESTORES THE GUEST CLUSTERS, and that is the consequential part. The
# GitRepo has `paths: [apps]`, so it delivers apps/trust/src/cluster and
# apps/access/src/cluster — the CAPI definitions for guests whose VMs are already
# running but whose CAPI state was lost with the rebuild. CAPI may adopt those VMs
# or may provision new machines alongside them. Nothing here can tell which, so the
# prompt says so and the run is worth watching rather than walking away from.
#
# Usage:
#   moon run hypervisor:rancher_bootstrap                # prompts first
#   moon run hypervisor:rancher_bootstrap -- --dry-run    # print the plan
#   moon run hypervisor:rancher_bootstrap -- --yes        # unattended
#
# Environment:
#   HARVESTER_NODES        seed node addresses to find a live one through
#   HARVESTER_SSH_USER     SSH user on the nodes (default: rancher)
#   HARVESTER_K3K_NAMESPACE  namespace holding the k3k cluster (default rancher-k3k)

# shellcheck disable=SC2310
set -euo pipefail

SEED_NODES="${HARVESTER_NODES:-192.168.20.10 192.168.20.11 192.168.20.12}"
SSH_USER="${HARVESTER_SSH_USER:-rancher}"
HOST_KUBECONFIG="${HARVESTER_KUBECONFIG:-/etc/rancher/rke2/rke2.yaml}"
K3K_NAMESPACE="${HARVESTER_K3K_NAMESPACE:-rancher-k3k}"
K3K_KUBECONFIG_SECRET="${HARVESTER_K3K_KUBECONFIG_SECRET:-k3k-rancher-k3k-cluster-kubeconfig}"
CLUSTER_LABEL="${HARVESTER_RANCHER_CLUSTER_LABEL:-cluster.blueora.ng/name=rancher}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GITREPO_DIR="${SCRIPT_DIR}/../src/rancher-gitrepos"

DRY_RUN=false
ASSUME_YES=false

while [[ $# -gt 0 ]]; do
  case "$1" in
  --dry-run) DRY_RUN=true ;;
  --yes | -y) ASSUME_YES=true ;;
  -h | --help)
    sed -n '2,33p' "${BASH_SOURCE[0]}" | sed -e 's|^# ||' -e 's|^#||'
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
require() { command -v "$1" >/dev/null 2>&1 || die "'$1' is required but not found"; }
require ssh

SSH_OPTS=(-o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10)

log "Looking for a reachable node among: ${SEED_NODES}"
NODE=""
for seed in ${SEED_NODES}; do
  if ssh -n "${SSH_OPTS[@]}" "${SSH_USER}@${seed}" true >/dev/null 2>&1; then
    NODE="${seed}"
    break
  fi
  echo "      ${seed} unreachable"
done
[[ -n "${NODE}" ]] || die "cannot SSH to any node as '${SSH_USER}' (tried: ${SEED_NODES})"
log "Driving the cluster through ${NODE}"

ssh -n "${SSH_OPTS[@]}" "${SSH_USER}@${NODE}" sudo -n true >/dev/null 2>&1 ||
  die "passwordless sudo unavailable for ${SSH_USER} on ${NODE}"

REMOTE_KUBECTL="${HARVESTER_REMOTE_KUBECTL:-}"
if [[ -z "${REMOTE_KUBECTL}" ]]; then
  for cand in /var/lib/rancher/rke2/bin/kubectl /usr/local/bin/kubectl /opt/rke2/bin/kubectl /usr/bin/kubectl; do
    if ssh -n "${SSH_OPTS[@]}" "${SSH_USER}@${NODE}" sudo -n test -x "${cand}" >/dev/null 2>&1; then
      REMOTE_KUBECTL="${cand}"
      break
    fi
  done
fi
[[ -n "${REMOTE_KUBECTL}" ]] || die "no kubectl found on ${NODE} — set HARVESTER_REMOTE_KUBECTL"

# Written once and reused across the few calls below rather than re-extracted per
# call. Root-owned on the node, removed by the trap even if a step fails.
REMOTE_KC="/root/.rancher-bootstrap-kubeconfig.$$"
remote_cleanup() {
  ssh -n "${SSH_OPTS[@]}" "${SSH_USER}@${NODE}" "sudo -n rm -f ${REMOTE_KC}" >/dev/null 2>&1 || true
}
trap remote_cleanup EXIT INT TERM

log "Extracting the ${K3K_NAMESPACE} virtual-cluster kubeconfig on ${NODE}"
# shellcheck disable=SC2029
ssh -n "${SSH_OPTS[@]}" "${SSH_USER}@${NODE}" \
  "sudo -n ${REMOTE_KUBECTL} --kubeconfig ${HOST_KUBECONFIG} -n ${K3K_NAMESPACE} get secret ${K3K_KUBECONFIG_SECRET} -o jsonpath='{.data.kubeconfig\.yaml}' | base64 -d | sudo -n install -m 600 /dev/stdin ${REMOTE_KC}" ||
  die "could not extract ${K3K_NAMESPACE}/${K3K_KUBECONFIG_SECRET}; is the rancher-k3k addon enabled?"

# kubectl inside the virtual cluster. stdin is forwarded so `apply -f -` works.
vkube() {
  # shellcheck disable=SC2029
  ssh "${SSH_OPTS[@]}" "${SSH_USER}@${NODE}" "sudo -n ${REMOTE_KUBECTL} --kubeconfig ${REMOTE_KC} $*"
}

vkube get ns cattle-fleet-system >/dev/null 2>&1 ||
  die "the virtual cluster has no cattle-fleet-system namespace — Rancher is not up yet"

# A glob rather than find|sort: bash globs are already sorted, and this keeps the
# list free of any dependency on find's exit status being masked by a pipe.
GITREPOS=("${GITREPO_DIR}"/gitrepo-*.yaml)
[[ -f "${GITREPOS[0]}" ]] || die "no gitrepo-*.yaml found in ${GITREPO_DIR}"

CURRENT_LABELS="$(vkube -n fleet-local get clusters.fleet.cattle.io local -o jsonpath='{.metadata.labels}' 2>/dev/null || echo '{}')"

GITREPO_NAMES=""
for f in "${GITREPOS[@]}"; do
  GITREPO_NAMES+="$(basename "${f}") "
done

cat <<EOF

This restores GitOps in the Rancher virtual cluster via ${NODE}:

  label        fleet-local/local  +=  ${CLUSTER_LABEL}
  gitrepos     ${GITREPO_NAMES}
  dry run      ${DRY_RUN}

  current labels: ${CURRENT_LABELS}

Once the label is set and Fleet syncs, EVERY bundle this repo targets at Rancher
deploys — including apps/trust/src/cluster and apps/access/src/cluster, the CAPI
definitions for guest clusters whose VMs are running but whose CAPI state was lost.
CAPI may adopt those VMs or provision new machines beside them. Watch it rather
than walking away:

  kubectl -n fleet-local get gitrepo,bundle
  kubectl get clusters.provisioning.cattle.io -A
  kubectl -n fleet-default get machines.cluster.x-k8s.io

EOF

if [[ "${ASSUME_YES}" != "true" && "${DRY_RUN}" != "true" ]]; then
  read -r -p "Type 'bootstrap' to continue: " reply </dev/tty
  [[ "${reply}" == "bootstrap" ]] || die "aborted"
fi

# The label first. Applying the GitRepo before it is set is harmless but pointless:
# Fleet would sync, match nothing, and have to be re-reconciled once the label lands.
log "Labelling fleet-local/local with ${CLUSTER_LABEL}"
if [[ "${DRY_RUN}" == "true" ]]; then
  echo "    [dry-run] kubectl -n fleet-local label clusters.fleet.cattle.io local ${CLUSTER_LABEL} --overwrite"
else
  vkube -n fleet-local label clusters.fleet.cattle.io local "${CLUSTER_LABEL}" --overwrite
fi

for manifest in "${GITREPOS[@]}"; do
  log "Applying $(basename "${manifest}")"
  if [[ "${DRY_RUN}" == "true" ]]; then
    echo "    [dry-run] kubectl apply -f - < ${manifest}"
  else
    vkube apply -f - <"${manifest}"
  fi
done

cat <<EOF

==> Done. Fleet polls every 1m; the first sync clones the repo and can take a few minutes.

Watch, in the virtual cluster:
  kubectl -n fleet-local get gitrepo setup-rancher
  kubectl -n fleet-local get bundles

192.168.20.8 comes back once the hypervisor-rancher-exposure bundle applies its
HelmChartConfig and helm-controller upgrades Rancher. That REMOVES the default
Ingress, so rancher.lan.blueora.ng stops resolving through 192.168.20.9 and .8
becomes the only way in.

setup-harvester stays inert until Harvester is re-imported as a downstream cluster
— it targets clusterName: harvester, which this Rancher does not know yet.
EOF
