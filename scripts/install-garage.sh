#!/usr/bin/env bash
# Install Garage (S3-compatible object storage) and prepare GitLab buckets.
set -Eeuo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root_dir="$(cd "$script_dir/.." && pwd)"

# Let an explicitly passed GARAGE_NAMESPACE win over .env.
garage_namespace_override="${GARAGE_NAMESPACE:-}"

for env_file in "$root_dir/env.sample" "$root_dir/.env" "$root_dir/config/network.env"; do
  if [[ -f "$env_file" ]]; then
    set -a
    # shellcheck disable=SC1090
    . "$env_file"
    set +a
  fi
done

if [[ -n "$garage_namespace_override" ]]; then
  GARAGE_NAMESPACE="$garage_namespace_override"
fi
GARAGE_NAMESPACE="${GARAGE_NAMESPACE:-garage}"
GARAGE_CHART_VERSION="${GARAGE_CHART_VERSION:-0.10.9}"
WORKLOAD_STORAGE_CLASS="${WORKLOAD_STORAGE_CLASS:-cephfs}"
export WORKLOAD_STORAGE_CLASS
CLUSTER_DIR="$root_dir/cluster"
KUBECONFIG_FILE="$CLUSTER_DIR/kubeconfig"
RENDERED_DIR="$CLUSTER_DIR/rendered"
VALUES_FILE="$RENDERED_DIR/garage-values.yaml"

log() { printf '==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

for cmd in helm kubectl envsubst openssl; do
  command -v "$cmd" >/dev/null 2>&1 || die "required command not found: $cmd"
done

[[ -f "$KUBECONFIG_FILE" ]] || die "missing $KUBECONFIG_FILE; run 'make talos-cluster' first"
export KUBECONFIG="$KUBECONFIG_FILE"

if [[ "${1:-}" == "--uninstall" ]]; then
  log "uninstalling Garage from namespace $GARAGE_NAMESPACE"
  helm uninstall garage -n "$GARAGE_NAMESPACE" 2>/dev/null || true
  kubectl -n "$GARAGE_NAMESPACE" delete pvc --all --ignore-not-found=true >/dev/null 2>&1 || true
  kubectl delete namespace "$GARAGE_NAMESPACE" --ignore-not-found=true --wait=false >/dev/null
  cat <<EOF

Garage removed, including its keys and buckets.

Uninstall GitLab before Garage if GitLab is still using it.
EOF
  exit 0
fi

[[ $# -eq 0 ]] || die "unknown argument: $1"
kubectl get storageclass "$WORKLOAD_STORAGE_CLASS" >/dev/null 2>&1 ||
  die "StorageClass $WORKLOAD_STORAGE_CLASS not found; run 'make cephfs-csi' (or set WORKLOAD_STORAGE_CLASS)"


log "installing Garage $GARAGE_CHART_VERSION"
helm repo add garage https://garagehq.deuxfleurs.fr/_helm --force-update >/dev/null
helm repo update garage >/dev/null

kubectl create namespace "$GARAGE_NAMESPACE" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
if ! kubectl -n "$GARAGE_NAMESPACE" get secret/garage-admin-token >/dev/null 2>&1; then
  log "generating Garage admin token"
  admin_token="$(openssl rand -base64 32)"
  kubectl -n "$GARAGE_NAMESPACE" create secret generic garage-admin-token \
    --from-literal=admin-token="$admin_token" \
    --dry-run=client -o yaml | kubectl apply -f - >/dev/null
fi

helm upgrade --install garage garage/garage \
  --namespace "$GARAGE_NAMESPACE" \
  --version "$GARAGE_CHART_VERSION" \
  --values "$root_dir/config/garage-values.yaml" \
  --set persistence.meta.storageClass="$WORKLOAD_STORAGE_CLASS" \
  --set persistence.data.storageClass="$WORKLOAD_STORAGE_CLASS" \
  --wait --timeout 10m

for _ in $(seq 1 60); do
  ready="$(kubectl -n "$GARAGE_NAMESPACE" get pod garage-0 \
    -o jsonpath='{.status.containerStatuses[?(@.name=="garage")].ready}' 2>/dev/null || true)"
  [[ "$ready" == "true" ]] && break
  sleep 2
done
[[ "$ready" == "true" ]] || die "Garage pod did not become ready"

sed "s/\${GARAGE_NAMESPACE}/${GARAGE_NAMESPACE}/g" \
  "$root_dir/config/garage-admin-ingress.yaml" | kubectl apply -f - >/dev/null

log "waiting for Garage TLS certificates"
for cert in garage-s3-tls garage-admin-tls; do
  for _ in $(seq 1 90); do
    kubectl -n "$GARAGE_NAMESPACE" get certificate/"$cert" >/dev/null 2>&1 && break
    sleep 2
  done
  kubectl -n "$GARAGE_NAMESPACE" wait --for=condition=Ready certificate/"$cert" --timeout=300s >/dev/null
done

garage() {
  kubectl -n "$GARAGE_NAMESPACE" exec garage-0 -c garage -- /garage "$@"
}

if kubectl -n "$GARAGE_NAMESPACE" get secret/garage-gitlab-credentials >/dev/null 2>&1; then
  log "using existing Garage credentials"
  access_key="$(kubectl -n "$GARAGE_NAMESPACE" get secret/garage-gitlab-credentials \
    -o jsonpath='{.data.access-key}' | base64 -d)"
  secret_key="$(kubectl -n "$GARAGE_NAMESPACE" get secret/garage-gitlab-credentials \
    -o jsonpath='{.data.secret-key}' | base64 -d)"
  key_name="$(kubectl -n "$GARAGE_NAMESPACE" get secret/garage-gitlab-credentials \
    -o jsonpath='{.data.key-name}' | base64 -d)"
else
  key_name="gitlab"
  key_output="$(garage key create "$key_name" 2>/dev/null || true)"
  access_key="$(sed 's/\x1b\[[0-9;]*m//g' <<<"$key_output" | sed -n 's/^Key ID: *//p' | head -1)"
  secret_key="$(sed 's/\x1b\[[0-9;]*m//g' <<<"$key_output" | sed -n 's/^Secret key: *//p' | head -1)"
  if [[ -z "$access_key" || -z "$secret_key" ]]; then
    key_name="gitlab-$(date +%s)"
    key_output="$(garage key create "$key_name" 2>/dev/null)"
    access_key="$(sed 's/\x1b\[[0-9;]*m//g' <<<"$key_output" | sed -n 's/^Key ID: *//p' | head -1)"
    secret_key="$(sed 's/\x1b\[[0-9;]*m//g' <<<"$key_output" | sed -n 's/^Secret key: *//p' | head -1)"
  fi
  [[ -n "$access_key" && -n "$secret_key" ]] || die "could not create Garage access key"

  kubectl -n "$GARAGE_NAMESPACE" create secret generic garage-gitlab-credentials \
    --from-literal=access-key="$access_key" \
    --from-literal=secret-key="$secret_key" \
    --from-literal=key-name="$key_name" \
    --dry-run=client -o yaml | kubectl apply -f - >/dev/null
fi

log "creating GitLab buckets"
for bucket in \
  registry \
  git-lfs \
  gitlab-artifacts \
  gitlab-uploads \
  gitlab-packages \
  gitlab-mr-diffs \
  gitlab-terraform-state \
  gitlab-ci-secure-files \
  gitlab-dependency-proxy \
  gitlab-backups \
  tmp; do
  garage bucket create "$bucket" >/dev/null 2>&1 || true
  garage bucket allow --read --write --owner "$bucket" --key "$key_name" >/dev/null 2>&1 || true
done

cat <<EOF

Garage is ready.

  S3 API:       https://garage.lab.home.arpa
  Admin UI:     https://garage-admin.lab.home.arpa
  S3 endpoint:  http://garage.${GARAGE_NAMESPACE}.svc.cluster.local:3900
  Region:       garage
  Access key:   stored in ${GARAGE_NAMESPACE}/garage-gitlab-credentials

Get the web admin token with:

  kubectl -n ${GARAGE_NAMESPACE} get secret garage-admin-token \\
    -o jsonpath='{.data.admin-token}' | base64 -d ; echo

Buckets:
  registry, git-lfs, gitlab-artifacts, gitlab-uploads, gitlab-packages,
  gitlab-mr-diffs, gitlab-terraform-state, gitlab-ci-secure-files,
  gitlab-dependency-proxy, gitlab-backups, tmp

Uninstall with:

  ./scripts/install-garage.sh --uninstall
EOF
