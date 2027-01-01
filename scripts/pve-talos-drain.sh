#!/usr/bin/env bash
# Drain and gracefully shut down the Talos nodes running on one PVE node,
# and exclude that PVE node from CAPMOX scheduling.
set -Eeuo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root_dir="$(cd "$script_dir/.." && pwd)"
# shellcheck source=lib.sh
. "$script_dir/lib.sh"

node="${1:-${NODE:-${PVE_NODE:-}}}"
[[ -n "$node" ]] || die "usage: $(basename "$0") <pve-node> (or make pve-talos-drain NODE=pve3)"

CLUSTER_NAME="${CAPMOX_CLUSTER_NAME:-${TALOS_CLUSTER_NAME:-talos-test}}"
CAPMOX_NAMESPACE="${CAPMOX_NAMESPACE:-capi}"
CLUSTER_DIR="$root_dir/cluster"
KUBECONFIG_FILE="$CLUSTER_DIR/kubeconfig"
TALOSCONFIG_FILE="$CLUSTER_DIR/talosconfig"

command -v kubectl >/dev/null 2>&1 || die "required command not found: kubectl"
command -v jq >/dev/null 2>&1 || die "required command not found: jq"
command -v talosctl >/dev/null 2>&1 || die "required command not found: talosctl"
[[ -f "$KUBECONFIG_FILE" ]] || die "missing $KUBECONFIG_FILE; run 'make talos-cluster' first"
[[ -f "$TALOSCONFIG_FILE" ]] || die "missing $TALOSCONFIG_FILE; run 'make talos-cluster' first"
export KUBECONFIG="$KUBECONFIG_FILE"
export TALOSCONFIG="$TALOSCONFIG_FILE"

# 1. Exclude the PVE node from CAPMOX scheduling.
existing="$(kubectl -n "$CAPMOX_NAMESPACE" get proxmoxcluster "$CLUSTER_NAME" -o jsonpath='{.spec.allowedNodes[*]}' 2>/dev/null || true)"
if [[ -n "$existing" ]]; then
  allowed=()
  for n in $existing; do
    [[ "$n" == "$node" ]] || allowed+=("$n")
  done
  ((${#allowed[@]} > 0)) || die "refusing to remove the last CAPMOX allowed node ($node)"
  payload="$(printf '%s\n' "${allowed[@]}" | jq -R . | jq -s '{spec:{allowedNodes:.}}')"
  log "excluding $node from CAPMOX allowedNodes"
  kubectl -n "$CAPMOX_NAMESPACE" patch proxmoxcluster "$CLUSTER_NAME" --type=merge -p "$payload" >/dev/null
fi

# 2. Find the Machines/ProxmoxMachines hosted on that PVE node.
mapfile -t pms < <(kubectl -n "$CAPMOX_NAMESPACE" get proxmoxmachines -l "cluster.x-k8s.io/cluster-name=$CLUSTER_NAME" -o json |
  jq -r --arg node "$node" '.items[]? | select(.status.proxmoxNode == $node) | "\(.metadata.name)\t\(.spec.virtualMachineID)\t\(if .metadata.labels["cluster.x-k8s.io/control-plane"] != null then "control-plane" else "worker" end)"')
if ((${#pms[@]} == 0)); then
  warn "no CAPMOX ProxmoxMachines found on $node"
  exit 0
fi

# 3. Drain workers; collect node IPs (for graceful Talos shutdown).
declare -a node_ips
for entry in "${pms[@]}"; do
  IFS=$'\t' read -r name vmid role <<<"$entry"
  node_json="$(kubectl get node "$name" -o json 2>/dev/null || true)"
  if [[ -n "$node_json" ]]; then
    raw_ip="$(jq -r '.status.addresses[]? | select(.type == "InternalIP") | .address' <<<"$node_json" | head -n1)"
  else
    raw_ip=""
  fi
  if [[ -z "$raw_ip" && -n "$vmid" ]]; then
    raw_ip="$(pve_node_ssh "$node" "qm agent $vmid network-get-interfaces 2>/dev/null" 2>/dev/null |
      jq -r '.[] | .["ip-addresses"][]? | select(."ip-address-type" == "ipv4" and ."ip-address" != "127.0.0.1") | ."ip-address"' 2>/dev/null |
      grep -E '^172\.16\.173\.' | head -n1 || true)"
  fi
  [[ -n "$raw_ip" ]] && node_ips+=("$raw_ip")

  if [[ "$role" == "control-plane" ]]; then
    log "control-plane $name ($node, vmID ${vmid:-?}): skipping kubectl drain; will shut down"
  else
    log "draining worker $name"
    kubectl cordon "$name" >/dev/null 2>&1 || true
    kubectl drain "$name" --ignore-daemonsets --delete-emptydir-data --timeout=300s ||
      warn "drain of $name did not complete cleanly; continuing"
  fi
done

# 4. Gracefully shut down the Talos nodes.
idx=0
for entry in "${pms[@]}"; do
  IFS=$'\t' read -r name vmid _role <<<"$entry"
  ip="${node_ips[$idx]:-}"
  idx=$((idx + 1))
  if [[ -n "$ip" ]]; then
    log "shutting down Talos node $name ($ip)"
    talosctl -n "$ip" shutdown >/dev/null 2>&1 || {
      warn "talosctl shutdown failed for $name; trying PVE guest shutdown"
      [[ -n "$vmid" ]] && pve_node_ssh "$node" "qm shutdown $vmid --timeout 120" >/dev/null 2>&1 || true
    }
  elif [[ -n "$vmid" ]]; then
    log "shutting down VM $vmid ($name) via Proxmox"
    pve_node_ssh "$node" "qm shutdown $vmid --timeout 120" >/dev/null 2>&1 || warn "qm shutdown failed for VM $vmid"
  else
    warn "could not determine IP/VMID for $name; skipping shutdown"
  fi
done

cat <<EOF2

$node prepared for maintenance:
  - excluded from CAPMOX allowedNodes
  - workers drained/cordoned
  - Talos VMs shut down
You can now reboot/proceed with $node. After it is back run:
  make pve-talos-undrain NODE=$node
EOF2
