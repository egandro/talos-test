#!/usr/bin/env bash
# Install the Proxmox CSI plugin and the local-zfs StorageClass.
# Uses the existing Proxmox API credentials from .env; no SSH needed.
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

CSI_NAMESPACE="${PROXMOX_CSI_NAMESPACE:-csi-proxmox}"
CSI_RELEASE="${PROXMOX_CSI_RELEASE:-proxmox-csi-plugin}"
CSI_VERSION="${PROXMOX_CSI_VERSION:-0.5.19}"
CSI_STORAGE_CLASS="${PROXMOX_CSI_STORAGE_CLASS:-local-zfs}"
CSI_STORAGE="${PROXMOX_CSI_STORAGE:-local-zfs}"
CSI_REGION="${PROXMOX_CSI_REGION:-lab}"
CSI_PROVIDER="${PROXMOX_CSI_PROVIDER:-proxmox}"
CSI_FSTYPE="${PROXMOX_CSI_FSTYPE:-ext4}"
CSI_SSD="${PROXMOX_CSI_SSD:-true}"
CSI_STORAGE_FORMAT="${PROXMOX_CSI_STORAGE_FORMAT:-qcow2}"
CSI_DISCARD="${PROXMOX_CSI_DISCARD:-on}"
CSI_DEFAULT_SC="${PROXMOX_CSI_DEFAULT_STORAGE_CLASS:-false}"

PROXMOX_URL="${PROXMOX_URL:-https://${PVE_HOST:-pve1.lab.home.arpa}:8006}"
PROXMOX_TOKEN="${PROXMOX_TOKEN:-}"
PROXMOX_SECRET="${PROXMOX_SECRET:-}"

CLUSTER_DIR="$root_dir/cluster"
KUBECONFIG_FILE="$CLUSTER_DIR/kubeconfig"
RENDERED_DIR="$CLUSTER_DIR/rendered"
VALUES_FILE="$RENDERED_DIR/proxmox-csi-values.yaml"

mode=install
case "${1:-}" in
  --uninstall) mode=uninstall ;;
  "") ;;
  -h|--help)
    cat <<EOF
Usage: $(basename "$0") [--uninstall]

Install the Proxmox CSI plugin and StorageClass '${CSI_STORAGE_CLASS}' backed by
Proxmox storage '${CSI_STORAGE}'. --uninstall removes the Helm release,
StorageClass and namespace (the Proxmox token is left alone).
EOF
    exit 0
    ;;
  *) echo "error: unknown argument: $1" >&2; exit 1 ;;
esac

for cmd in kubectl helm envsubst jq; do
  command -v "$cmd" >/dev/null 2>&1 || { echo "error: required command not found: $cmd" >&2; exit 1; }
done
[[ -f "$KUBECONFIG_FILE" ]] || { echo "error: missing $KUBECONFIG_FILE; run 'make talos-cluster' first" >&2; exit 1; }
export KUBECONFIG="$KUBECONFIG_FILE"

log() { printf '==> %s\n' "$*"; }

if [[ "$mode" == uninstall ]]; then
  log "uninstalling $CSI_RELEASE from namespace $CSI_NAMESPACE"
  helm uninstall "$CSI_RELEASE" --namespace "$CSI_NAMESPACE" --ignore-not-found >/dev/null 2>&1 || true
  kubectl delete storageclass "$CSI_STORAGE_CLASS" --ignore-not-found >/dev/null
  kubectl delete namespace "$CSI_NAMESPACE" --ignore-not-found >/dev/null
  echo "Proxmox CSI plugin removed (Proxmox user/token left in place)."
  exit 0
fi

[[ -n "$PROXMOX_TOKEN" && -n "$PROXMOX_SECRET" ]] ||
  { echo "error: PROXMOX_TOKEN / PROXMOX_SECRET missing in .env" >&2; exit 1; }

log "labelling nodes with topology.kubernetes.io/region=$CSI_REGION"
while read -r node; do
  [[ -n "$node" ]] || continue
  kubectl label node "$node" "topology.kubernetes.io/region=$CSI_REGION" --overwrite >/dev/null
done < <(kubectl get nodes -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}')

# When running on a CAPMOX cluster, also label each node's Proxmox zone from
# ProxmoxMachine.status.proxmoxNode (shared storage only needs the region, but
# the zone is useful for topology and local-storage classes).
if kubectl get crd proxmoxmachines.infrastructure.cluster.x-k8s.io >/dev/null 2>&1; then
  log "labelling CAPMOX node zones"
  while IFS=$'\t' read -r node pve_node; do
    [[ -n "$node" && -n "$pve_node" ]] || continue
    kubectl label node "$node" "topology.kubernetes.io/zone=$pve_node" --overwrite >/dev/null || true
  done < <(
    kubectl get machines -A -o json | jq -r '
      .items[] | select(.status.nodeRef.name != null) |
      [.metadata.namespace, .spec.infrastructureRef.name, .status.nodeRef.name] | @tsv
    ' | while IFS=$'\t' read -r ns infra node; do
      pve_node="$(kubectl -n "$ns" get proxmoxmachine "$infra" -o jsonpath='{.status.proxmoxNode}' 2>/dev/null || true)"
      [[ -n "$pve_node" ]] && printf '%s\t%s\n' "$node" "$pve_node"
    done
  )
fi

log "creating namespace $CSI_NAMESPACE"
kubectl create namespace "$CSI_NAMESPACE" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
kubectl label namespace "$CSI_NAMESPACE" pod-security.kubernetes.io/enforce=privileged --overwrite >/dev/null

mkdir -p "$RENDERED_DIR"
chmod 700 "$RENDERED_DIR"
umask 077
export PROXMOX_CSI_PROVIDER="$CSI_PROVIDER"
export PROXMOX_CSI_URL="${PROXMOX_URL%/}/api2/json"
export PROXMOX_CSI_REGION="$CSI_REGION"
export PROXMOX_CSI_STORAGE_CLASS="$CSI_STORAGE_CLASS"
export PROXMOX_CSI_STORAGE="$CSI_STORAGE"
export PROXMOX_CSI_FSTYPE="$CSI_FSTYPE"
export PROXMOX_CSI_SSD="$CSI_SSD"
export PROXMOX_CSI_STORAGE_FORMAT="$CSI_STORAGE_FORMAT"
export PROXMOX_CSI_DISCARD="$CSI_DISCARD"
export PROXMOX_CSI_DEFAULT_STORAGE_CLASS="$CSI_DEFAULT_SC"
envsubst <"$root_dir/config/proxmox-csi-values.yaml.tmpl" >"$VALUES_FILE"
chmod 600 "$VALUES_FILE"

log "installing Proxmox CSI plugin $CSI_VERSION (storage: $CSI_STORAGE)"
helm upgrade --install "$CSI_RELEASE" oci://ghcr.io/sergelogvinov/charts/proxmox-csi-plugin \
  --namespace "$CSI_NAMESPACE" \
  --version "$CSI_VERSION" \
  --values "$VALUES_FILE" \
  --wait --timeout 5m

log "CSI plugin installed"
kubectl -n "$CSI_NAMESPACE" get pods
kubectl get storageclass "$CSI_STORAGE_CLASS"
echo
echo "StorageClass '$CSI_STORAGE_CLASS' is ready (Proxmox storage: $CSI_STORAGE)."
echo "Try it with: make proxmox-csi-test"
