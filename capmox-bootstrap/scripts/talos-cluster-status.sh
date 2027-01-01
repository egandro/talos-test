#!/usr/bin/env bash
# Show the workload cluster status.
set -Eeuo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
. "$script_dir/common.sh"

ensure_tools
echo "=== workload cluster ==="
if [[ ! -f "$TARGET_KUBECONFIG" ]]; then
  echo "missing $TARGET_KUBECONFIG (run 'make talos-cluster')"
  exit 0
fi
target_kubectl get nodes -o wide || true
if target_kubectl get crd clusters.cluster.x-k8s.io >/dev/null 2>&1; then
  target_kubectl -n "$CAPMOX_NAMESPACE" get cluster,machines,proxmoxmachines,taloscontrolplanes || true
  clusterctl_cmd describe cluster "$CAPMOX_CLUSTER_NAME" -n "$CAPMOX_NAMESPACE" \
    --kubeconfig "$TARGET_KUBECONFIG" || true
else
  echo "(CAPI providers not installed in workload cluster yet; run 'make talos-pivot')"
fi
