#!/usr/bin/env bash
# Install the same providers into the workload Talos cluster, pivot management
# with clusterctl move, and verify the target controllers reconcile the cluster.
set -Eeuo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
. "$script_dir/common.sh"

ensure_tools
ensure_state_dir
require_cmd kubectl

kind_exists || die "kind cluster $BOOTSTRAP_CLUSTER_NAME does not exist; cannot pivot"
[[ -f "$KIND_KUBECONFIG" ]] || die "missing $KIND_KUBECONFIG"
[[ -f "$TARGET_KUBECONFIG" ]] || die "missing $TARGET_KUBECONFIG; run talos-cluster.sh first"

log "checking workload cluster API"
target_kubectl get --raw=/readyz >/dev/null || die "workload cluster API is not reachable"

log "installing providers in workload cluster"
"$script_dir/providers.sh" target

log "moving Cluster API objects from kind to workload cluster"
clusterctl_cmd move \
  --kubeconfig "$KIND_KUBECONFIG" \
  --to-kubeconfig "$TARGET_KUBECONFIG" \
  --namespace "$CAPMOX_NAMESPACE"

log "verifying workload cluster resources"
deadline=$((SECONDS + CAPMOX_WAIT_TIMEOUT))
while true; do
  available="$(target_kubectl -n "$CAPMOX_NAMESPACE" get cluster "$CAPMOX_CLUSTER_NAME" \
    -o jsonpath='{range .status.conditions[?(@.type=="Available")]}{.status}{end}' 2>/dev/null || true)"
  if [[ "$available" == "True" ]]; then
    break
  fi
  if ((SECONDS >= deadline)); then
    clusterctl_cmd describe cluster "$CAPMOX_CLUSTER_NAME" -n "$CAPMOX_NAMESPACE" \
      --kubeconfig "$TARGET_KUBECONFIG" --show-conditions all || true
    die "moved cluster did not become Ready on the workload cluster"
  fi
  sleep 10
done

target_kubectl -n "$CAPMOX_NAMESPACE" get cluster,machines,proxmoxmachines,taloscontrolplanes
clusterctl_cmd describe cluster "$CAPMOX_CLUSTER_NAME" -n "$CAPMOX_NAMESPACE" \
  --kubeconfig "$TARGET_KUBECONFIG"

log "pivot complete"
log "verify the output above, then remove the temporary kind cluster: make bootstrap-delete"
