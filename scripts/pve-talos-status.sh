#!/usr/bin/env bash
# Show CAPMOX/Kubernetes status for one PVE node (maintenance/drain view).
set -Eeuo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root_dir="$(cd "$script_dir/.." && pwd)"
# shellcheck source=lib.sh
. "$script_dir/lib.sh"

node="${1:-${NODE:-}}"
[[ -n "$node" ]] || die "usage: $(basename "$0") <pve-node> (or make pve-talos-status NODE=pve3)"

CLUSTER_NAME="${CAPMOX_CLUSTER_NAME:-${TALOS_CLUSTER_NAME:-talos-test}}"
CAPMOX_NAMESPACE="${CAPMOX_NAMESPACE:-capi}"
CLUSTER_DIR="$root_dir/cluster"
KUBECONFIG_FILE="$CLUSTER_DIR/kubeconfig"

command -v kubectl >/dev/null 2>&1 || die "required command not found: kubectl"
command -v jq >/dev/null 2>&1 || die "required command not found: jq"
[[ -f "$KUBECONFIG_FILE" ]] || die "missing $KUBECONFIG_FILE; run 'make talos-cluster' first"
export KUBECONFIG="$KUBECONFIG_FILE"

echo "=== PVE node $node ==="

if pve_node_ssh "$node" "pvesh get /version >/dev/null 2>&1" 2>/dev/null; then
  echo "Proxmox API: reachable"
else
  echo "Proxmox API: unreachable"
fi

allowed="$(kubectl -n "$CAPMOX_NAMESPACE" get proxmoxcluster "$CLUSTER_NAME" -o jsonpath='{.spec.allowedNodes[*]}' 2>/dev/null || true)"
if [[ -z "$allowed" ]]; then
  echo "CAPMOX allowedNodes: (all nodes)"
elif [[ " $allowed " == *" $node "* ]]; then
  echo "CAPMOX allowedNodes: $allowed (includes $node)"
else
  echo "CAPMOX allowedNodes: $allowed (EXCLUDES $node — drained/maintenance)"
fi

mapfile -t pms < <(kubectl -n "$CAPMOX_NAMESPACE" get proxmoxmachines -l "cluster.x-k8s.io/cluster-name=$CLUSTER_NAME" -o json 2>/dev/null |
  jq -r --arg node "$node" '.items[]? | select(.status.proxmoxNode == $node) | "\(.metadata.name)\t\(.spec.virtualMachineID // "-")\t\(.status.vmStatus // "-")\t\(if .metadata.labels["cluster.x-k8s.io/control-plane"] != null then "control-plane" else "worker" end)"')

if ((${#pms[@]} == 0)); then
  echo "Talos nodes on $node: none"
  exit 0
fi

echo "Talos nodes on $node:"
for entry in "${pms[@]}"; do
  IFS=$'\t' read -r name vmid vmstatus role <<<"$entry"
  node_json="$(kubectl get node "$name" -o json 2>/dev/null || true)"
  if [[ -z "$node_json" ]]; then
    echo "  $name (vmID $vmid, vm=$vmstatus, $role): Kubernetes node not registered"
    continue
  fi
  ready="$(jq -r '.status.conditions[]? | select(.type == "Ready") | .status' <<<"$node_json" | head -n1)"
  unsched="$(jq -r '.spec.unschedulable // false' <<<"$node_json")"
  extra=""
  [[ "$unsched" == "true" ]] && extra=", cordoned"
  echo "  $name (vmID $vmid, vm=$vmstatus, $role): Ready=${ready:-Unknown}$extra"
done
