#!/usr/bin/env bash
# Install MetalLB and the management, office and public L2 address pools.
set -Eeuo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root_dir="$(cd "$script_dir/.." && pwd)"

for env_file in "$root_dir/env.sample" "$root_dir/.env" "$root_dir/config/network.env"; do
  if [[ -f "$env_file" ]]; then
    set -a
    # shellcheck disable=SC1090
    . "$env_file"
    set +a
  fi
done

METALLB_VERSION="${TALOS_METALLB_VERSION:-v0.16.2}"
MANAGEMENT_POOL="${MANAGEMENT_METALLB_POOL:?set MANAGEMENT_METALLB_POOL in config/network.env}"
MANAGEMENT_INTERFACE="${MANAGEMENT_METALLB_INTERFACE:-${TALOS_METALLB_INTERFACE:-eth1}}"
OFFICE_POOL="${OFFICE_METALLB_POOL:?set OFFICE_METALLB_POOL in config/network.env}"
OFFICE_INTERFACE="${OFFICE_METALLB_INTERFACE:-eth3}"
PUBLIC_POOL="${PUBLIC_METALLB_POOL:?set PUBLIC_METALLB_POOL in config/network.env}"
PUBLIC_INTERFACE="${PUBLIC_METALLB_INTERFACE:-eth3}"
CLUSTER_DIR="$root_dir/cluster"
KUBECONFIG_FILE="$CLUSTER_DIR/kubeconfig"
MANIFEST_URL="https://raw.githubusercontent.com/metallb/metallb/${METALLB_VERSION}/config/manifests/metallb-native.yaml"

mode=install
case "${1:-}" in
  --uninstall|--remove) mode=uninstall ;;
  "") ;;
  -h|--help)
    cat <<EOF
Usage: $(basename "$0") [--uninstall]

Install MetalLB $METALLB_VERSION, namespace metallb-system and the L2 pools:
  management  $MANAGEMENT_POOL on $MANAGEMENT_INTERFACE (vmbr1, all nodes)
  office      $OFFICE_POOL on $OFFICE_INTERFACE (vmbr3, ingress-plane=office nodes)
  public      $PUBLIC_POOL on $PUBLIC_INTERFACE (vmbr4, ingress-plane=public nodes)

--uninstall removes MetalLB and its pool resources.
EOF
    exit 0
    ;;
  *) echo "error: unknown argument: $1" >&2; exit 1 ;;
esac

log() { printf '==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

command -v kubectl >/dev/null 2>&1 || die "required command not found: kubectl"
[[ -f "$KUBECONFIG_FILE" ]] || die "missing $KUBECONFIG_FILE; run 'make talos-cluster' first"
export KUBECONFIG="$KUBECONFIG_FILE"

if [[ "$mode" == uninstall ]]; then
  log "removing MetalLB resources"
  kubectl delete -f "$MANIFEST_URL" --ignore-not-found >/dev/null 2>&1 || true
  kubectl delete namespace metallb-system --ignore-not-found --wait=false >/dev/null 2>&1 || true
  echo "MetalLB removed."
  exit 0
fi

log "deploying MetalLB $METALLB_VERSION"
kubectl apply -f "$MANIFEST_URL" >/dev/null
kubectl wait --for=condition=Established \
  crd/ipaddresspools.metallb.io crd/l2advertisements.metallb.io --timeout=120s >/dev/null

kubectl label namespace metallb-system \
  pod-security.kubernetes.io/enforce=privileged --overwrite >/dev/null
kubectl -n metallb-system rollout restart daemonset/speaker >/dev/null 2>&1 || true
kubectl -n metallb-system rollout status deployment/controller --timeout=300s >/dev/null
kubectl -n metallb-system rollout status daemonset/speaker --timeout=300s >/dev/null

log "configuring MetalLB pools (management, office, public)"
kubectl apply -f - >/dev/null <<YAML
apiVersion: metallb.io/v1beta1
kind: IPAddressPool
metadata:
  name: management
  namespace: metallb-system
spec:
  addresses:
    - ${MANAGEMENT_POOL}
---
apiVersion: metallb.io/v1beta1
kind: L2Advertisement
metadata:
  name: management-l2
  namespace: metallb-system
spec:
  ipAddressPools:
    - management
  interfaces:
    - ${MANAGEMENT_INTERFACE}
---
apiVersion: metallb.io/v1beta1
kind: IPAddressPool
metadata:
  name: office
  namespace: metallb-system
spec:
  addresses:
    - ${OFFICE_POOL}
  autoAssign: false
---
apiVersion: metallb.io/v1beta1
kind: L2Advertisement
metadata:
  name: office-l2
  namespace: metallb-system
spec:
  ipAddressPools:
    - office
  nodeSelectors:
    - matchLabels:
        ingress-plane: office
  interfaces:
    - ${OFFICE_INTERFACE}
---
apiVersion: metallb.io/v1beta1
kind: IPAddressPool
metadata:
  name: public
  namespace: metallb-system
spec:
  addresses:
    - ${PUBLIC_POOL}
  autoAssign: false
---
apiVersion: metallb.io/v1beta1
kind: L2Advertisement
metadata:
  name: public-l2
  namespace: metallb-system
spec:
  ipAddressPools:
    - public
  nodeSelectors:
    - matchLabels:
        ingress-plane: public
  interfaces:
    - ${PUBLIC_INTERFACE}
YAML

kubectl -n metallb-system get pods
echo
echo "MetalLB ready:"
echo "  management: $MANAGEMENT_POOL on $MANAGEMENT_INTERFACE (all nodes)"
echo "  office:     $OFFICE_POOL on $OFFICE_INTERFACE (ingress-plane=office)"
echo "  public:     $PUBLIC_POOL on $PUBLIC_INTERFACE (ingress-plane=public)"
