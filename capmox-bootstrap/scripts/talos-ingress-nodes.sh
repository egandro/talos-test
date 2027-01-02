#!/usr/bin/env bash
# Create the dedicated office/public ingress worker nodes (2 per plane, pinned
# to separate Proxmox hosts) and label them for ingress + MetalLB scheduling.
set -Eeuo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
. "$script_dir/common.sh"

require_cmd kubectl
require_cmd jq
require_cmd python3
ensure_state_dir

cluster_exists() {
  local kubeconfig="$1"
  kubectl --kubeconfig "$kubeconfig" -n "$CAPMOX_NAMESPACE" \
    get cluster "$CAPMOX_CLUSTER_NAME" >/dev/null 2>&1
}

if [[ -f "$KIND_KUBECONFIG" ]] && cluster_exists "$KIND_KUBECONFIG"; then
  MGMT_KUBECONFIG="$KIND_KUBECONFIG"
  log "using kind bootstrap cluster $BOOTSTRAP_CLUSTER_NAME as management cluster"
elif [[ -f "$TARGET_KUBECONFIG" ]] && cluster_exists "$TARGET_KUBECONFIG"; then
  MGMT_KUBECONFIG="$TARGET_KUBECONFIG"
  log "using workload cluster $CAPMOX_CLUSTER_NAME as management cluster"
else
  die "cluster $CAPMOX_NAMESPACE/$CAPMOX_CLUSTER_NAME not found in kind or workload kubeconfig; run 'make bootstrap' and 'make talos-cluster' first"
fi

mgmt_kubectl() {
  kubectl --kubeconfig "$MGMT_KUBECONFIG" "$@"
}

INGRESS_KUBERNETES_VERSION="$(mgmt_kubectl -n "$CAPMOX_NAMESPACE" \
  get machinedeployment "${CAPMOX_CLUSTER_NAME}-workers" \
  -o jsonpath='{.spec.template.spec.version}' 2>/dev/null || true)"
INGRESS_KUBERNETES_VERSION="${INGRESS_KUBERNETES_VERSION:-$CAPMOX_KUBERNETES_VERSION}"
export INGRESS_KUBERNETES_VERSION
RENDERED_INGRESS_MANIFEST="$STATE_DIR/ingress-nodes.yaml"
export RENDERED_INGRESS_MANIFEST

log "rendering ingress worker manifests to $RENDERED_INGRESS_MANIFEST"
python3 "$script_dir/render-ingress-nodes.py"

log "applying office/public ingress MachineDeployments"
mgmt_kubectl apply -f "$RENDERED_INGRESS_MANIFEST"

wait_node() {
  local plane="$1" pve="$2" md node_name ready deadline
  md="${CAPMOX_CLUSTER_NAME}-${plane}-ingress-${pve}"
  deadline=$((SECONDS + CAPMOX_WAIT_TIMEOUT))
  log "waiting for ingress node $md on $pve"
  while :; do
    node_name="$(mgmt_kubectl -n "$CAPMOX_NAMESPACE" get machines -o json 2>/dev/null |
      jq -r --arg p "${md}-" '.items[]? | select(.metadata.name | startswith($p)) | .status.nodeRef.name // empty' |
      head -n1)"
    if [[ -n "$node_name" ]]; then
      ready="$(mgmt_kubectl get node "$node_name" \
        -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)"
      [[ "$ready" == "True" ]] && break
    fi
    ((SECONDS < deadline)) || {
      mgmt_kubectl -n "$CAPMOX_NAMESPACE" get machines,proxmoxmachines -o wide || true
      die "timed out waiting for ingress node $md on $pve"
    }
    sleep 5
  done
  log "labelling node $node_name (ingress-plane=$plane, ingress-pve=$pve)"
  mgmt_kubectl label node "$node_name" \
    "ingress-plane=$plane" "ingress-pve=$pve" --overwrite >/dev/null
}

for plane in office public; do
  if [[ "$plane" == office ]]; then
    pves="$CAPMOX_OFFICE_INGRESS_PVES"
  else
    pves="$CAPMOX_PUBLIC_INGRESS_PVES"
  fi
  for pve in ${pves//,/ }; do
    wait_node "$plane" "$pve"
  done
done

mgmt_kubectl get nodes -l ingress-plane -L ingress-plane,ingress-pve
log "ingress worker nodes are ready; run 'make ingress' next"
