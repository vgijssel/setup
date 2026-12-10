#!/usr/bin/env bash
# Graceful bring-up of the 3-node Harvester cluster (illusion, the-dome,
# the-toy-factory) after ./shutdown.sh. It is the mirror image of that script and
# automates the "Restart" section of apps/network/harvester.md.
#
# STARTS WHERE THE PHYSICAL WORK ENDS. It cannot power a node on — this cluster has
# no IPMI path wired up (harvester-seeder is disabled), so pressing the buttons is
# yours, and the ORDER of that is the part no script can recover from:
#
#   a. network first — Omada switch and gateway up, LACP converged on all three
#      LAGs, DHCP and DNS serving, BEFORE any node boots. A half-converged
#      management LAG at boot means nodes that cannot form etcd quorum.
#   b. the etcd leader alone, ~3 minutes. shutdown.sh printed which node that was
#      in its closing report; etcd connection errors while it is the only member
#      up are expected.
#   c. the other two nodes.
#
# Run this once all three answer SSH. Everything below is then automated.
#
# Needs no local kubeconfig or kube context, for the same reason shutdown.sh does
# not: every kubectl call runs *on* a node over SSH, as root via sudo, against
# that node's own /etc/rancher/rke2/rke2.yaml.
#
# Order matters here too, and it is the reverse of the shutdown:
#   0. pre-flight: reach a node, confirm it is Harvester, every node Ready
#   1. verify the control plane and the VIP
#   2. verify the Mellanox storage fabric came back
#   3. re-enable the addons shutdown.sh turned off
#   4. restore the Fleet agent — AFTER step 3, never before
#   5. check the k3k virtual cluster's DNS, a known post-restart failure
#   6. start every stopped guest, in batches
#
# WHY STEP 3 BEFORE STEP 4, and why a human has to run step 3 at all. Fleet owns
# the `enabled` flag of every addon this repo declares, and rancher-k3k's
# `spec.enabled: true` IS declared, under a GitRepo with correctDrift enabled. So
# it looks self-healing and is not: the agent reads its BundleDeployments from the
# k3k Rancher's API, and that API only exists while the addon is enabled. The agent
# needs Rancher; Rancher needs the addon. Nothing but a human breaks that loop, and
# no amount of waiting fixes it. Running step 4 early is harmless — the agent just
# logs an unreachable upstream until Rancher answers — but it is useless.
#
# Step 2 is not ceremony. Each node pair is its own direct cable, so a single dead
# mesh link stays invisible until those two specific nodes must talk, and the
# symptom then surfaces as a failed volume attach or live migration much later.
# Checking before any guest starts is the whole point of doing it here.
#
# STARTS EVERY STOPPED GUEST, in batches. A resume is not finished while the
# workloads are still down, so this is the default rather than an opt-in. The
# batching is what keeps it safe: starting them all at once storms Longhorn with
# simultaneous attach and rebuild work. Use --no-start-vms to bring the control
# plane back without the guests.
#
# It does NOT distinguish a guest stopped by the shutdown from one that was already
# off on purpose, because nothing records that. On this cluster every VM was
# already Halted before the last shutdown, so a resume starts all of them. If a
# particular guest should stay down, stop it again afterwards or use
# --no-start-vms and start the ones you want by hand.
#
# Usage:
#   moon run hypervisor:resume                     # verify, restore, start guests
#   moon run hypervisor:resume -- --dry-run        # print the plan, change nothing
#   moon run hypervisor:resume -- --no-start-vms   # leave the guests stopped
#   moon run hypervisor:resume -- --yes            # unattended
#
# Environment:
#   HARVESTER_NODES        seed node addresses to find a live one through
#   HARVESTER_SSH_USER     SSH user on the nodes (default: rancher)
#   HARVESTER_KUBECONFIG   kubeconfig path ON THE NODE (default the rke2 one)
#   HARVESTER_REMOTE_KUBECTL  kubectl path ON THE NODE, if auto-detection fails
#   HARVESTER_VIP          the management VIP to expect (default 192.168.20.9)
#   HARVESTER_RESUME_ADDONS   space-separated addons to re-enable
#   HARVESTER_SKIP_FABRIC  1 to skip the storage-fabric verification in step 2
#   HARVESTER_VM_BATCH     guests to start per batch (default 2)

# SC2310: kube() and the readiness helpers are deliberately called in `||` and
# `while` conditions — reading cluster state is something we test rather than
# assert. Each is a thin wrapper whose only meaningful command is the trailing ssh,
# so set -e being suspended inside them cannot hide a failure.
# shellcheck disable=SC2310
set -euo pipefail

# Seeds only, exactly as in shutdown.sh: enough to reach one live node, after which
# the authoritative node list comes from the cluster. Never the VIP — the VIP moves,
# and in step 1 it is a thing being verified rather than a way in.
SEED_NODES="${HARVESTER_NODES:-192.168.20.10 192.168.20.11 192.168.20.12}"
SSH_USER="${HARVESTER_SSH_USER:-rancher}"
REMOTE_KUBECONFIG="${HARVESTER_KUBECONFIG:-/etc/rancher/rke2/rke2.yaml}"
VIP="${HARVESTER_VIP:-192.168.20.9}"
NODE_READY_TIMEOUT="${HARVESTER_NODE_READY_TIMEOUT:-900}"
ADDON_TIMEOUT="${HARVESTER_ADDON_TIMEOUT:-600}"
AGENT_TIMEOUT="${HARVESTER_AGENT_TIMEOUT:-300}"
VM_TIMEOUT="${HARVESTER_VM_TIMEOUT:-600}"
VM_BATCH="${HARVESTER_VM_BATCH:-2}"
SKIP_FABRIC="${HARVESTER_SKIP_FABRIC:-0}"

# The addons to turn back on. NOT the same list shutdown.sh turns off, and the
# difference is deliberate:
#
#   rancher-k3k         declared `enabled: true` in git, so Fleet wants it on and
#                       cannot say so until it is on. This is the deadlock above
#                       and the whole reason this step exists.
#   rancher-monitoring  ABSENT. It is not declared in git, and on this cluster it
#                       was already disabled before the shutdown — which is why
#                       shutdown.sh logged "already disabled" and changed nothing.
#                       Turning it on here would be this script inventing a policy
#                       decision the operator already made the other way.
#
# Step 3 prints every addon it finds disabled and is not touching, so an addon that
# starts being load-bearing shows up as a line to read rather than as silence. That
# report is the guard against this list going stale the way shutdown.sh's
# `rancher-vcluster` entry did.
RESUME_ADDONS="${HARVESTER_RESUME_ADDONS:-rancher-k3k}"

# The Fleet agent, scaled to 0 by shutdown.sh so a declared addon's enabled=false
# was not corrected straight back.
FLEET_AGENT_NAMESPACE="${HARVESTER_FLEET_AGENT_NAMESPACE:-cattle-fleet-system}"
FLEET_AGENT_DEPLOYMENT="${HARVESTER_FLEET_AGENT_DEPLOYMENT:-fleet-agent}"
FLEET_AGENT_REPLICAS="${HARVESTER_FLEET_AGENT_REPLICAS:-1}"

# The one mirror Service in the k3k namespace that selects on k3k.io/clusterName,
# which is what makes it the single victim of the label-loss bug in step 5.
K3K_NAMESPACE="${HARVESTER_K3K_NAMESPACE:-rancher-k3k}"
K3K_DNS_SERVICE="${HARVESTER_K3K_DNS_SERVICE:-k3k-rancher-k3k-cluster-kube-dns}"
# Mirroring CoreDNS trails the addon reporting DeploySuccessful by ~90s, so step 5
# has to outwait that before an empty EndpointSlice means anything.
K3K_DNS_TIMEOUT="${HARVESTER_K3K_DNS_TIMEOUT:-300}"

DRY_RUN=false
ASSUME_YES=false
# On by default: a resume that leaves the workloads down is not a finished resume.
START_VMS=true

while [[ $# -gt 0 ]]; do
  case "$1" in
  --dry-run) DRY_RUN=true ;;
  --yes | -y) ASSUME_YES=true ;;
  --no-start-vms) START_VMS=false ;;
  # Accepted so the old spelling keeps working; starting guests is now the default.
  --start-vms) START_VMS=true ;;
  -h | --help)
    # Two expressions, not one `# \?`: BSD sed's BRE has no optional operator, so
    # `\?` would be matched literally and nothing would be stripped.
    sed -n '2,73p' "${BASH_SOURCE[0]}" | sed -e 's|^# ||' -e 's|^#||'
    exit 0
    ;;
  *)
    echo "ERROR: unknown argument '$1' (try --help)" >&2
    exit 2
    ;;
  esac
  shift
done

require() { command -v "$1" >/dev/null 2>&1 || {
  echo "ERROR: '$1' is required but not found" >&2
  exit 1
}; }
# No local kubectl — it runs on the node. jq parses the JSON locally so that no jq
# program has to survive a round trip through a remote shell.
require jq
require ssh

log() { echo "==> $*"; }
warn() { echo "WARNING: $*" >&2; }
die() {
  echo "ERROR: $*" >&2
  exit 1
}

# Every mutating call goes through run(), so --dry-run is honoured in one place.
run() {
  if [[ "${DRY_RUN}" == "true" ]]; then
    echo "    [dry-run] $*"
  else
    "$@"
  fi
}

# No ping anywhere, unlike shutdown.sh. That script needed ICMP to observe a node
# reaching full power-off, which nothing else can see. Coming back up is observed
# through the API instead — Ready conditions and pod phases — so a node that answers
# ICMP but has not joined is never mistaken for a node that is back.
SSH_OPTS=(-n -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10)

# ---------------------------------------------------------------------------
# 0. Pre-flight
# ---------------------------------------------------------------------------

log "Pre-flight: looking for a reachable node among: ${SEED_NODES}"
CONTROL_NODE=""
for seed in ${SEED_NODES}; do
  if ssh "${SSH_OPTS[@]}" "${SSH_USER}@${seed}" true >/dev/null 2>&1; then
    CONTROL_NODE="${seed}"
    break
  fi
  echo "      ${seed} unreachable"
done
[[ -n "${CONTROL_NODE}" ]] ||
  die "cannot SSH to any node as '${SSH_USER}' (tried: ${SEED_NODES}).
Power the nodes on first — the etcd leader alone for ~3 minutes, then the other
two. See the top of this script and apps/network/harvester.md 'Restart'."
log "Driving the cluster through ${CONTROL_NODE}"

ssh "${SSH_OPTS[@]}" "${SSH_USER}@${CONTROL_NODE}" sudo -n true >/dev/null 2>&1 ||
  die "passwordless sudo unavailable for ${SSH_USER} on ${CONTROL_NODE}; it is needed to read ${REMOTE_KUBECONFIG}"

# RKE2 ships kubectl outside the default PATH and the directory is root-only, so
# probe the known locations as root rather than assuming one.
REMOTE_KUBECTL="${HARVESTER_REMOTE_KUBECTL:-}"
if [[ -z "${REMOTE_KUBECTL}" ]]; then
  for cand in /var/lib/rancher/rke2/bin/kubectl /usr/local/bin/kubectl /opt/rke2/bin/kubectl /usr/bin/kubectl; do
    if ssh "${SSH_OPTS[@]}" "${SSH_USER}@${CONTROL_NODE}" sudo -n test -x "${cand}" >/dev/null 2>&1; then
      REMOTE_KUBECTL="${cand}"
      break
    fi
  done
fi
[[ -n "${REMOTE_KUBECTL}" ]] ||
  die "no kubectl found on ${CONTROL_NODE} — set HARVESTER_REMOTE_KUBECTL to its path"
log "Using ${REMOTE_KUBECTL} --kubeconfig ${REMOTE_KUBECONFIG} (as root, on the node)"

# printf '%q' re-quotes every argument so it survives the remote shell's second
# parse intact; without it a JSON patch body loses its quotes and is mangled.
kube() {
  local remote_cmd
  remote_cmd="$(printf '%q ' sudo -n "${REMOTE_KUBECTL}" --kubeconfig "${REMOTE_KUBECONFIG}" "$@")"
  # SC2029: expanding client-side is the whole point — remote_cmd is the
  # already-%q-quoted command line we want the remote shell to receive verbatim.
  # shellcheck disable=SC2029
  ssh "${SSH_OPTS[@]}" "${SSH_USER}@${CONTROL_NODE}" "${remote_cmd}"
}

kube version --request-timeout=15s >/dev/null 2>&1 ||
  die "kubectl on ${CONTROL_NODE} cannot reach the Kubernetes API.
On a cold boot the API can take a few minutes to answer; if it never does, check
etcd on the node that was powered on first."

kube get crd settings.harvesterhci.io >/dev/null 2>&1 ||
  die "${CONTROL_NODE} serves a Kubernetes API with no harvesterhci.io CRDs — this is not the Harvester cluster"

# ---------------------------------------------------------------------------
# 1. Control plane
# ---------------------------------------------------------------------------

log "Step 1/6: waiting for every node to report Ready (up to ${NODE_READY_TIMEOUT}s)"
deadline=$((SECONDS + NODE_READY_TIMEOUT))
while :; do
  NODES_JSON="$(kube get nodes -o json 2>/dev/null || echo '{"items":[]}')"
  NOT_READY="$(jq -r '.items[]
    | select(([.status.conditions[] | select(.type=="Ready" and .status=="True")] | length) == 0)
    | .metadata.name' <<<"${NODES_JSON}" | tr '\n' ' ')"
  NODE_COUNT="$(jq '.items | length' <<<"${NODES_JSON}")"
  if [[ -z "${NOT_READY// /}" && "${NODE_COUNT}" -gt 0 ]]; then
    break
  fi
  if ((SECONDS >= deadline)); then
    die "node(s) still not Ready after ${NODE_READY_TIMEOUT}s: ${NOT_READY:-none reported}.
Do not continue with a node missing: Longhorn would rebuild replicas onto the
survivors and a later guest start would run degraded."
  fi
  echo "      waiting on: ${NOT_READY:-API not answering yet}"
  sleep 15
done

mapfile -t NODE_LINES < <(
  jq -r '.items[]
         | "\(.metadata.name) \(.status.addresses[] | select(.type=="InternalIP") | .address)"' \
    <<<"${NODES_JSON}" || true
)
log "All ${#NODE_LINES[@]} node(s) Ready:"
for line in "${NODE_LINES[@]}"; do
  echo "      ${line}"
done
[[ ${#NODE_LINES[@]} -eq 3 ]] ||
  warn "expected 3 nodes per apps/network/harvester.md; found ${#NODE_LINES[@]}"

# The VIP is served by kube-vip through whichever LoadBalancer Service claims it.
# Found BY ADDRESS rather than by name: apps/network/harvester.md still names
# `ingress-expose`, which does not exist on this release — it is `rke2-traefik`
# here — and a check keyed on the name reported a missing VIP on a cluster whose
# VIP was fine. The address is the thing being verified, so match on that.
VIP_HOLDER="$(kube get services -A -o json 2>/dev/null | jq -r --arg vip "${VIP}" '
  .items[]
  | select(.spec.type == "LoadBalancer")
  | select([.status.loadBalancer.ingress[]?.ip] | index($vip))
  | "\(.metadata.namespace)/\(.metadata.name)"' || true)"
if [[ -n "${VIP_HOLDER// /}" ]]; then
  log "Management VIP ${VIP} is served by ${VIP_HOLDER//$'\n'/, }"
else
  warn "no LoadBalancer Service holds ${VIP}.
A node that booted before the gateway was serving DHCP comes back on the wrong
address. Fix the address before trusting anything that dials the VIP."
fi

# Longhorn gates everything below it: every addon in step 3 and every guest in
# step 6 wants a volume. A failing longhorn-system pod here is a stop, not a note.
log "Step 1/6: checking Longhorn"
LH_BAD_PODS="$(kube -n longhorn-system get pods -o json 2>/dev/null |
  jq -r '.items[]
    | select((.status.phase // "") != "Running" and (.status.phase // "") != "Succeeded")
    | "  \(.metadata.name) phase=\(.status.phase // "?")"' || true)"
if [[ -n "${LH_BAD_PODS}" ]]; then
  echo "${LH_BAD_PODS}" >&2
  die "longhorn-system pod(s) are not Running. Every step below depends on
Longhorn for persistent volumes — fix these before continuing."
fi

# Ready AND Schedulable, separately. A disk whose recorded diskUUID no longer
# matches longhorn-disk.cfg on the mounted disk reports Ready=False with
# DiskFilesystemChanged and goes unschedulable, which makes every volume degraded.
# On illusion that is a live hazard rather than a hypothetical: its two NVMe drives
# enumerate nondeterministically, so a cold boot can mount the other disk by label.
LH_NODES_JSON="$(kube get nodes.longhorn.io -A -o json 2>/dev/null || echo '{"items":[]}')"
LH_NODES_BAD="$(jq -r '.items[]
  | select(([.status.conditions[]? | select(.type=="Ready" and .status=="True")] | length) == 0)
  | .metadata.name' <<<"${LH_NODES_JSON}" | tr '\n' ' ')"
[[ -z "${LH_NODES_BAD// /}" ]] ||
  die "longhorn node(s) not Ready: ${LH_NODES_BAD}
If this is illusion after a cold boot, suspect the NVMe enumeration flip: the two
drives swap kernel names between boots, so the by-label mount can land on the
other disk and the recorded diskUUID then no longer matches longhorn-disk.cfg.
Compare the record against the mounted disk before doing anything else."

LH_DISKS_BAD="$(jq -r '.items[]
  | .metadata.name as $n
  | .status.diskStatus // {} | to_entries[]
  | select(([.value.conditions[]? | select(.type=="Schedulable" and .status=="True")] | length) == 0)
  | "  \($n)/\(.key)"' <<<"${LH_NODES_JSON}" || true)"
if [[ -n "${LH_DISKS_BAD}" ]]; then
  echo "${LH_DISKS_BAD}" >&2
  warn "longhorn disk(s) are not Schedulable. Volumes will stay degraded until this clears."
fi

DEGRADED="$(kube get volumes.longhorn.io -A -o json 2>/dev/null | jq -r '.items[]
  | select(.status.state == "attached")
  | select((.status.robustness // "unknown") != "healthy")
  | "  \(.metadata.name) robustness=\(.status.robustness // "unknown")"' || true)"
if [[ -n "${DEGRADED}" ]]; then
  echo "${DEGRADED}" >&2
  warn "attached volume(s) are rebuilding. Let them finish before starting guests."
else
  log "Longhorn is healthy"
fi

# ---------------------------------------------------------------------------
# 2. Storage fabric
# ---------------------------------------------------------------------------
# The checks mirror apps/network/harvester.md "Verification". They prove the mesh
# is configured and carrying addresses, which is what a reboot can silently undo.
# They do NOT prove every cable: each node pair is its own direct link, and only an
# iperf3 sweep across all three pairs covers that. Named so, rather than implied.

if [[ "${SKIP_FABRIC}" == "1" ]]; then
  warn "skipping the storage-fabric verification (HARVESTER_SKIP_FABRIC=1)"
else
  log "Step 2/6: verifying the Mellanox storage fabric"

  for setting in storage-network vm-migration-network rwx-network; do
    state="$(kube get settings.harvesterhci.io "${setting}" -o json 2>/dev/null |
      jq -r '[.status.conditions[]? | select(.type=="configured") | .status] | join(",")' || true)"
    if [[ "${state}" == "True" ]]; then
      echo "      ${setting} configured=True"
    else
      warn "setting ${setting} reports configured='${state:-unknown}' — the fabric is not fully back"
    fi
  done

  # The condition type here is lowercase `ready`, unlike the `Ready` on core
  # objects. Matching it case-sensitively reported all three nodes as not Ready on
  # a healthy fabric, so compare case-insensitively rather than trusting either
  # spelling.
  VLAN_BAD="$(kube get vlanstatus -o json 2>/dev/null | jq -r '.items[]
    | select(([.status.conditions[]? | select((.type | ascii_downcase) == "ready" and .status == "True")] | length) == 0)
    | "  \(.metadata.name)"' || true)"
  if [[ -n "${VLAN_BAD}" ]]; then
    echo "${VLAN_BAD}" >&2
    warn "vlanstatus not Ready on the above — check the uplink bond before starting guests"
  else
    echo "      every vlanstatus Ready"
  fi

  # The CSI plugin pods are the clearest single probe that RWX share mode really
  # took effect: each must hold an lhnet2 address on the storage subnet.
  CSI_NO_IP="$(kube -n longhorn-system get pods -l app=longhorn-csi-plugin -o json 2>/dev/null |
    jq -r '.items[]
      | "\(.spec.nodeName) \((.metadata.annotations["k8s.v1.cni.cncf.io/network-status"] // "[]")
          | fromjson | map(select(.interface=="lhnet2")) | .[0].ips[0] // "NO-IP")"
      | select(endswith("NO-IP"))' || true)"
  if [[ -n "${CSI_NO_IP}" ]]; then
    echo "${CSI_NO_IP}" >&2
    warn "longhorn-csi-plugin pod(s) have no lhnet2 address — RWX volumes will fail to attach"
  else
    echo "      every longhorn-csi-plugin pod holds an lhnet2 address"
  fi

  # virt-handler carries migration0 on the migration subnet. Only live migration
  # needs it, so this is a warning: it must not block bringing the cluster back.
  VH_NO_IP="$(kube -n harvester-system get pods -l kubevirt.io=virt-handler -o json 2>/dev/null |
    jq -r '.items[]
      | "\(.spec.nodeName) \((.metadata.annotations["k8s.v1.cni.cncf.io/network-status"] // "[]")
          | fromjson | map(select(.interface=="migration0")) | .[0].ips[0] // "NO-IP")"
      | select(endswith("NO-IP"))' || true)"
  if [[ -n "${VH_NO_IP}" ]]; then
    echo "${VH_NO_IP}" >&2
    warn "virt-handler pod(s) have no migration0 address — live migration will fail"
  else
    echo "      every virt-handler pod holds a migration0 address"
  fi

  log "Fabric configured and addressed. This does NOT prove all three cables —
      run the iperf3 sweep from apps/network/harvester.md if any were disturbed."
fi

cat <<EOF

This will bring the Harvester cluster back up:
  driven through ${CONTROL_NODE} (root kubectl over SSH)
  addons on      ${RESUME_ADDONS}
  fleet agent    scaled to ${FLEET_AGENT_REPLICAS} after the addons report Enabled
  start guests   ${START_VMS}
  dry run        ${DRY_RUN}

EOF

if [[ "${ASSUME_YES}" != "true" && "${DRY_RUN}" != "true" ]]; then
  read -r -p "Type 'resume' to continue: " reply </dev/tty
  [[ "${reply}" == "resume" ]] || die "aborted"
fi

# ---------------------------------------------------------------------------
# 3. Re-enable the addons
# ---------------------------------------------------------------------------

log "Step 3/6: re-enabling addons"
ADDONS_JSON="$(kube get addons.harvesterhci.io -A -o json 2>/dev/null || echo '{"items":[]}')"
ENABLED_ANY=false

for addon in ${RESUME_ADDONS}; do
  entry="$(jq -r --arg n "${addon}" '.items[]
    | select(.metadata.name == $n)
    | "\(.metadata.namespace) \(.spec.enabled)"' <<<"${ADDONS_JSON}")"
  if [[ -z "${entry}" ]]; then
    warn "addon ${addon} not present; skipping. If it should exist, this list is stale."
    continue
  fi
  read -r ns enabled <<<"${entry}"
  if [[ "${enabled}" == "true" ]]; then
    log "Addon ${ns}/${addon} already enabled"
    continue
  fi
  log "Enabling addon ${ns}/${addon}"
  run kube -n "${ns}" patch addons.harvesterhci.io "${addon}" --type merge \
    -p '{"spec":{"enabled":true}}'
  ENABLED_ANY=true
done

# Everything still disabled that this script did not touch. Printed on every run:
# an addon quietly becoming load-bearing should read as a line here, not as silence.
# This is the guard against RESUME_ADDONS going stale.
OTHER_DISABLED="$(jq -r --arg list "${RESUME_ADDONS}" '
  ($list | split(" ")) as $mine
  | .items[]
  | select(.spec.enabled != true)
  | select(.metadata.name as $n | $mine | index($n) | not)
  | "  \(.metadata.namespace)/\(.metadata.name)"' <<<"${ADDONS_JSON}" || true)"
if [[ -n "${OTHER_DISABLED}" ]]; then
  log "Still disabled, deliberately untouched by this script:"
  echo "${OTHER_DISABLED}"
  echo "      Re-enable by hand only if you know it should be on. rancher-monitoring"
  echo "      in particular was already off before the shutdown."
fi

if [[ "${ENABLED_ANY}" == "true" && "${DRY_RUN}" != "true" ]]; then
  log "Waiting up to ${ADDON_TIMEOUT}s for the addons to deploy"
  deadline=$((SECONDS + ADDON_TIMEOUT))
  while :; do
    pending="$(kube get addons.harvesterhci.io -A -o json | jq -r --arg list "${RESUME_ADDONS}" '
      ($list | split(" ")) as $want
      | .items[]
      | select(.metadata.name as $n | $want | index($n))
      | select(.spec.enabled == true)
      | select((.status.status // "") | test("DeploySuccessful") | not)
      | "\(.metadata.namespace)/\(.metadata.name)=\(.status.status // "?")"' | tr '\n' ' ')"
    [[ -z "${pending// /}" ]] && break
    if ((SECONDS >= deadline)); then
      # Soft timeout on purpose: the status strings have changed names across
      # Harvester releases, and a Rancher that is merely slow to come up must not
      # fail the whole resume. Step 4 reports the real consequence.
      warn "addons not DeploySuccessful after ${ADDON_TIMEOUT}s: ${pending}"
      break
    fi
    echo "      waiting on: ${pending}"
    sleep 15
  done
  log "Addons deployed"
fi

# ---------------------------------------------------------------------------
# 4. Restore the Fleet agent
# ---------------------------------------------------------------------------
# Only now, and the ordering is the point. See the header.

log "Step 4/6: restoring ${FLEET_AGENT_NAMESPACE}/${FLEET_AGENT_DEPLOYMENT}"
if ! kube -n "${FLEET_AGENT_NAMESPACE}" get deployment "${FLEET_AGENT_DEPLOYMENT}" >/dev/null 2>&1; then
  warn "no ${FLEET_AGENT_NAMESPACE}/${FLEET_AGENT_DEPLOYMENT} deployment found; nothing to restore"
else
  CURRENT_REPLICAS="$(kube -n "${FLEET_AGENT_NAMESPACE}" get deployment "${FLEET_AGENT_DEPLOYMENT}" -o json 2>/dev/null |
    jq -r '.spec.replicas // 0' || echo 0)"
  if [[ "${CURRENT_REPLICAS}" -ge "${FLEET_AGENT_REPLICAS}" ]]; then
    # Fleet reinstalls its own agent once Rancher answers, so finding it already
    # back is the good case rather than a surprise.
    log "Already at ${CURRENT_REPLICAS} replica(s) — Fleet restored it once Rancher answered"
  else
    run kube -n "${FLEET_AGENT_NAMESPACE}" scale deployment "${FLEET_AGENT_DEPLOYMENT}" \
      --replicas="${FLEET_AGENT_REPLICAS}"
    if [[ "${DRY_RUN}" != "true" ]]; then
      log "Waiting up to ${AGENT_TIMEOUT}s for the agent to become Available"
      deadline=$((SECONDS + AGENT_TIMEOUT))
      while :; do
        ready="$(kube -n "${FLEET_AGENT_NAMESPACE}" get deployment "${FLEET_AGENT_DEPLOYMENT}" -o json 2>/dev/null |
          jq -r '.status.readyReplicas // 0' || echo 0)"
        [[ "${ready}" -ge "${FLEET_AGENT_REPLICAS}" ]] && break
        if ((SECONDS >= deadline)); then
          warn "agent still has ${ready}/${FLEET_AGENT_REPLICAS} ready replica(s) after ${AGENT_TIMEOUT}s.
If its logs show an unreachable upstream, Rancher is not answering yet — that is
step 3 not finished, not this step failing."
          break
        fi
        sleep 10
      done
    fi
  fi
fi

# ---------------------------------------------------------------------------
# 5. k3k virtual-cluster DNS
# ---------------------------------------------------------------------------
# A known post-restart failure, measured on this cluster rather than theorised. The
# k3k kubelet injects k3k.io/clusterName when it CREATES a host pod, but its update
# path copies the virtual pod's label map over verbatim and the label exists only
# host-side. Of the mirror Services in this namespace exactly one selects on that
# label — kube-dns — so when a kubelet re-sync takes the update path for CoreDNS,
# kube-controller-manager empties the EndpointSlice and kube-proxy installs a
# REJECT for port 53. Every virtual pod gets dnsPolicy: None pointing at that
# ClusterIP, so Rancher and Fleet lose all DNS together.
#
# A cold boot usually takes the CREATE path and is therefore fine, which is exactly
# why this is a check and not a fix: predicting it wrong in either direction costs
# an hour of looking in the wrong place. MEASURED on the 2026-12-08 resume — the
# host pod kept its label and DNS was healthy.
#
# IT MUST WAIT, and that is not a nicety. Step 3 returns the moment the addon reads
# DeploySuccessful, which is ~90s before the k3k kubelet has mirrored CoreDNS at
# all. Checked immediately, the EndpointSlice is legitimately empty because the
# host pod does not exist yet, and the first run of this script duly cried wolf
# about a cluster whose DNS was fine. So the two states are now distinguished: no
# host CoreDNS pod means keep waiting, a host pod with an empty slice is the bug.

log "Step 5/6: checking k3k virtual-cluster DNS"
if ! kube -n "${K3K_NAMESPACE}" get service "${K3K_DNS_SERVICE}" >/dev/null 2>&1; then
  log "No ${K3K_NAMESPACE}/${K3K_DNS_SERVICE} service (yet); skipping"
elif [[ "${DRY_RUN}" == "true" ]]; then
  echo "    [dry-run] would wait up to ${K3K_DNS_TIMEOUT}s for the kube-dns EndpointSlice to populate"
else
  log "Waiting up to ${K3K_DNS_TIMEOUT}s for CoreDNS to be mirrored and its EndpointSlice to populate"
  deadline=$((SECONDS + K3K_DNS_TIMEOUT))
  DNS_ENDPOINTS=0
  DNS_HOST_PODS=0
  while :; do
    DNS_ENDPOINTS="$(kube -n "${K3K_NAMESPACE}" get endpointslice \
      -l "kubernetes.io/service-name=${K3K_DNS_SERVICE}" -o json 2>/dev/null |
      jq -r '[.items[].endpoints // [] | length] | add // 0' || echo 0)"
    [[ "${DNS_ENDPOINTS}" -gt 0 ]] && break
    DNS_HOST_PODS="$(kube -n "${K3K_NAMESPACE}" get pods -l k8s-app=kube-dns -o json 2>/dev/null |
      jq -r '.items | length' || echo 0)"
    if ((SECONDS >= deadline)); then break; fi
    if [[ "${DNS_HOST_PODS}" -eq 0 ]]; then
      echo "      CoreDNS not mirrored into ${K3K_NAMESPACE} yet"
    else
      echo "      CoreDNS host pod present, EndpointSlice still empty"
    fi
    sleep 15
  done

  if [[ "${DNS_ENDPOINTS}" -gt 0 ]]; then
    log "kube-dns EndpointSlice has ${DNS_ENDPOINTS} endpoint(s) — virtual-cluster DNS is up"
  elif [[ "${DNS_HOST_PODS}" -eq 0 ]]; then
    warn "CoreDNS was never mirrored into ${K3K_NAMESPACE} within ${K3K_DNS_TIMEOUT}s.
That is the k3k kubelet not syncing pods, not the label bug below. Check the
k3k-${K3K_NAMESPACE}-cluster-kubelet pods before looking at DNS."
  else
    warn "the ${K3K_DNS_SERVICE} EndpointSlice is EMPTY while a CoreDNS host pod exists
— all DNS inside the Rancher virtual cluster is returning 'connection refused',
Rancher and Fleet included.

CoreDNS itself is not the problem; prove that first:
  dig @<coredns-host-pod-ip> github.com      # works
  dig @<service-clusterip> github.com        # connection refused

The cause is the host CoreDNS pod in ${K3K_NAMESPACE} having lost its
k3k.io/clusterName label. Fix without downtime by re-adding the label to the HOST
pod, or durably by deleting the VIRTUAL CoreDNS pod so a fresh host pod is created
with it. Do not read a resulting 'curl error 6' anywhere as transient DNS."
  fi
fi

# ---------------------------------------------------------------------------
# 6. Guests
# ---------------------------------------------------------------------------

log "Step 6/6: guests"
VMS_JSON="$(kube get virtualmachines.kubevirt.io -A -o json 2>/dev/null || echo '{"items":[]}')"
mapfile -t STOPPED < <(
  jq -r '.items[]
    | select((.spec.runStrategy // "") == "Halted" or .spec.running == false)
    | "\(.metadata.namespace) \(.metadata.name) \(.spec.runStrategy // "null")"' \
    <<<"${VMS_JSON}" || true
)

if [[ ${#STOPPED[@]} -eq 0 ]]; then
  log "No stopped guests"
elif [[ "${START_VMS}" != "true" ]]; then
  log "${#STOPPED[@]} guest(s) are stopped and are being LEFT stopped (--no-start-vms):"
  for line in "${STOPPED[@]}"; do
    read -r ns name _ <<<"${line}"
    echo "      ${ns}/${name}"
  done
  echo "      Start the ones you want by hand, or re-run without --no-start-vms."
else
  log "Starting ${#STOPPED[@]} guest(s) in batches of ${VM_BATCH}"
  # Batched, because a simultaneous start storms Longhorn with attach and rebuild
  # work. Each batch waits for its VMIs to appear before the next is patched.
  batch=()
  flush_batch() {
    [[ ${#batch[@]} -gt 0 ]] || return 0
    for item in "${batch[@]}"; do
      read -r ns name strategy <<<"${item}"
      # KubeVirt rejects a VM carrying both spec.running and spec.runStrategy, so
      # patch whichever field the object actually has — the same split shutdown.sh
      # makes in the other direction.
      #
      # `Always` is a START INSTRUCTION, not the value that sticks. Measured
      # 2026-12-08: all eleven guests settled on `RerunOnFailure` within minutes,
      # because each is owned by something that declares its own value — the
      # Harvester CAPI provider for the trust and access machines, a Fleet bundle
      # for haos. That is the correct outcome and is left alone: the guest is
      # running, and its owner's declared value wins. Do not "fix" this to
      # RerunOnFailure, which would be guessing a different owner's intent.
      if [[ "${strategy}" == "null" ]]; then
        log "Starting ${ns}/${name} (spec.running=true)"
        run kube -n "${ns}" patch virtualmachine "${name}" --type merge \
          -p '{"spec":{"running":true}}'
      else
        log "Starting ${ns}/${name} (spec.runStrategy=Always)"
        run kube -n "${ns}" patch virtualmachine "${name}" --type merge \
          -p '{"spec":{"runStrategy":"Always"}}'
      fi
    done
    if [[ "${DRY_RUN}" != "true" ]]; then
      log "Waiting up to ${VM_TIMEOUT}s for this batch to report Ready"
      local deadline=$((SECONDS + VM_TIMEOUT))
      while :; do
        pending=""
        for item in "${batch[@]}"; do
          read -r ns name _ <<<"${item}"
          ready="$(kube -n "${ns}" get virtualmachine "${name}" -o json 2>/dev/null |
            jq -r '.status.ready // false' || echo false)"
          [[ "${ready}" == "true" ]] || pending+=" ${ns}/${name}"
        done
        [[ -z "${pending// /}" ]] && break
        if ((SECONDS >= deadline)); then
          warn "guest(s) not Ready after ${VM_TIMEOUT}s:${pending}"
          break
        fi
        echo "      waiting on:${pending}"
        sleep 15
      done
    fi
    batch=()
  }
  for line in "${STOPPED[@]}"; do
    batch+=("${line}")
    if [[ ${#batch[@]} -ge ${VM_BATCH} ]]; then
      flush_batch
    fi
  done
  flush_batch
fi

cat <<EOF

==> Harvester cluster is back up.

Worth confirming by hand, because no check above covers it:
  * the k3k Rancher answers and shows both GitRepos syncing — it is the thing the
    Fleet agent in step 4 talks to, and a green agent only means it reached SOMETHING
  * all three mesh cables, with the iperf3 sweep from apps/network/harvester.md,
    if any cabling was disturbed. Step 2's checks pass with one dead link.
  * each started guest's own workloads — a Ready VM only means the VM booted

If a guest cluster's nodes came back but its workloads did not, check the guest's
own control plane before suspecting Harvester.
EOF
