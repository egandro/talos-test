#!/usr/bin/env bash
# Install PostgreSQL for GitLab (external database).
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

DEPLOY_NAMESPACE="${GITLAB_DEPS_NAMESPACE:-gitlab-deps}"
POSTGRES_CHART_VERSION="${POSTGRES_CHART_VERSION:-16.7.27}"
POSTGRES_PASSWORD="${POSTGRES_PASSWORD:-gitlab-postgres-changeme}"
POSTGRES_ADMIN_PASSWORD="${POSTGRES_ADMIN_PASSWORD:-postgres-admin-changeme}"
POSTGRES_USER="${POSTGRES_USER:-gitlab}"
POSTGRES_DATABASE="${POSTGRES_DATABASE:-gitlabhq_production}"
WORKLOAD_STORAGE_CLASS="${WORKLOAD_STORAGE_CLASS:-cephfs}"
export WORKLOAD_STORAGE_CLASS
CLUSTER_DIR="$root_dir/cluster"
KUBECONFIG_FILE="$CLUSTER_DIR/kubeconfig"
RENDERED_DIR="$CLUSTER_DIR/rendered"
VALUES_FILE="$RENDERED_DIR/postgresql-values.yaml"

log() { printf '==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

for cmd in helm kubectl; do
  command -v "$cmd" >/dev/null 2>&1 || die "required command not found: $cmd"
done

[[ -f "$KUBECONFIG_FILE" ]] || die "missing $KUBECONFIG_FILE; run 'make cluster' first"
export KUBECONFIG="$KUBECONFIG_FILE"

if [[ "${1:-}" == "--uninstall" ]]; then
  log "uninstalling PostgreSQL from namespace $DEPLOY_NAMESPACE"
  helm uninstall postgresql -n "$DEPLOY_NAMESPACE" 2>/dev/null || true
  kubectl -n "$DEPLOY_NAMESPACE" delete pvc/data-postgresql-0 --ignore-not-found=true >/dev/null
  kubectl -n "$DEPLOY_NAMESPACE" delete secret/postgresql-auth --ignore-not-found=true >/dev/null
  cat <<EOF

PostgreSQL removed. Valkey in the same namespace is untouched.
EOF
  exit 0
fi

[[ $# -eq 0 ]] || die "unknown argument: $1"
kubectl get storageclass "$WORKLOAD_STORAGE_CLASS" >/dev/null 2>&1 ||
  die "StorageClass $WORKLOAD_STORAGE_CLASS not found; run 'make cephfs-csi' (or set WORKLOAD_STORAGE_CLASS)"


kubectl create namespace "$DEPLOY_NAMESPACE" --dry-run=client -o yaml | kubectl apply -f - >/dev/null

if kubectl -n "$DEPLOY_NAMESPACE" get secret/postgresql-auth >/dev/null 2>&1; then
  log "using existing PostgreSQL credentials secret"
else
  log "creating PostgreSQL credentials secret"
  kubectl -n "$DEPLOY_NAMESPACE" create secret generic postgresql-auth \
    --from-literal=postgres-password="$POSTGRES_ADMIN_PASSWORD" \
    --from-literal=password="$POSTGRES_PASSWORD" \
    --dry-run=client -o yaml | kubectl apply -f - >/dev/null
fi

log "installing PostgreSQL $POSTGRES_CHART_VERSION"
helm repo add bitnami https://charts.bitnami.com/bitnami --force-update >/dev/null
helm repo update bitnami >/dev/null
helm upgrade --install postgresql bitnami/postgresql \
  --namespace "$DEPLOY_NAMESPACE" \
  --version "$POSTGRES_CHART_VERSION" \
  --values "$root_dir/config/postgresql-values.yaml" \
  --set primary.persistence.storageClass="$WORKLOAD_STORAGE_CLASS" \
  --wait --timeout 15m

admin_password="$(kubectl -n "$DEPLOY_NAMESPACE" get secret/postgresql-auth \
  -o jsonpath='{.data.postgres-password}' | base64 -d)"

log "ensuring GitLab extensions exist"
kubectl -n "$DEPLOY_NAMESPACE" exec postgresql-0 -- \
  env PGPASSWORD="$admin_password" psql -U postgres -d "$POSTGRES_DATABASE" -v ON_ERROR_STOP=1 -c \
  'CREATE EXTENSION IF NOT EXISTS amcheck; CREATE EXTENSION IF NOT EXISTS btree_gist; CREATE EXTENSION IF NOT EXISTS pg_trgm;' >/dev/null

cat <<EOF

PostgreSQL is ready.

  Internal: postgresql.${DEPLOY_NAMESPACE}.svc.cluster.local:5432
  External: postgres.lab.home.arpa:5432
  Database: ${POSTGRES_DATABASE}
  User:     ${POSTGRES_USER}
  Secret:   ${DEPLOY_NAMESPACE}/postgresql-auth (key: password)

Uninstall with:

  ./scripts/install-postgresql.sh --uninstall
EOF
