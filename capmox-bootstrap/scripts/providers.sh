#!/usr/bin/env bash
# Install the pinned Cluster API / CAPMOX / Talos / IPAM providers.
#   providers.sh kind     -> into the temporary kind bootstrap cluster
#   providers.sh target   -> into the workload Talos cluster (before pivot)
set -Eeuo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
. "$script_dir/common.sh"

target="${1:-}"
case "$target" in
  kind)
    ensure_tools
    kubeconfig="$KIND_KUBECONFIG"
    ;;
  target)
    ensure_tools
    kubeconfig="$TARGET_KUBECONFIG"
    [[ -f "$kubeconfig" ]] || die "missing $kubeconfig; run talos-cluster.sh and wait for the cluster first"
    ;;
  *)
    die "usage: $0 kind|target"
    ;;
esac

require_cmd kubectl
[[ -f "$kubeconfig" ]] || die "missing kubeconfig $kubeconfig"

log "initializing Cluster API providers on $target"
clusterctl_cmd init \
  --kubeconfig "$kubeconfig" \
  --core "cluster-api:${CAPI_VERSION}" \
  --bootstrap "talos:${CABPT_VERSION}" \
  --control-plane "talos:${CACPPT_VERSION}" \
  --infrastructure "proxmox:${CAPMOX_VERSION}" \
  --ipam "in-cluster:${IPAM_VERSION}"

log "setting CAPMOX controller image to $CAPMOX_IMAGE"
kubectl --kubeconfig "$kubeconfig" -n capmox-system set image deployment/capmox-controller-manager \
  manager="$CAPMOX_IMAGE" >/dev/null

api_url="${CAPMOX_PROXMOX_URL:-$PROXMOX_URL}"
log "updating CAPMOX credentials secret on $target"
kubectl --kubeconfig "$kubeconfig" -n capmox-system create secret generic capmox-manager-credentials \
  --from-literal="url=${api_url}" \
  --from-literal="token=${PROXMOX_TOKEN}" \
  --from-literal="secret=${PROXMOX_SECRET}" \
  --dry-run=client -o yaml |
  kubectl --kubeconfig "$kubeconfig" apply -f -
kubectl --kubeconfig "$kubeconfig" -n capmox-system rollout restart deployment/capmox-controller-manager >/dev/null

log "checking provider controllers on $target"
kubectl --kubeconfig "$kubeconfig" -n capmox-system rollout status deployment/capmox-controller-manager --timeout=300s
kubectl --kubeconfig "$kubeconfig" get deployments -A | grep -E 'capmox|cap-a|cap-t|capi-' || true
