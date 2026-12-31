#!/usr/bin/env bash
# Create/update the CephX user and key for ceph-csi (Kubernetes CephFS driver)
# and apply the resulting Secret to the workload cluster.
set -Eeuo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "$script_dir/lib.sh"

rotate=false
delete=false
while (($#)); do
  case "$1" in
    --rotate) rotate=true; shift ;;
    --delete|--remove) delete=true; shift ;;
    -h|--help)
      cat <<EOF
Usage: $(basename "$0") [--rotate|--delete]

Create/update CephX user ${CEPH_K8S_USER:-kubernetes} on CephFS
${CEPHFS_NAME:-cephfs} (path ${CEPH_K8S_PATH:-/}) via SSH to the Proxmox node,
and apply the Kubernetes Secret ${CEPH_K8S_SECRET:-cephfs-secret} in namespace
${CEPH_K8S_NAMESPACE:-default} using cluster/kubeconfig.

  --rotate   delete and recreate the CephX key before applying the Secret
  --delete   remove the CephX user and the Kubernetes Secret
EOF
      exit 0
      ;;
    *) die "unknown option: $1 (try --help)" ;;
  esac
done

CEPHFS_NAME="${CEPHFS_NAME:-cephfs}"
CEPH_K8S_USER="${CEPH_K8S_USER:-kubernetes}"
CEPH_K8S_PATH="${CEPH_K8S_PATH:-/}"
CEPH_K8S_SECRET="${CEPH_K8S_SECRET:-cephfs-secret}"
CEPH_K8S_NAMESPACE="${CEPH_K8S_NAMESPACE:-default}"
CLUSTER_DIR="$ROOT_DIR/cluster"
KUBECONFIG_FILE="$CLUSTER_DIR/kubeconfig"
RENDERED_DIR="$CLUSTER_DIR/rendered"

for cmd in kubectl jq base64; do
  command -v "$cmd" >/dev/null 2>&1 || die "required command not found: $cmd"
done
[[ -f "$KUBECONFIG_FILE" ]] || die "missing $KUBECONFIG_FILE; run 'make talos-cluster' first"
export KUBECONFIG="$KUBECONFIG_FILE"

q_user="client.${CEPH_K8S_USER}"
q_fs="$(printf '%q' "$CEPHFS_NAME")"
q_client="$(printf '%q' "$q_user")"
q_path="$(printf '%q' "$CEPH_K8S_PATH")"

pve_ssh "ceph -s >/dev/null 2>&1" || die "Ceph is not reachable on ${PVE_HOST}"

if $delete; then
  log "removing CephX user $q_user"
  pve_ssh "ceph auth del $q_client" >/dev/null 2>&1 || true
  log "removing Kubernetes Secret $CEPH_K8S_NAMESPACE/$CEPH_K8S_SECRET"
  kubectl -n "$CEPH_K8S_NAMESPACE" delete secret "$CEPH_K8S_SECRET" --ignore-not-found >/dev/null
  rm -f "$RENDERED_DIR/cephfs-secret.yaml"
  echo "CephFS CephX user and Secret removed."
  exit 0
fi

pve_ssh "ceph fs ls 2>/dev/null | grep -qE '^name: ${CEPHFS_NAME},'" ||
  die "CephFS '$CEPHFS_NAME' not found (create it in proxmox-docker-testing first)"

if $rotate; then
  log "rotating CephX key for $q_user"
  pve_ssh "ceph auth del $q_client" >/dev/null 2>&1 || true
fi

log "authorizing $q_user on CephFS $CEPHFS_NAME path $CEPH_K8S_PATH"
if ! authorize_out="$(pve_ssh "ceph fs authorize $q_fs $q_client $q_path rw 2>&1")"; then
  printf '%s\n' "$authorize_out" >&2
  die "ceph fs authorize failed"
fi
# ceph-csi subvolume operations also need mgr rw and metadata pool access.
pve_ssh "ceph auth caps $q_client mon 'allow r' mgr 'allow rw' mds 'allow rw fsname=$CEPHFS_NAME' osd 'allow rw tag cephfs metadata=$CEPHFS_NAME, allow rw tag cephfs data=$CEPHFS_NAME'" >/dev/null ||
  die "ceph auth caps failed for $q_user"
key="$(pve_ssh "ceph auth get-key $q_client" | tr -d '\r\n')"
[[ -n "$key" ]] || die "ceph auth get-key returned no key for $q_user"

b64() { printf '%s' "$1" | base64 | tr -d '\n'; }
mkdir -p "$RENDERED_DIR"
chmod 700 "$RENDERED_DIR" 2>/dev/null || true
umask 077
cat >"$RENDERED_DIR/cephfs-secret.yaml" <<EOF
apiVersion: v1
kind: Secret
metadata:
  name: ${CEPH_K8S_SECRET}
  namespace: ${CEPH_K8S_NAMESPACE}
type: Opaque
data:
  adminID: $(b64 "$CEPH_K8S_USER")
  adminKey: $(b64 "$key")
  userID: $(b64 "$CEPH_K8S_USER")
  userKey: $(b64 "$key")
EOF
chmod 600 "$RENDERED_DIR/cephfs-secret.yaml"

log "applying Kubernetes Secret $CEPH_K8S_NAMESPACE/$CEPH_K8S_SECRET"
kubectl apply -f "$RENDERED_DIR/cephfs-secret.yaml" >/dev/null

cat <<EOF

CephFS ceph-csi credentials ready.
  CephX user:  ${q_user}
  CephFS:      ${CEPHFS_NAME} (path ${CEPH_K8S_PATH})
  Secret:      ${CEPH_K8S_NAMESPACE}/${CEPH_K8S_SECRET}
  Rendered:    ${RENDERED_DIR}/cephfs-secret.yaml
EOF
