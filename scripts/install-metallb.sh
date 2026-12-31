#!/usr/bin/env bash
# Install MetalLB and the lab L2 address pool on the CAPMOX cluster.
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
METALLB_POOL="${TALOS_METALLB_POOL:-172.16.173.222-172.16.173.224}"
METALLB_INTERFACE="${TALOS_METALLB_INTERFACE:-eth1}"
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

Install MetalLB $METALLB_VERSION, namespace metallb-system and L2 pool
$METALLB_POOL on interface $METALLB_INTERFACE.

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

log "configuring pool $METALLB_POOL on $METALLB_INTERFACE"
kubectl apply -f - >/dev/null <<EOF
apiVersion: metallb.io/v1beta1
kind: IPAddressPool
metadata:
  name: talos-pool
  namespace: metallb-system
spec:
  addresses:
    - ${METALLB_POOL}
---
apiVersion: metallb.io/v1beta1
kind: L2Advertisement
metadata:
  name: talos-l2
  namespace: metallb-system
spec:
  ipAddressPools:
    - talos-pool
  interfaces:
    - ${METALLB_INTERFACE}
EOF

kubectl -n metallb-system get pods
echo
echo "MetalLB ready: pool $METALLB_POOL on $METALLB_INTERFACE"
