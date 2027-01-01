#!/usr/bin/env bash
# Install/remove ceph-csi CephFS driver and the default CephFS StorageClass.
set -Eeuo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root_dir="$(cd "$script_dir/.." && pwd)"
# shellcheck source=lib.sh
. "$script_dir/lib.sh"

for env_file in "$root_dir/env.sample" "$root_dir/.env" "$root_dir/config/network.env"; do
  if [[ -f "$env_file" ]]; then
    set -a
    # shellcheck disable=SC1090
    . "$env_file"
    set +a
  fi
done

CEPHFS_CSI_VERSION="${CEPHFS_CSI_VERSION:-3.18.2}"
CEPHFS_CSI_NAMESPACE="${CEPHFS_CSI_NAMESPACE:-ceph-csi}"
CEPHFS_STORAGE_CLASS="${CEPHFS_STORAGE_CLASS:-cephfs}"
CEPHFS_DEFAULT_STORAGE_CLASS="${CEPHFS_DEFAULT_STORAGE_CLASS:-true}"
CEPHFS_NAME="${CEPHFS_NAME:-cephfs}"
CEPHFS_SUBVOLUME_GROUP="${CEPHFS_SUBVOLUME_GROUP:-k8s-${TALOS_CLUSTER_NAME:-talos-test}}"
CEPHFS_MONITORS="${CEPHFS_MONITORS:-172.16.173.11:6789 172.16.173.12:6789 172.16.173.13:6789}"
CEPH_K8S_SECRET="${CEPH_K8S_SECRET:-cephfs-secret}"
CEPH_K8S_NAMESPACE="${CEPH_K8S_NAMESPACE:-default}"
CLUSTER_DIR="$root_dir/cluster"
KUBECONFIG_FILE="$CLUSTER_DIR/kubeconfig"
RENDERED_DIR="$CLUSTER_DIR/rendered"
VALUES_FILE="$RENDERED_DIR/cephfs-csi-values.yaml"

mode=install
case "${1:-}" in
  --uninstall|--remove) mode=uninstall ;;
  "") ;;
  -h|--help)
    cat <<EOF
Usage: $(basename "$0") [--uninstall]

Install ceph-csi CephFS driver $CEPHFS_CSI_VERSION in namespace
$CEPHFS_CSI_NAMESPACE and create StorageClass $CEPHFS_STORAGE_CLASS
(default=${CEPHFS_DEFAULT_STORAGE_CLASS}) using CephFS $CEPHFS_NAME.

Requires the CephX secret $CEPH_K8S_NAMESPACE/$CEPH_K8S_SECRET
(run 'make cephfs-token' first).

--uninstall removes the Helm release and StorageClass.
EOF
    exit 0
    ;;
  *) echo "error: unknown argument: $1" >&2; exit 1 ;;
esac

log() { printf '==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

for cmd in kubectl helm jq; do
  command -v "$cmd" >/dev/null 2>&1 || die "required command not found: $cmd"
done
[[ -f "$KUBECONFIG_FILE" ]] || die "missing $KUBECONFIG_FILE; run 'make talos-cluster' first"
export KUBECONFIG="$KUBECONFIG_FILE"

if [[ "$mode" == uninstall ]]; then
  log "removing StorageClass $CEPHFS_STORAGE_CLASS"
  kubectl delete storageclass "$CEPHFS_STORAGE_CLASS" --ignore-not-found >/dev/null
  if helm -n "$CEPHFS_CSI_NAMESPACE" status ceph-csi-cephfs >/dev/null 2>&1; then
    log "uninstalling ceph-csi CephFS from $CEPHFS_CSI_NAMESPACE"
    helm uninstall ceph-csi-cephfs -n "$CEPHFS_CSI_NAMESPACE" --wait --timeout 5m
  fi
  kubectl delete namespace "$CEPHFS_CSI_NAMESPACE" --ignore-not-found --wait=true >/dev/null
  echo "ceph-csi CephFS removed (CephX user/Secret left; use 'make cephfs-token DELETE=1')."
  exit 0
fi

kubectl -n "$CEPH_K8S_NAMESPACE" get secret "$CEPH_K8S_SECRET" >/dev/null 2>&1 ||
  die "Secret $CEPH_K8S_NAMESPACE/$CEPH_K8S_SECRET not found; run 'make cephfs-token' first"

cluster_id="${CEPHFS_CLUSTER_ID:-}"
if [[ -z "$cluster_id" ]]; then
  cluster_id="$(pve_ssh "ceph fsid" 2>/dev/null | tr -d '\r\n' || true)"
fi
[[ -n "$cluster_id" ]] ||
  die "could not determine Ceph FSID via 'ceph fsid' on ${PVE_HOST}; set CEPHFS_CLUSTER_ID in .env"

# Dynamic provisioning creates subvolumes in this group; make sure it exists.
if pve_ssh "ceph -s >/dev/null 2>&1"; then
  if ! pve_ssh "ceph fs subvolumegroup ls $(printf '%q' "$CEPHFS_NAME") 2>/dev/null" |
    jq -e --arg g "$CEPHFS_SUBVOLUME_GROUP" '.[]? | select(.name == $g)' >/dev/null; then
    log "creating CephFS subvolume group $CEPHFS_SUBVOLUME_GROUP on $CEPHFS_NAME"
    pve_ssh "ceph fs subvolumegroup create $(printf '%q' "$CEPHFS_NAME") $(printf '%q' "$CEPHFS_SUBVOLUME_GROUP")" >/dev/null 2>&1 || true
  fi
fi

mkdir -p "$RENDERED_DIR"
umask 077
{
  echo "csiConfig:"
  echo "  - clusterID: \"${cluster_id}\""
  echo "    monitors:"
  for mon in $CEPHFS_MONITORS; do
    echo "      - \"${mon}\""
  done
  echo "    cephFS:"
  echo "      subvolumeGroup: \"${CEPHFS_SUBVOLUME_GROUP}\""
} >"$VALUES_FILE"

log "installing ceph-csi CephFS $CEPHFS_CSI_VERSION in $CEPHFS_CSI_NAMESPACE"
kubectl create namespace "$CEPHFS_CSI_NAMESPACE" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
kubectl label namespace "$CEPHFS_CSI_NAMESPACE" \
  pod-security.kubernetes.io/enforce=privileged --overwrite >/dev/null
helm repo add ceph-csi https://ceph.github.io/csi-charts --force-update >/dev/null
helm repo update ceph-csi >/dev/null
helm upgrade --install ceph-csi-cephfs ceph-csi/ceph-csi-cephfs \
  --namespace "$CEPHFS_CSI_NAMESPACE" \
  --version "$CEPHFS_CSI_VERSION" \
  --values "$VALUES_FILE" \
  --wait --timeout 10m

log "creating StorageClass $CEPHFS_STORAGE_CLASS (default=${CEPHFS_DEFAULT_STORAGE_CLASS})"
kubectl apply -f - >/dev/null <<EOF
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: ${CEPHFS_STORAGE_CLASS}
  annotations:
    storageclass.kubernetes.io/is-default-class: "${CEPHFS_DEFAULT_STORAGE_CLASS}"
provisioner: cephfs.csi.ceph.com
allowVolumeExpansion: true
reclaimPolicy: Delete
volumeBindingMode: Immediate
parameters:
  clusterID: "${cluster_id}"
  fsName: "${CEPHFS_NAME}"
  csi.storage.k8s.io/provisioner-secret-name: ${CEPH_K8S_SECRET}
  csi.storage.k8s.io/provisioner-secret-namespace: ${CEPH_K8S_NAMESPACE}
  csi.storage.k8s.io/controller-expand-secret-name: ${CEPH_K8S_SECRET}
  csi.storage.k8s.io/controller-expand-secret-namespace: ${CEPH_K8S_NAMESPACE}
  csi.storage.k8s.io/controller-publish-secret-name: ${CEPH_K8S_SECRET}
  csi.storage.k8s.io/controller-publish-secret-namespace: ${CEPH_K8S_NAMESPACE}
  csi.storage.k8s.io/node-stage-secret-name: ${CEPH_K8S_SECRET}
  csi.storage.k8s.io/node-stage-secret-namespace: ${CEPH_K8S_NAMESPACE}
EOF

kubectl -n "$CEPHFS_CSI_NAMESPACE" get pods
kubectl get storageclass "$CEPHFS_STORAGE_CLASS"
echo
echo "ceph-csi CephFS ready. StorageClass: $CEPHFS_STORAGE_CLASS"
