#!/usr/bin/env bash
# Restore GitOps in the Rancher virtual cluster after it has been rebuilt: label the
# Fleet local cluster, restore its external exposure, then apply the GitRepos.
#
# DO FIRST-LOGIN IN THE UI BEFORE RUNNING THIS. Log in, set a real admin password,
# and set server-url. The ordering is load-bearing against the ADDON REINSTALL, not
# against this script: a Rancher that comes up with server-url empty deploys a Fleet
# agent with no registration credentials and then considers it deployed, which wedges
# every bundle behind an agent that can never register. Step 4 below repairs that
# after the fact, but not needing the repair is better. Nothing here depends on the
# password; this is about what Rancher had already done before you arrived.
#
# Four steps, none optional:
#
#   1. `cluster.blueora.ng/name=rancher` on fleet-local/local. Every bundle this
#      repo targets at Rancher selects on that label and ends with a terminal
#      doNotDeploy catch-all, so WITHOUT THE LABEL THE GITREPO DEPLOYS NOTHING. It
#      is a hand-applied bootstrap step, not declared in git — a bundle cannot label
#      the cluster it is selected onto. ../src/rancher-config/fleet.yaml documents it.
#   2. The rancher-exposure HelmChartConfig, applied BY HAND even though Fleet owns
#      it, because it is the only way out of a circular dependency. DNS points
#      rancher.lan.blueora.ng at 192.168.20.8; nothing listens there until this
#      config makes helm-controller re-render Rancher with a LoadBalancer Service
#      carrying the kube-vip annotation. Fleet agents must reach Rancher to
#      register, so: agents need .8, .8 needs this bundle, the bundle needs agents.
#      Applying it here breaks the loop, and once Fleet does sync the bundle it
#      matches live exactly and is a no-op rather than a second change.
#   3. The GitRepos themselves, which a rebuilt Rancher has none of.
#   4. A forced Fleet agent redeploy, when the agent has no registration secret.
#      See the block above step 4 in the body; it is the one step that actually
#      unblocks the bundles, and nothing else retriggers it.
#
# Step 2 REMOVES the default Ingress (`networkExposure: none`), so 192.168.20.9
# stops serving the UI and .8 becomes the only way in. That is the declared intent,
# and it matches what DNS already says, but it does move the address mid-run.
#
# It applies into the K3K VIRTUAL CLUSTER, not the host. Its API is a ClusterIP with
# no route from a workstation, so kubectl runs on a node against the kubeconfig k3k
# publishes as a Secret, and the manifests are piped in over stdin.
#
# HARVESTER MUST BE IMPORTED SEPARATELY, and this script does not do it. Importing a
# cluster is a Rancher UI action that issues a registration manifest; there is no
# sensible way to drive it from here. Until it is done, setup-harvester is inert: it
# targets `clusterName: harvester`, which a rebuilt Rancher has never heard of, so
# every harvester bundle reports 0/0 and nothing reaches the hypervisor.
#
# Two things have to be true afterwards, and the second is the same trap as step 1:
#
#   a. a Fleet Cluster exists in fleet-default whose NAME matches the GitRepo's
#      `clusterName` target. Rancher names that object after the provisioning
#      cluster, which for an imported cluster is the generated `c-xxxxx` id rather
#      than the display name — so a cluster shown as "harvester" in the UI can still
#      not match a target spelled `harvester`.
#   b. it carries `cluster.blueora.ng/name=harvester`, because every harvester bundle
#      selects on that label behind a terminal doNotDeploy catch-all.
#
# The step below reports both and applies the label when it can, so re-running this
# script after the import finishes the job rather than needing a different command.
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
#   HARVESTER_FLEET_NAMESPACE   where the downstream Cluster lands (default fleet-default)
#   HARVESTER_DOWNSTREAM_LABEL  label applied to it (default cluster.blueora.ng/name=harvester)

# shellcheck disable=SC2310
set -euo pipefail

SEED_NODES="${HARVESTER_NODES:-192.168.20.10 192.168.20.11 192.168.20.12}"
SSH_USER="${HARVESTER_SSH_USER:-rancher}"
HOST_KUBECONFIG="${HARVESTER_KUBECONFIG:-/etc/rancher/rke2/rke2.yaml}"
K3K_NAMESPACE="${HARVESTER_K3K_NAMESPACE:-rancher-k3k}"
K3K_KUBECONFIG_SECRET="${HARVESTER_K3K_KUBECONFIG_SECRET:-k3k-rancher-k3k-cluster-kubeconfig}"
CLUSTER_LABEL="${HARVESTER_RANCHER_CLUSTER_LABEL:-cluster.blueora.ng/name=rancher}"
# The downstream half. Same label mechanism as the local cluster, different value.
HARVESTER_FLEET_NAMESPACE="${HARVESTER_FLEET_NAMESPACE:-fleet-default}"
HARVESTER_CLUSTER_LABEL="${HARVESTER_DOWNSTREAM_LABEL:-cluster.blueora.ng/name=harvester}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GITREPO_DIR="${SCRIPT_DIR}/../src/rancher-gitrepos"
# The same file Fleet ships as the hypervisor-rancher-exposure bundle, applied from
# the working tree so the two can never describe different things.
EXPOSURE_MANIFEST="${SCRIPT_DIR}/../src/rancher-exposure/helmchartconfig-rancher.yaml"

DRY_RUN=false
ASSUME_YES=false

while [[ $# -gt 0 ]]; do
  case "$1" in
  --dry-run) DRY_RUN=true ;;
  --yes | -y) ASSUME_YES=true ;;
  -h | --help)
    sed -n '2,77p' "${BASH_SOURCE[0]}" | sed -e 's|^# ||' -e 's|^#||'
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
warn() { echo "WARNING: $*" >&2; }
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
[[ -f "${EXPOSURE_MANIFEST}" ]] || die "exposure manifest not found: ${EXPOSURE_MANIFEST}"

CURRENT_LABELS="$(vkube -n fleet-local get clusters.fleet.cattle.io local -o jsonpath='{.metadata.labels}' 2>/dev/null || echo '{}')"

EXPOSURE_NAME="$(basename "${EXPOSURE_MANIFEST}")"
GITREPO_NAMES=""
for f in "${GITREPOS[@]}"; do
  GITREPO_NAMES+="$(basename "${f}") "
done

cat <<EOF

This restores GitOps in the Rancher virtual cluster via ${NODE}:

  label        fleet-local/local  +=  ${CLUSTER_LABEL}
  exposure     ${EXPOSURE_NAME} -> kube-system (restores .8, REMOVES the .9 Ingress)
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

# Before the GitRepos, so Rancher is already reachable at .8 by the time the agents
# start trying to register against it. See the header for the loop this breaks.
log "Applying $(basename "${EXPOSURE_MANIFEST}") (restores 192.168.20.8)"
if [[ "${DRY_RUN}" == "true" ]]; then
  echo "    [dry-run] kubectl -n kube-system apply -f - < ${EXPOSURE_MANIFEST}"
else
  vkube -n kube-system apply -f - <"${EXPOSURE_MANIFEST}"
fi

for manifest in "${GITREPOS[@]}"; do
  log "Applying $(basename "${manifest}")"
  if [[ "${DRY_RUN}" == "true" ]]; then
    echo "    [dry-run] kubectl apply -f - < ${manifest}"
  else
    vkube apply -f - <"${manifest}"
  fi
done

# --------------------------------------------------------------------------
# The Fleet local agent
# --------------------------------------------------------------------------
# A Rancher rebuilt before first-login deploys its local Fleet agent with NO
# registration credentials, because it had no server-url to bake into them. Fleet
# then records the agent as deployed and never revisits it, so setting server-url
# afterwards changes nothing and the agent loops on "Cannot find fleet-agent secret".
# MEASURED 2026-12-09: restarting fleet-controller AND restarting Rancher both did
# nothing, because neither has anything to reconcile — the Deployment already exists.
# Every bundle sits at WaitApplied behind it, including fleet-agent-local, which is
# the bundle that deploys the agent: a loop nothing breaks on its own.
#
# `spec.redeployAgentGeneration` is Fleet's knob for exactly this. Bumping it forces
# the agent to be redeployed with fresh credentials, and it is the single step that
# unblocks everything. Guarded on the agent secret being absent so a re-run on a
# healthy cluster is a no-op rather than a pointless agent restart.

log "Checking the Fleet local agent"
AGENT_NS="$(vkube -n fleet-local get clusters.fleet.cattle.io local -o jsonpath='{.spec.agentNamespace}' 2>/dev/null || true)"
AGENT_NS="${AGENT_NS:-cattle-fleet-local-system}"
AGENT_SECRET="$(vkube -n "${AGENT_NS}" get secret fleet-agent --ignore-not-found -o name 2>/dev/null || true)"

if [[ -n "${AGENT_SECRET// /}" ]]; then
  log "Agent is registered (${AGENT_NS}/fleet-agent exists)"
elif [[ "${DRY_RUN}" == "true" ]]; then
  echo "    [dry-run] would bump spec.redeployAgentGeneration on fleet-local/local"
else
  CUR_GEN="$(vkube -n fleet-local get clusters.fleet.cattle.io local -o jsonpath='{.spec.redeployAgentGeneration}' 2>/dev/null || true)"
  NEXT_GEN=$(((${CUR_GEN:-0}) + 1))
  log "No ${AGENT_NS}/fleet-agent secret — forcing agent redeploy (redeployAgentGeneration=${NEXT_GEN})"
  vkube -n fleet-local patch clusters.fleet.cattle.io local --type merge \
    -p "{\"spec\":{\"redeployAgentGeneration\":${NEXT_GEN}}}"
  log "Agent redeploy requested; the secret and the first bundles appear within ~1m"
fi

# --------------------------------------------------------------------------
# The Harvester downstream cluster
# --------------------------------------------------------------------------
# Reported rather than assumed, and the label applied when there is something to
# apply it to, so re-running after the import completes the job. See the header.

log "Checking the Harvester downstream cluster in ${HARVESTER_FLEET_NAMESPACE}"
# Parsed from the manifest, not restated, so the two cannot disagree about which
# cluster name the GitRepo actually targets.
HARV_TARGET="$(sed -n 's/^[[:space:]]*-[[:space:]]*clusterName:[[:space:]]*//p' \
  "${GITREPO_DIR}/gitrepo-setup-harvester.yaml" | head -1)"
# `-o name` rather than a jsonpath range: vkube expands its arguments into a string
# the remote shell re-parses, so a jsonpath containing spaces and quotes — such as
# {range}{" "}{end} — arrives mangled and silently returns nothing. That made this
# check report "not imported" for a cluster that was plainly there.
HARV_FOUND="$(vkube -n "${HARVESTER_FLEET_NAMESPACE}" get clusters.fleet.cattle.io \
  -o name 2>/dev/null | sed 's|^.*/||' | tr '\n' ' ' || true)"

if [[ -z "${HARV_FOUND// /}" ]]; then
  cat >&2 <<EOF
WARNING: no Fleet cluster in ${HARVESTER_FLEET_NAMESPACE} — Harvester is not imported yet.

  setup-harvester targets clusterName '${HARV_TARGET}' and will stay 0/0 until a
  cluster appears here. Import Harvester from the Rancher UI (Cluster Management ->
  Import Existing), then RE-RUN this script to apply the downstream label.

  Note the object can take a few minutes to appear after the import: Rancher creates
  it only once the cluster agent connects back.
EOF
else
  log "Fleet cluster(s) present: ${HARV_FOUND}"
  for c in ${HARV_FOUND}; do
    log "Labelling ${HARVESTER_FLEET_NAMESPACE}/${c} with ${HARVESTER_CLUSTER_LABEL}"
    if [[ "${DRY_RUN}" == "true" ]]; then
      echo "    [dry-run] kubectl -n ${HARVESTER_FLEET_NAMESPACE} label clusters.fleet.cattle.io ${c} ${HARVESTER_CLUSTER_LABEL} --overwrite"
    else
      vkube -n "${HARVESTER_FLEET_NAMESPACE}" label clusters.fleet.cattle.io "${c}" "${HARVESTER_CLUSTER_LABEL}" --overwrite
    fi
    # The name trap. A cluster displayed as "harvester" in the UI is named after the
    # provisioning cluster, which for an import is a generated c-xxxxx id, and a
    # GitRepo target spelled otherwise then matches nothing however correct the
    # label is. Say so with both names rather than leaving it to a 0/0 later.
    if [[ "${c}" != "${HARV_TARGET}" ]]; then
      warn "cluster is named '${c}' but setup-harvester targets clusterName '${HARV_TARGET}'.
The label above is necessary but NOT sufficient — that target cannot match. Either
rename the cluster to '${HARV_TARGET}' in Rancher, or change the target in
${GITREPO_DIR}/gitrepo-setup-harvester.yaml to a clusterSelector on
${HARVESTER_CLUSTER_LABEL} and let the label do the matching."
    fi
  done
fi

# Read from the live Addon rather than hardcoded here, so this can never print a
# password that no longer applies. It is not a disclosure: the value is committed in
# ../src/harvester-addons/addon-rancher-k3k.yaml in a public repository, which is
# exactly why it has to be changed rather than kept.
#
# `first-login` is the tell for whether it still works. Empty means Rancher has
# never been through first-time setup and the literal IS the live credential; false
# means an administrator password has been set and the bootstrap value is inert.
# shellcheck disable=SC2029
BOOTSTRAP_PASSWORD="$(ssh -n "${SSH_OPTS[@]}" "${SSH_USER}@${NODE}" \
  "sudo -n ${REMOTE_KUBECTL} --kubeconfig ${HOST_KUBECONFIG} -n ${K3K_NAMESPACE} get addons.harvesterhci.io rancher-k3k -o jsonpath='{.spec.valuesContent}'" 2>/dev/null |
  sed -n 's/^[[:space:]]*bootstrapPassword:[[:space:]]*//p' | head -1 || true)"
FIRST_LOGIN="$(vkube get settings.management.cattle.io first-login -o jsonpath='{.value}' 2>/dev/null || true)"

if [[ -z "${FIRST_LOGIN}" ]]; then
  LOGIN_STATE="first-login is UNSET, so this password is LIVE — change it now"
else
  LOGIN_STATE="first-login=${FIRST_LOGIN}, so this bootstrap value is inert"
fi

cat <<EOF

==> Done. Fleet polls every 1m; the first sync clones the repo and can take a few minutes.

First login:
  user      admin
  password  ${BOOTSTRAP_PASSWORD:-<could not read it; see ../src/harvester-addons/addon-rancher-k3k.yaml>}
  state     ${LOGIN_STATE}

  Committed in a public repository, and on a rebuilt Rancher it is a real
  credential rather than a placeholder. CHANGE IT AS THE FIRST THING YOU DO.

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
