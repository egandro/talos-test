#!/usr/bin/env bash
# Wait for a maintained PVE node's Talos nodes to return, uncordon workers,
# and add the PVE node back to CAPMOX allowedNodes.
set -Eeuo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root_dir="$(cd "$script_dir/.." && pwd)"
# shellcheck source=lib.sh
. "$script_dir/lib.sh"

node="${1:-${NODE:-${PVE_NODE:-}}}"
[[ -n "$node" ]] || die "usage: $(basename "$0") <pve-node> (or make pve-talos-undrain NODE=pve3)"

CLUSTER_NAME="${CAPMOX_CLUSTER_NAME:-${TALOS_CLUSTER_NAME:-talos-test}}"
CAPMOX_NAMESPACE="${CAPMOX_NAMESPACE:-capi}"
CLUSTER_DIR="$root_dir/cluster"
KUBECONFIG_FILE="$CLUSTER_DIR/kubeconfig"

command -v kubectl >/dev/null 2>&1 || die "required command not found: kubectl"
command -v jq >/dev/null 2>&1 || die "required command not found: jq"
[[ -f "$KUBECONFIG_FILE" ]] || die "missing $KUBECONFIG_FILE; run 'make talos-cluster' first"
export KUBECONFIG="$KUBECONFIG_FILE"

# 1. Wait for the PVE node to answer again.
for i in $(seq 1 120); do
  if pve_node_ssh "$node" "pvesh get /version >/dev/null 2>&1" 2>/dev/null; then
    break
  fi
  if [[ "$i" -eq 120 ]]; then
    die "PVE node $node did not become reachable in time"
  fi
  sleep 5
done
log "PVE node $node is reachable"

# 2. Wait for its Talos nodes to be Ready, then uncordon workers.
mapfile -t names < <(kubectl -n "$CAPMOX_NAMESPACE" get proxmoxmachines -o json |
  jq -r --arg node "$node" '.items[]? | select(.status.proxmoxNode == $node) | .metadata.name')
if ((${#names[@]} == 0)); then
  warn "no CAPMOX ProxmoxMachines found on $node; skipping node wait"
fi

for name in "${names[@]}"; do
  log "waiting for Talos node $name to become Ready"
  ready=0
  for i in $(seq 1 180); do
    if [[ "$(kubectl get node "$name" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)" == "True" ]]; then
      ready=1
      break
    fi
    sleep 5
  done
  ((ready)) || die "Talos node $name did not become Ready in time"
  if [[ -z "$(kubectl get node "$name" -o json | jq -r '.metadata.labels["node-role.kubernetes.io/control-plane"] // ""')" ]]; then
    log "uncordoning worker $name"
    kubectl uncordon "$name" >/dev/null
  fi
done

# 3. Restore CAPMOX allowedNodes including this PVE node.
existing="$(kubectl -n "$CAPMOX_NAMESPACE" get proxmoxcluster "$CLUSTER_NAME" -o jsonpath='{.spec.allowedNodes[*]}' 2>/dev/null || true)"
if [[ -n "$existing" ]]; then
  allowed=()
  found=0
  for n in $existing; do
    allowed+=("$n")
    [[ "$n" == "$node" ]] && found=1
  done
  if ((found == 0)); then
    allowed+=("$node")
    payload="$(printf '%s\n' "${allowed[@]}" | jq -R . | jq -s '{spec:{allowedNodes:.}}')"
    log "restoring $node in CAPMOX allowedNodes"
    kubectl -n "$CAPMOX_NAMESPACE" patch proxmoxcluster "$CLUSTER_NAME" --type=merge -p "$payload" >/dev/null
  fi
else
  warn "CAPMOX allowedNodes is empty (all nodes allowed); nothing to restore"
fi

log "$node maintenance complete: nodes Ready and CAPMOX scheduling restored"
