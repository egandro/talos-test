#!/usr/bin/env bash
# Install Valkey for GitLab (external cache / background jobs).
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

VALKEY_NAMESPACE="${VALKEY_NAMESPACE:-valkey}"
VALKEY_CHART_VERSION="${VALKEY_CHART_VERSION:-7.0.2}"
VALKEY_PASSWORD="${VALKEY_PASSWORD:-gitlab-valkey-changeme}"
WORKLOAD_STORAGE_CLASS="${WORKLOAD_STORAGE_CLASS:-cephfs}"
export WORKLOAD_STORAGE_CLASS
CLUSTER_DIR="$root_dir/cluster"
KUBECONFIG_FILE="$CLUSTER_DIR/kubeconfig"
RENDERED_DIR="$CLUSTER_DIR/rendered"
VALUES_FILE="$RENDERED_DIR/valkey-values.yaml"

log() { printf '==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

for cmd in helm kubectl; do
  command -v "$cmd" >/dev/null 2>&1 || die "required command not found: $cmd"
done

[[ -f "$KUBECONFIG_FILE" ]] || die "missing $KUBECONFIG_FILE; run 'make talos-cluster' first"
export KUBECONFIG="$KUBECONFIG_FILE"

if [[ "${1:-}" == "--uninstall" ]]; then
  log "uninstalling Valkey from namespace $VALKEY_NAMESPACE"
  helm uninstall valkey -n "$VALKEY_NAMESPACE" 2>/dev/null || true
  kubectl -n "$VALKEY_NAMESPACE" delete pvc/data-valkey-primary-0 pvc/valkey-data-valkey-primary-0 --ignore-not-found=true >/dev/null
  kubectl -n "$VALKEY_NAMESPACE" delete secret/valkey-auth --ignore-not-found=true >/dev/null
  cat <<EOF

Valkey removed. PostgreSQL in namespace ${POSTGRES_NAMESPACE:-postgresql} is untouched.
EOF
  exit 0
fi

[[ $# -eq 0 ]] || die "unknown argument: $1"
kubectl get storageclass "$WORKLOAD_STORAGE_CLASS" >/dev/null 2>&1 ||
  die "StorageClass $WORKLOAD_STORAGE_CLASS not found; run 'make cephfs-csi' (or set WORKLOAD_STORAGE_CLASS)"


kubectl create namespace "$VALKEY_NAMESPACE" --dry-run=client -o yaml | kubectl apply -f - >/dev/null

if kubectl -n "$VALKEY_NAMESPACE" get secret/valkey-auth >/dev/null 2>&1; then
  log "using existing Valkey credentials secret"
else
  log "creating Valkey credentials secret"
  kubectl -n "$VALKEY_NAMESPACE" create secret generic valkey-auth \
    --from-literal=valkey-password="$VALKEY_PASSWORD" \
    --dry-run=client -o yaml | kubectl apply -f - >/dev/null
fi

log "installing Valkey $VALKEY_CHART_VERSION"
helm repo add bitnami https://charts.bitnami.com/bitnami --force-update >/dev/null
helm repo update bitnami >/dev/null
helm upgrade --install valkey bitnami/valkey \
  --namespace "$VALKEY_NAMESPACE" \
  --version "$VALKEY_CHART_VERSION" \
  --values "$root_dir/config/valkey-values.yaml" \
  --set master.persistence.storageClass="$WORKLOAD_STORAGE_CLASS" \
  --wait --timeout 10m

cat <<EOF

Valkey is ready.

  Internal: valkey-primary.${VALKEY_NAMESPACE}.svc.cluster.local:6379
  External: valkey.lab.home.arpa:6379
  Secret:   ${VALKEY_NAMESPACE}/valkey-auth (key: valkey-password)

Uninstall with:

  ./scripts/install-valkey.sh --uninstall
EOF
