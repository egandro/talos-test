#!/usr/bin/env bash
# Show the temporary kind bootstrap cluster status.
set -Eeuo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
. "$script_dir/common.sh"

ensure_tools
echo "=== kind / bootstrap ==="
if kind_exists && [[ -f "$KIND_KUBECONFIG" ]]; then
  clusterctl_cmd describe cluster "$CAPMOX_CLUSTER_NAME" -n "$CAPMOX_NAMESPACE" \
    --kubeconfig "$KIND_KUBECONFIG" || true
else
  echo "kind cluster $BOOTSTRAP_CLUSTER_NAME not found (run 'make bootstrap')"
fi
