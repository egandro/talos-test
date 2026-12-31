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
  if target_kubectl get crd clusters.cluster.x-k8s.io >/dev/null 2>&1; then
    target_kubectl -n "$CAPMOX_NAMESPACE" get cluster,machines,proxmoxmachines,taloscontrolplanes || true
    clusterctl_cmd describe cluster "$CAPMOX_CLUSTER_NAME" -n "$CAPMOX_NAMESPACE" \
      --kubeconfig "$TARGET_KUBECONFIG" || true
  else
    echo "(CAPI providers not installed in workload cluster yet; run 'make pivot')"
  fi
fi
