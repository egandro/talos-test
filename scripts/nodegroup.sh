#!/usr/bin/env bash
# Manage opt-in groups of CAPMOX/CAPI worker nodes (fastlane, airgap, ...).
#
#   nodegroup.sh <group> create [N]          create CAPI MachineDeployment, wait, label/taint
#   nodegroup.sh <group> drop [--force] [--yes]
#   nodegroup.sh <group> status
#   nodegroup.sh <group> taint               re-apply labels and taints
#   nodegroup.sh <group> prune               remove stale Node objects
#
# A group is defined by TALOS_<GROUP>_* settings in env.sample / .env:
#   COUNT CORES MEMORY_MB DISK_GB VM_ID_BASE     (VM_ID_BASE is required)
#   VM_ID_END  default VM_ID_BASE + 49
#   LABELS     default "runner=true <group>=true"
#   TAINTS     default "<group>=true:NoSchedule"
#
# Nodes are created as a CAPI MachineDeployment in CAPMOX_NAMESPACE, cloning the
# cluster's worker ProxmoxMachineTemplate through a group-specific copy.
set -Eeuo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "$script_dir/lib.sh"
root_dir="$ROOT_DIR"

log() { printf '==> %s\n' "$*"; }
warn() { printf 'warning: %s\n' "$*" >&2; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

USAGE="usage: $0 <group> create [N] | drop [--force] [--yes] | status | taint | prune"
GROUP="${1:-}"
ACTION="${2:-}"
[[ -n "$GROUP" && -n "$ACTION" ]] || die "$USAGE"
shift 2
[[ "$GROUP" =~ ^[a-z][a-z0-9]*$ ]] || die "group name must be lowercase letters/digits: $GROUP"
GROUP_UP="${GROUP^^}"

group_cfg() {
  local var="TALOS_${GROUP_UP}_$1"
  printf '%s' "${!var:-${2:-}}"
}

CLUSTER_NAME="${CAPMOX_CLUSTER_NAME:-${TALOS_CLUSTER_NAME:-talos-test}}"
NAMESPACE="${CAPMOX_NAMESPACE:-capi}"
CLUSTER_DIR="$root_dir/cluster"
KUBECONFIG_FILE="$CLUSTER_DIR/kubeconfig"
MD="${CLUSTER_NAME}-${GROUP}"
PMT="${CLUSTER_NAME}-${GROUP}"
TCT="${CLUSTER_NAME}-${GROUP}"

NG_COUNT="$(group_cfg COUNT 1)"
NG_CORES="$(group_cfg CORES 4)"
NG_MEMORY="$(group_cfg MEMORY_MB 8192)"
NG_DISK="$(group_cfg DISK_GB 32)"
NG_ID_BASE="$(group_cfg VM_ID_BASE)"
NG_ID_END="$(group_cfg VM_ID_END)"
NG_LABELS="$(group_cfg LABELS "runner=true $GROUP=true")"
NG_TAINTS="$(group_cfg TAINTS "$GROUP=true:NoSchedule")"
JOB_NAMESPACES="${GITLAB_RUNNER_NAMESPACE:-gitlab-runner} ${GITLAB_RUNNER_AIRGAP_NAMESPACE:-gitlab-runner-airgap}"

[[ "$NG_ID_BASE" =~ ^[0-9]+$ ]] ||
  die "TALOS_${GROUP_UP}_VM_ID_BASE is not set (add the $GROUP group to env.sample / .env)"
[[ -n "$NG_ID_END" ]] || NG_ID_END=$((NG_ID_BASE + 49))
for n in "$NG_COUNT" "$NG_CORES" "$NG_MEMORY" "$NG_DISK" "$NG_ID_BASE" "$NG_ID_END"; do
  [[ "$n" =~ ^[0-9]+$ ]] || die "invalid numeric setting for $GROUP: $n"
done

for cmd in kubectl jq; do
  command -v "$cmd" >/dev/null 2>&1 || die "required command not found: $cmd"
done
[[ -f "$KUBECONFIG_FILE" ]] || die "missing $KUBECONFIG_FILE; run 'make cluster' first"
export KUBECONFIG="$KUBECONFIG_FILE"
kubectl -n "$NAMESPACE" get cluster "$CLUSTER_NAME" >/dev/null 2>&1 ||
  die "Cluster $NAMESPACE/$CLUSTER_NAME not found; run 'make cluster' first (CAPI must be pivoted)"

group_machines() {
  kubectl -n "$NAMESPACE" get machines \
    -l "cluster.x-k8s.io/deployment-name=${MD}" -o json 2>/dev/null
}

group_nodes() {
  group_machines |
    jq -r '.items[]? | .status.nodeRef.name // empty' |
    sort -u
}

apply_labels_taints() { # node
  local node="$1" t
  # shellcheck disable=SC2086
  kubectl label node "$node" $NG_LABELS --overwrite >/dev/null
  for t in $NG_TAINTS; do
    kubectl taint node "$node" "$t" --overwrite >/dev/null
  done
}

taints_patch_yaml() {
  local t key rest
  echo "apiVersion: v1alpha1"
  echo "kind: KubeNodeConfig"
  echo "taints:"
  for t in $NG_TAINTS; do
    [[ "$t" == *=*:* ]] || die "bad taint '$t' (want key=value:Effect)"
    key="${t%%=*}"
    rest="${t#*=}"
    printf '  %s: "%s"\n' "$key" "$rest"
  done
}

show_nodes() {
  local -a nodes
  local kv keys=() node
  mapfile -t nodes < <(group_nodes)
  ((${#nodes[@]} > 0)) || return 0
  for kv in $NG_LABELS; do keys+=("${kv%%=*}"); done
  local IFS=,
  kubectl get nodes "${nodes[@]}" -L "${keys[*]}" 2>/dev/null || true
  unset IFS
  for node in "${nodes[@]}"; do
    printf '%s taints: %s\n' "$node" \
      "$(kubectl get node "$node" -o jsonpath='{range .spec.taints[*]}{.key}={.value}:{.effect} {end}' 2>/dev/null)"
  done
}

ensure_group_templates() {
  local base_pmt base_tct patch version
  base_pmt="${CLUSTER_NAME}-worker"
  base_tct="${CLUSTER_NAME}-worker"
  kubectl -n "$NAMESPACE" get proxmoxmachinetemplate "$base_pmt" >/dev/null 2>&1 ||
    die "ProxmoxMachineTemplate $NAMESPACE/$base_pmt not found"
  kubectl -n "$NAMESPACE" get talosconfigtemplate "$base_tct" >/dev/null 2>&1 ||
    die "TalosConfigTemplate $NAMESPACE/$base_tct not found"

  log "ensuring ProxmoxMachineTemplate $PMT (VMIDs $NG_ID_BASE-$NG_ID_END)"
  kubectl -n "$NAMESPACE" get proxmoxmachinetemplate "$base_pmt" -o json |
    jq --arg name "$PMT" --arg ns "$NAMESPACE" \
      --argjson cores "$NG_CORES" --argjson mem "$NG_MEMORY" \
      --argjson disk "$NG_DISK" --argjson start "$NG_ID_BASE" --argjson end "$NG_ID_END" '
      del(.status, .metadata.uid, .metadata.resourceVersion, .metadata.generation,
          .metadata.creationTimestamp, .metadata.managedFields, .metadata.ownerReferences,
          .metadata.annotations)
      | .metadata.name = $name
      | .metadata.namespace = $ns
      | .spec.template.spec.numSockets = 1
      | .spec.template.spec.numCores = $cores
      | .spec.template.spec.memoryMiB = $mem
      | .spec.template.spec.disks.bootVolume.sizeGb = $disk
      | .spec.template.spec.vmIDRange = {start: $start, end: $end}
    ' | kubectl apply -f - >/dev/null

  patch="$(taints_patch_yaml)"
  log "ensuring TalosConfigTemplate $TCT (taints: $NG_TAINTS)"
  kubectl -n "$NAMESPACE" get talosconfigtemplate "$base_tct" -o json |
    jq --arg name "$TCT" --arg ns "$NAMESPACE" --arg patch "$patch" '
      del(.status, .metadata.uid, .metadata.resourceVersion, .metadata.generation,
          .metadata.creationTimestamp, .metadata.managedFields, .metadata.ownerReferences,
          .metadata.annotations)
      | .metadata.name = $name
      | .metadata.namespace = $ns
      | .spec.template.spec.strategicPatches = ((.spec.template.spec.strategicPatches // []) + [$patch])
    ' | kubectl apply -f - >/dev/null

  version="$(kubectl -n "$NAMESPACE" get machinedeployment "${CLUSTER_NAME}-workers" \
    -o jsonpath='{.spec.template.spec.version}' 2>/dev/null || true)"
  [[ -n "$version" ]] || version="v${TALOS_K8S_VERSION:-1.37.1}"
  [[ "$version" == v* ]] || version="v$version"
  echo "$version"
}

apply_group_md() { # count version
  local count="$1" version="$2"
  log "ensuring MachineDeployment $MD (replicas $count, Kubernetes $version)"
  kubectl apply -f - >/dev/null <<EOF
apiVersion: cluster.x-k8s.io/v1beta2
kind: MachineDeployment
metadata:
  name: ${MD}
  namespace: ${NAMESPACE}
  labels:
    cluster.x-k8s.io/cluster-name: ${CLUSTER_NAME}
spec:
  clusterName: ${CLUSTER_NAME}
  replicas: ${count}
  selector:
    matchLabels: {}
  template:
    metadata:
      labels:
        cluster.x-k8s.io/cluster-name: ${CLUSTER_NAME}
        node-role.kubernetes.io/node: ""
    spec:
      clusterName: ${CLUSTER_NAME}
      version: ${version}
      bootstrap:
        configRef:
          apiGroup: bootstrap.cluster.x-k8s.io
          kind: TalosConfigTemplate
          name: ${TCT}
      infrastructureRef:
        apiGroup: infrastructure.cluster.x-k8s.io
        kind: ProxmoxMachineTemplate
        name: ${PMT}
EOF
}

cmd_create() {
  local count="${1:-$NG_COUNT}" version deadline
  [[ "$count" =~ ^[0-9]+$ ]] || die "count must be a number: $count"
  ((count > 0)) || die "count must be at least 1"
  kubectl get --raw=/readyz >/dev/null 2>&1 || die "Kubernetes API is not reachable"

  version="$(ensure_group_templates)"
  apply_group_md "$count" "$version"

  log "waiting for $MD Machines to become Ready"
  deadline=$((SECONDS + 1200))
  while true; do
    "$script_dir/repair-proxmox-hack.sh" --quiet >/dev/null 2>&1 || true
    local ready total
    total="$(group_machines | jq '[.items[]?] | length')"
    ready="$(group_machines | jq '[.items[]? | select(([.status.conditions[]? | select(.type=="Ready") | .status] | first) == "True") | select((.status.nodeRef.name // "") != "")] | length')"
    if ((total >= count && ready >= count)); then
      break
    fi
    if ((SECONDS >= deadline)); then
      kubectl -n "$NAMESPACE" get machines -l "cluster.x-k8s.io/deployment-name=${MD}" -o wide || true
      kubectl -n "$NAMESPACE" get proxmoxmachines -o wide || true
      die "timed out waiting for $GROUP Machines"
    fi
    sleep 5
  done

  local node
  while read -r node; do
    [[ -n "$node" ]] || continue
    log "labelling and tainting $node"
    apply_labels_taints "$node"
  done < <(group_nodes)

  log "$GROUP nodes"
  show_nodes
}

cmd_taint() {
  local node found=0
  while read -r node; do
    [[ -n "$node" ]] || continue
    log "labelling and tainting $node"
    apply_labels_taints "$node"
    found=1
  done < <(group_nodes)
  ((found)) || warn "no $GROUP nodes in the cluster"
}

cmd_status() {
  kubectl -n "$NAMESPACE" get machinedeployments "$MD" -o wide 2>/dev/null || true
  kubectl -n "$NAMESPACE" get machines -l "cluster.x-k8s.io/deployment-name=${MD}" -o wide 2>/dev/null || true
  show_nodes
}

cmd_prune() {
  local node found=0
  while read -r node; do
    [[ -n "$node" ]] || continue
    log "deleting stale Node $node"
    kubectl delete node "$node" --ignore-not-found >/dev/null
    found=1
  done < <(kubectl get nodes -l "cluster.x-k8s.io/cluster-name=${CLUSTER_NAME}" \
    --sort-by=.metadata.name -o json 2>/dev/null |
    jq -r --arg md "$MD" --argjson nodes "$(group_nodes | jq -R . | jq -s .)" '
      .items[]? | select(.metadata.labels["runner"] == "true") |
      .metadata.name as $n |
      select((.metadata.labels["node-role.kubernetes.io/node"] // "") == "") |
      empty')
  # Simpler, safe prune: stale group nodes are those we previously saw but have no Machine.
  kubectl get nodes -l "runner=true" -o json 2>/dev/null |
    jq -r --argjson nodes "$(group_nodes | jq -R . | jq -s .)" '
      .items[]? | .metadata.name as $n | select(($nodes | index($n)) == null) | $n
    ' | while read -r node; do
      [[ -n "$node" ]] || continue
      # Only delete nodes that carry this group's label.
      for kv in $NG_LABELS; do
        [[ "$kv" == *=* ]] || continue
        if kubectl get node "$node" -o json | jq -e --arg k "${kv%%=*}" --arg v "${kv#*=}" \
          '.metadata.labels[$k] == $v' >/dev/null 2>&1; then
          log "deleting stale Node $node"
          kubectl delete node "$node" --ignore-not-found >/dev/null
          found=1
          break
        fi
      done
    done
  ((found)) || log "no stale $GROUP Nodes"
}

cmd_drop() {
  local force=false yes=false arg
  for arg in "$@"; do
    case "$arg" in
      --force) force=true ;;
      --yes) yes=true ;;
      --*) die "unknown option: $arg" ;;
      *) warn "CAPMOX node groups are dropped as a whole; ignoring node '$arg'" ;;
    esac
  done
  if ! $yes && ! $force; then
    read -r -p "Drop $GROUP group (MachineDeployment $MD) and all its nodes? [y/N] " reply
    [[ "${reply,,}" == y || "${reply,,}" == yes ]] || { log "aborted"; exit 0; }
  fi

  local nodes=()
  mapfile -t nodes < <(group_nodes)
  log "deleting MachineDeployment $MD"
  kubectl -n "$NAMESPACE" delete machinedeployment "$MD" --ignore-not-found >/dev/null || true

  local deadline=$((SECONDS + 900))
  while true; do
    "$script_dir/repair-proxmox-hack.sh" --quiet >/dev/null 2>&1 || true
    local left
    left="$(group_machines | jq '[.items[]?] | length' 2>/dev/null || echo 0)"
    if [[ "$left" == "0" ]] &&
      ! kubectl -n "$NAMESPACE" get proxmoxmachines -o json 2>/dev/null |
        jq -e --arg md "$MD" '.items[]? | select(.metadata.name | startswith($md + "-"))' >/dev/null 2>&1; then
      break
    fi
    if ((SECONDS >= deadline)); then
      warn "timed out waiting for $GROUP Machines to be removed"
      break
    fi
    sleep 5
  done

  kubectl -n "$NAMESPACE" delete proxmoxmachinetemplate "$PMT" --ignore-not-found >/dev/null 2>&1 || true
  kubectl -n "$NAMESPACE" delete talosconfigtemplate "$TCT" --ignore-not-found >/dev/null 2>&1 || true
  for node in "${nodes[@]}"; do
    [[ -n "$node" ]] && kubectl delete node "$node" --ignore-not-found >/dev/null 2>&1 || true
  done
  echo "$GROUP node group dropped."
}

case "$ACTION" in
  create) cmd_create "$@" ;;
  drop) cmd_drop "$@" ;;
  status) cmd_status ;;
  taint) cmd_taint ;;
  prune) cmd_prune ;;
  -h|--help) echo "$USAGE"; exit 0 ;;
  *) die "$USAGE" ;;
esac
