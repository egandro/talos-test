#!/usr/bin/env bash
# Install Artifact Keeper (https://github.com/artifact-keeper/artifact-keeper) with its
# Helm chart (artifact-keeper-iac), behind office-ingress with a step-ca certificate,
# using a database in the lab PostgreSQL (make postgresql).
#
#   install-artifact-keeper.sh              install / update (idempotent)
#   install-artifact-keeper.sh --uninstall  remove Artifact Keeper and all its data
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

AK_NAMESPACE="${AK_NAMESPACE:-artifact-keeper}"
AK_CHART_VERSION="${AK_CHART_VERSION:-1.9.55}"
AK_HOST="${AK_HOST:-artifacts.${LAB_DOMAIN:-lab.home.arpa}}"
AK_ADMIN_PASSWORD="${AK_ADMIN_PASSWORD:-LabArtifactKeeper2026!}"
AK_ADMIN_SECRET="${AK_ADMIN_SECRET:-ak-admin-credentials}"
AK_STORAGE_SIZE="${AK_STORAGE_SIZE:-10Gi}"
WORKLOAD_STORAGE_CLASS="${WORKLOAD_STORAGE_CLASS:-cephfs}"
AK_OPENSEARCH="${AK_OPENSEARCH:-false}"
AK_SCANNING="${AK_SCANNING:-false}"
AK_SERVICEMONITOR="${AK_SERVICEMONITOR:-true}"
# Database: an "artifact_keeper" database and role in the lab PostgreSQL (make postgresql).
AK_DB_NAMESPACE="${AK_DB_NAMESPACE:-${POSTGRES_NAMESPACE:-postgresql}}"
AK_DB_NAME="${AK_DB_NAME:-artifact_keeper}"
AK_DB_USER="${AK_DB_USER:-artifact_keeper}"
NGINX_IP="${OFFICE_INGRESS_IP:?set OFFICE_INGRESS_IP in config/network.env}"
RELEASE=artifact-keeper
export AK_NAMESPACE AK_HOST AK_ADMIN_SECRET AK_STORAGE_SIZE AK_OPENSEARCH AK_SCANNING WORKLOAD_STORAGE_CLASS \
  AK_SERVICEMONITOR AK_DB_NAMESPACE AK_DB_NAME AK_DB_USER

CLUSTER_DIR="$root_dir/cluster"
KUBECONFIG_FILE="$CLUSTER_DIR/kubeconfig"
RENDERED_DIR="$CLUSTER_DIR/rendered"

log() { printf '==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

for cmd in helm kubectl openssl; do
  command -v "$cmd" >/dev/null 2>&1 || die "required command not found: $cmd"
done
[[ -f "$KUBECONFIG_FILE" ]] || die "missing $KUBECONFIG_FILE; run 'make talos-cluster' first"
export KUBECONFIG="$KUBECONFIG_FILE"

# Run psql as the PostgreSQL superuser inside the PostgreSQL pod (password via env, not argv).
psql_admin() { # sql
  local admin_pw
  admin_pw="$(kubectl -n "$AK_DB_NAMESPACE" get secret/postgresql-auth -o jsonpath='{.data.postgres-password}' | base64 -d)"
  kubectl -n "$AK_DB_NAMESPACE" exec -i postgresql-0 -c postgresql -- \
    env PGPASSWORD="$admin_pw" psql -h 127.0.0.1 -U postgres -v ON_ERROR_STOP=1 -Atq "$@"
}

if [[ "${1:-}" == "--uninstall" ]]; then
  log "removing Artifact Keeper from namespace $AK_NAMESPACE"
  helm uninstall "$RELEASE" -n "$AK_NAMESPACE" 2>/dev/null || true
  kubectl -n "$AK_NAMESPACE" delete pvc --all --ignore-not-found=true >/dev/null 2>&1 || true
  kubectl delete namespace "$AK_NAMESPACE" --ignore-not-found=true --wait=false >/dev/null
  # Drop the database and role too (needs the lab PostgreSQL; skipped if it is gone).
  if kubectl -n "$AK_DB_NAMESPACE" get pod/postgresql-0 >/dev/null 2>&1; then
    psql_admin -c "DROP DATABASE IF EXISTS \"${AK_DB_NAME}\" WITH (FORCE); DROP ROLE IF EXISTS \"${AK_DB_USER}\";" >/dev/null 2>&1 ||
      echo "warning: could not drop database $AK_DB_NAME / role $AK_DB_USER" >&2
  fi
  echo "Artifact Keeper removed, including its database and artifacts."
  exit 0
fi
[[ $# -eq 0 ]] || die "unknown argument: $1"

kubectl get storageclass "$WORKLOAD_STORAGE_CLASS" >/dev/null 2>&1 ||
  die "StorageClass $WORKLOAD_STORAGE_CLASS not found; run 'make cephfs-csi' (or set WORKLOAD_STORAGE_CLASS)"
kubectl get clusterissuer/step-ca-acme >/dev/null 2>&1 ||
  die "ClusterIssuer step-ca-acme not found; run 'make cert-manager' first"
kubectl -n "$AK_DB_NAMESPACE" get pod/postgresql-0 >/dev/null 2>&1 ||
  die "PostgreSQL not found in $AK_DB_NAMESPACE; run 'make postgresql' first"
kubectl get namespace office-ingress >/dev/null 2>&1 ||
  die "office-ingress not found; run 'make talos-ingress-nodes' and 'make ingress' first"
getent hosts "$AK_HOST" >/dev/null 2>&1 ||
  echo "warning: $AK_HOST does not resolve here; add '$NGINX_IP $AK_HOST' to /etc/hosts and the Technitium records (step-ca needs it for the ACME challenge)" >&2

kubectl create namespace "$AK_NAMESPACE" --dry-run=client -o yaml | kubectl apply -f - >/dev/null

# Database and role. The password is generated once and kept in the artifact-keeper-db
# secret (read back on re-runs), or set AK_DB_PASSWORD.
if kubectl -n "$AK_NAMESPACE" get secret/artifact-keeper-db >/dev/null 2>&1; then
  db_password="$(kubectl -n "$AK_NAMESPACE" get secret/artifact-keeper-db -o jsonpath='{.data.password}' | base64 -d)"
else
  db_password="${AK_DB_PASSWORD:-$(openssl rand -hex 24)}"
fi
log "preparing database $AK_DB_NAME in $AK_DB_NAMESPACE/postgresql"
psql_admin <<SQL
DO \$\$ BEGIN
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = '${AK_DB_USER}') THEN
    CREATE ROLE "${AK_DB_USER}" LOGIN;
  END IF;
END \$\$;
ALTER ROLE "${AK_DB_USER}" PASSWORD '${db_password}';
SELECT 'CREATE DATABASE "${AK_DB_NAME}" OWNER "${AK_DB_USER}"'
  WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = '${AK_DB_NAME}')\gexec
SQL
kubectl -n "$AK_NAMESPACE" create secret generic artifact-keeper-db \
  --from-literal=password="$db_password" \
  --dry-run=client -o yaml | kubectl apply -f - >/dev/null

log "creating admin password secret"
kubectl -n "$AK_NAMESPACE" create secret generic "$AK_ADMIN_SECRET" \
  --from-literal=ADMIN_PASSWORD="$AK_ADMIN_PASSWORD" \
  --dry-run=client -o yaml | kubectl apply -f - >/dev/null

log "installing artifact-keeper chart $AK_CHART_VERSION (https://$AK_HOST)"
helm repo add artifact-keeper https://artifact-keeper.github.io/artifact-keeper-iac/ --force-update >/dev/null
helm repo update artifact-keeper >/dev/null

# The chart generates the JWT secret on first install and keeps it on upgrades.
helm upgrade --install "$RELEASE" artifact-keeper/artifact-keeper \
  --namespace "$AK_NAMESPACE" \
  --version "$AK_CHART_VERSION" \
  -f "$root_dir/config/artifact-keeper-values.yaml" \
  --set-string externalDatabase.host="postgresql.${AK_DB_NAMESPACE}.svc.cluster.local" \
  --set-string externalDatabase.password="$db_password" \
  --set backend.persistence.storageClass="$WORKLOAD_STORAGE_CLASS" \
  --wait --timeout 15m

log "waiting for the TLS certificate"
for _ in $(seq 1 60); do
  kubectl -n "$AK_NAMESPACE" get certificate/artifact-keeper-tls >/dev/null 2>&1 && break
  sleep 2
done
kubectl -n "$AK_NAMESPACE" wait --for=condition=Ready certificate/artifact-keeper-tls --timeout=300s >/dev/null 2>&1 ||
  echo "warning: certificate artifact-keeper-tls is not Ready; check the ingress annotations and that $AK_HOST resolves" >&2

cat <<EOM

Artifact Keeper is installed.

  Web UI:     https://${AK_HOST}/
  API:        https://${AK_HOST}/api/v1/
  Health:     https://${AK_HOST}/health
  User:       admin / \$AK_ADMIN_PASSWORD
  CLI:        ak auth login https://${AK_HOST}
  Docs:       docs/artifact-keeper.md
EOM
