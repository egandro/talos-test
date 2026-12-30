#!/usr/bin/env bash
# Show the bootstrap/workload cluster status.
set -Eeuo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
. "$script_dir/common.sh"

ensure_tools
if kind_exists && [[ -f "$KIND_KUBECONFIG" ]]; then
  echo "=== kind / bootstrap ==="
  clusterctl_cmd describe cluster "$CAPMOX_CLUSTER_NAME" -n "$CAPMOX_NAMESPACE" \
    --kubeconfig "$KIND_KUBECONFIG" || true
fi
if [[ -f "$TARGET_KUBECONFIG" ]]; then
  echo "=== workload cluster ==="
  target_kubectl get nodes -o wide || true
  target_kubectl -n "$CAPMOX_NAMESPACE" get cluster,machines,proxmoxmachines,taloscontrolplanes || true
  clusterctl_cmd describe cluster "$CAPMOX_CLUSTER_NAME" -n "$CAPMOX_NAMESPACE" \
    --kubeconfig "$TARGET_KUBECONFIG" || true
fi
