#!/usr/bin/env bash
# Install GitLab CE via Helm with external PostgreSQL, Valkey and Garage.
set -Eeuo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root_dir="$(cd "$script_dir/.." && pwd)"

# A value passed by the caller (make cluster-use-gitlab-registry) wins over the env files.
registry_flag_from_caller="${GITLAB_REGISTRY_ENABLED:-}"

for env_file in "$root_dir/env.sample" "$root_dir/.env" "$root_dir/config/network.env"; do
  if [[ -f "$env_file" ]]; then
    set -a
    # shellcheck disable=SC1090
    . "$env_file"
    set +a
  fi
done

[[ -z "$registry_flag_from_caller" ]] || GITLAB_REGISTRY_ENABLED="$registry_flag_from_caller"

GITLAB_NAMESPACE="${GITLAB_NAMESPACE:-gitlab}"
POSTGRES_NAMESPACE="${POSTGRES_NAMESPACE:-postgresql}"
VALKEY_NAMESPACE="${VALKEY_NAMESPACE:-valkey}"
GARAGE_NAMESPACE="${GARAGE_NAMESPACE:-garage}"
GITLAB_CHART_VERSION="${GITLAB_CHART_VERSION:-10.7.0}"
GITLAB_ROOT_PASSWORD="${GITLAB_ROOT_PASSWORD:-LabGit2026!}"
WORKLOAD_STORAGE_CLASS="${WORKLOAD_STORAGE_CLASS:-cephfs}"
export WORKLOAD_STORAGE_CLASS
GITLAB_SSH_PORT="${GITLAB_SSH_PORT:-10222}"
GITLAB_HOST="${GITLAB_HOST:-gitlab.${LAB_DOMAIN:-lab.home.arpa}}"
REGISTRY_HOST="${REGISTRY_HOST:-registry.${LAB_DOMAIN:-lab.home.arpa}}"
NGINX_IP="${OFFICE_INGRESS_IP:?set OFFICE_INGRESS_IP in config/network.env}"
STEPCA_URL="${STEPCA_URL:?set STEPCA_URL in config/network.env}"
VMBR1_DNSMASQ_IP="${VMBR1_DNSMASQ_IP:?set VMBR1_DNSMASQ_IP in config/network.env}"

CLUSTER_DIR="$root_dir/cluster"
KUBECONFIG_FILE="$CLUSTER_DIR/kubeconfig"
RENDERED_DIR="$CLUSTER_DIR/rendered"
VALUES_FILE="$RENDERED_DIR/gitlab-values.yaml"
ROOT_CERT="$RENDERED_DIR/step-ca-roots.pem"
GITLAB_DASHBOARD_FILE="$root_dir/config/grafana-dashboards/gitlab.json"

log() { printf '==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

for cmd in helm kubectl curl; do
  command -v "$cmd" >/dev/null 2>&1 || die "required command not found: $cmd"
done

[[ -f "$KUBECONFIG_FILE" ]] || die "missing $KUBECONFIG_FILE; run 'make talos-cluster' first"
export KUBECONFIG="$KUBECONFIG_FILE"

# Usage: install-gitlab.sh [--uninstall]
if [[ "${1:-}" == "--uninstall" ]]; then
  log "uninstalling GitLab from namespace $GITLAB_NAMESPACE"
  helm uninstall gitlab -n "$GITLAB_NAMESPACE" 2>/dev/null || true

  if kubectl get namespace "$GITLAB_NAMESPACE" >/dev/null 2>&1; then
    kubectl -n "$GITLAB_NAMESPACE" delete pvc --all --ignore-not-found=true >/dev/null 2>&1 || true
    kubectl delete namespace "$GITLAB_NAMESPACE" --ignore-not-found=true --wait=false >/dev/null
  fi

  cat <<EOF

GitLab removed. PostgreSQL, Valkey, Garage and the monitoring stack were left
untouched.

If you reinstall GitLab, run this script again; it recreates the object
storage secrets from ${GARAGE_NAMESPACE}/garage-gitlab-credentials.
EOF
  exit 0
fi

[[ $# -eq 0 ]] || die "unknown argument: $1"

kubectl get clusterissuer/step-ca-acme >/dev/null 2>&1 ||
  die "ClusterIssuer step-ca-acme not found; run 'make cert-manager' first"
kubectl -n office-ingress get service/office-ingress-controller >/dev/null 2>&1 ||
  die "office-ingress not found; run 'make talos-ingress-nodes' and 'make ingress' first"
kubectl get storageclass "$WORKLOAD_STORAGE_CLASS" >/dev/null 2>&1 ||
  die "StorageClass $WORKLOAD_STORAGE_CLASS not found; run 'make cephfs-csi' (or set WORKLOAD_STORAGE_CLASS)"

kubectl -n "$POSTGRES_NAMESPACE" get secret/postgresql-auth >/dev/null 2>&1 ||
  die "PostgreSQL secret not found; run 'make postgresql' first"
kubectl -n "$VALKEY_NAMESPACE" get secret/valkey-auth >/dev/null 2>&1 ||
  die "Valkey secret not found; run 'make valkey' first"
kubectl -n "$GARAGE_NAMESPACE" get secret/garage-gitlab-credentials >/dev/null 2>&1 ||
  die "Garage credentials not found; run 'make garage' first"

if (( ${#GITLAB_ROOT_PASSWORD} < 8 )) || [[ "${GITLAB_ROOT_PASSWORD,,}" == *root* ]]; then
  die "GitLab rejects the requested root password: it must be at least 8 characters and must not contain the username 'root'. Set GITLAB_ROOT_PASSWORD to a valid value, for example: openssl rand -base64 24"
fi

postgres_password="$(kubectl -n "$POSTGRES_NAMESPACE" get secret/postgresql-auth \
  -o jsonpath='{.data.password}' | base64 -d)"
valkey_password="$(kubectl -n "$VALKEY_NAMESPACE" get secret/valkey-auth \
  -o jsonpath='{.data.valkey-password}' | base64 -d)"
garage_access_key="$(kubectl -n "$GARAGE_NAMESPACE" get secret/garage-gitlab-credentials \
  -o jsonpath='{.data.access-key}' | base64 -d)"
garage_secret_key="$(kubectl -n "$GARAGE_NAMESPACE" get secret/garage-gitlab-credentials \
  -o jsonpath='{.data.secret-key}' | base64 -d)"

# Allow gitlab-shell (SSH) to share the office-ingress MetalLB address.
kubectl -n office-ingress annotate service/office-ingress-controller \
  metallb.io/allow-shared-ip=nginx --overwrite >/dev/null

# Feature flag GITLAB_REGISTRY_ENABLED (env / .env): unset = off for a fresh install, and
# kept on if the registry is already deployed; "true" deploys it; "false" turns it off.
# 'make cluster-use-gitlab-registry' sets it to true.
if [[ -z "${GITLAB_REGISTRY_ENABLED:-}" ]]; then
  if kubectl -n "$GITLAB_NAMESPACE" get deployment/gitlab-registry >/dev/null 2>&1; then
    GITLAB_REGISTRY_ENABLED=true
  else
    GITLAB_REGISTRY_ENABLED=false
  fi
fi

check_dns() {
  command -v dig >/dev/null 2>&1 || { log "dig not found; skipping DNS preflight"; return 0; }

  local host missing=0
  local hosts=("$GITLAB_HOST")
  [[ "$GITLAB_REGISTRY_ENABLED" == "true" ]] && hosts+=("$REGISTRY_HOST")
  for host in "${hosts[@]}"; do
    if [[ "$(dig +short "@$VMBR1_DNSMASQ_IP" "$host" A | tail -n1)" != "$NGINX_IP" ]]; then
      missing=1
    fi
  done

  if ((missing)); then
    cat >&2 <<EOF
error: GitLab hostnames do not resolve to $NGINX_IP via Technitium ($VMBR1_DNSMASQ_IP).

Add these records to ../proxmox-docker-testing/config/technitium.json (or run make technitium):

  $NGINX_IP $GITLAB_HOST
  $NGINX_IP $REGISTRY_HOST

and the same lines to /etc/hosts on this workstation.
step-ca needs these records to validate the ACME HTTP-01 challenge.
EOF
    exit 1
  fi
}
check_dns

log "creating namespace and secrets"
kubectl create namespace "$GITLAB_NAMESPACE" --dry-run=client -o yaml | kubectl apply -f - >/dev/null

if [[ -f "$GITLAB_DASHBOARD_FILE" ]]; then
  log "creating Grafana dashboard ConfigMap"
  kubectl -n "$GITLAB_NAMESPACE" create configmap gitlab-dashboard \
    --from-file=gitlab.json="$GITLAB_DASHBOARD_FILE" \
    --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  kubectl -n "$GITLAB_NAMESPACE" label configmap gitlab-dashboard \
    grafana_dashboard=1 --overwrite >/dev/null
fi

release_existed=0
if helm status gitlab -n "$GITLAB_NAMESPACE" >/dev/null 2>&1; then
  release_existed=1
fi

kubectl -n "$GITLAB_NAMESPACE" create secret generic gitlab-initial-root-password \
  --from-literal="password=${GITLAB_ROOT_PASSWORD}" \
  --dry-run=client -o yaml | kubectl apply -f - >/dev/null
kubectl -n "$GITLAB_NAMESPACE" create secret generic gitlab-postgresql-password \
  --from-literal="password=${postgres_password}" \
  --dry-run=client -o yaml | kubectl apply -f - >/dev/null
kubectl -n "$GITLAB_NAMESPACE" create secret generic gitlab-valkey-password \
  --from-literal="valkey-password=${valkey_password}" \
  --dry-run=client -o yaml | kubectl apply -f - >/dev/null

object_storage_config="$(cat <<EOF
provider: AWS
region: garage
aws_access_key_id: ${garage_access_key}
aws_secret_access_key: ${garage_secret_key}
endpoint: http://garage.${GARAGE_NAMESPACE}.svc.cluster.local:3900
path_style: true
EOF
)"
s3cmd_config="$(cat <<EOF
[default]
access_key = ${garage_access_key}
secret_key = ${garage_secret_key}
host_base = garage.${GARAGE_NAMESPACE}.svc.cluster.local:3900
host_bucket = garage.${GARAGE_NAMESPACE}.svc.cluster.local:3900
bucket_location = garage
use_https = False
EOF
)"
registry_storage_config="$(cat <<EOF
s3:
  accesskey: ${garage_access_key}
  secretkey: ${garage_secret_key}
  bucket: registry
  region: garage
  regionendpoint: http://garage.${GARAGE_NAMESPACE}.svc.cluster.local:3900
  secure: false
  v4auth: true
  pathstyle: true
EOF
)"

current_secret_value() {
  kubectl -n "$GITLAB_NAMESPACE" get secret/"$1" -o jsonpath="$2" 2>/dev/null |
    base64 -d 2>/dev/null || true
}

secrets_changed=0
[[ "$(current_secret_value gitlab-object-storage '{.data.config}')" == "$object_storage_config" ]] || secrets_changed=1
[[ "$(current_secret_value gitlab-object-storage-s3cmd '{.data.config}')" == "$s3cmd_config" ]] || secrets_changed=1
[[ "$(current_secret_value gitlab-registry-storage '{.data.config}')" == "$registry_storage_config" ]] || secrets_changed=1
[[ "$(current_secret_value gitlab-postgresql-password '{.data.password}')" == "$postgres_password" ]] || secrets_changed=1
[[ "$(current_secret_value gitlab-valkey-password '{.data.valkey-password}')" == "$valkey_password" ]] || secrets_changed=1

kubectl -n "$GITLAB_NAMESPACE" create secret generic gitlab-object-storage \
  --from-literal=config="${object_storage_config}" \
  --dry-run=client -o yaml | kubectl apply -f - >/dev/null
kubectl -n "$GITLAB_NAMESPACE" create secret generic gitlab-object-storage-s3cmd \
  --from-literal=config="${s3cmd_config}" \
  --dry-run=client -o yaml | kubectl apply -f - >/dev/null
kubectl -n "$GITLAB_NAMESPACE" create secret generic gitlab-registry-storage \
  --from-literal=config="${registry_storage_config}" \
  --dry-run=client -o yaml | kubectl apply -f - >/dev/null

VALUES_FILE="$root_dir/config/gitlab-values.yaml"

log "installing GitLab CE $GITLAB_CHART_VERSION (registry enabled: $GITLAB_REGISTRY_ENABLED)"
helm repo add gitlab https://charts.gitlab.io --force-update >/dev/null
helm repo update gitlab >/dev/null
helm upgrade --install gitlab gitlab/gitlab \
  --namespace "$GITLAB_NAMESPACE" \
  --version "$GITLAB_CHART_VERSION" \
  --values "$VALUES_FILE" \
  --set registry.enabled="$GITLAB_REGISTRY_ENABLED" \
  --set global.registry.enabled="$GITLAB_REGISTRY_ENABLED" \
  --set global.psql.host="postgresql.${POSTGRES_NAMESPACE}.svc.cluster.local" \
  --set global.redis.host="valkey-primary.${VALKEY_NAMESPACE}.svc.cluster.local" \
  --set gitlab.gitaly.persistence.storageClass="$WORKLOAD_STORAGE_CLASS" \
  --timeout 40m

# Not 'helm --wait': Deployments have a hard 10m progress deadline that
# --timeout cannot extend, and the first image pulls (registry.gitlab.com)
# routinely take longer. Wait for availability instead, which has no such limit.
log "waiting for GitLab to become available (first image pulls can take 20+ min)"
kubectl -n "$GITLAB_NAMESPACE" wait --for=condition=Available deployment --all --timeout=40m
kubectl -n "$GITLAB_NAMESPACE" wait --for=condition=Ready pod -l app=gitaly --timeout=40m >/dev/null

# Self sign-up is off. The chart can only set that as an initial default (fresh database),
# so enforce it on every run; users are created by an admin (make gitlab-admin).
log "disabling self sign-up"
kubectl -n "$GITLAB_NAMESPACE" exec deployment/gitlab-toolbox -c toolbox -- gitlab-rails runner \
  "ApplicationSetting.current.update!(signup_enabled: false)" >/dev/null 2>&1 ||
  echo "warning: could not disable self sign-up; set it in Admin > Settings > General > Sign-up restrictions" >&2

registry_deploy=gitlab-webservice-default  # harmless duplicate when registry is off
[[ "$GITLAB_REGISTRY_ENABLED" == "true" ]] && registry_deploy=gitlab-registry

if ((release_existed && secrets_changed)); then
  log "secrets changed; restarting GitLab components"
  for deploy in \
    ${registry_deploy} \
    gitlab-webservice-default \
    gitlab-sidekiq-all-in-1-v2 \
    gitlab-toolbox \
    gitlab-gitlab-shell \
    gitlab-gitlab-exporter; do
    if kubectl -n "$GITLAB_NAMESPACE" get deployment/"$deploy" >/dev/null 2>&1; then
      kubectl -n "$GITLAB_NAMESPACE" rollout restart deployment/"$deploy" >/dev/null
    fi
  done
  for deploy in \
    ${registry_deploy} \
    gitlab-webservice-default \
    gitlab-sidekiq-all-in-1-v2 \
    gitlab-toolbox \
    gitlab-gitlab-shell; do
    kubectl -n "$GITLAB_NAMESPACE" rollout status deployment/"$deploy" --timeout=600s >/dev/null
  done
fi

log "waiting for step-ca certificates"
certs=(gitlab-tls)
[[ "$GITLAB_REGISTRY_ENABLED" == "true" ]] && certs+=(registry-tls)
for cert in "${certs[@]}"; do
  for _ in $(seq 1 120); do
    kubectl -n "$GITLAB_NAMESPACE" get certificate/"$cert" >/dev/null 2>&1 && break
    sleep 2
  done
  kubectl -n "$GITLAB_NAMESPACE" wait --for=condition=Ready certificate/"$cert" --timeout=300s >/dev/null
done

log "waiting for the shared LoadBalancer address $NGINX_IP"
for _ in $(seq 1 60); do
  ip="$(kubectl -n "$GITLAB_NAMESPACE" get service/gitlab-gitlab-shell \
    -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || true)"
  [[ "$ip" == "$NGINX_IP" ]] && break
  sleep 2
done
[[ "$ip" == "$NGINX_IP" ]] || die "gitlab-shell did not get $NGINX_IP (got '${ip:-none}')"

log "fetching step-ca root certificate"
curl -sk --max-time 10 "${STEPCA_URL}/roots.pem" -o "$ROOT_CERT"
[[ -s "$ROOT_CERT" ]] || die "could not fetch ${STEPCA_URL}/roots.pem"

check_https() {
  local url="$1" host="$2" expected="$3" code=""
  for _ in $(seq 1 60); do
    code="$(curl -sS -o /dev/null -w '%{http_code}' \
      --resolve "${host}:443:${NGINX_IP}" \
      --cacert "$ROOT_CERT" \
      "$url" 2>/dev/null || true)"
    [[ "$code" =~ ^($expected)$ ]] && return 0
    sleep 3
  done
  die "HTTPS check failed for $url (HTTP ${code:-none})"
}

log "checking HTTPS endpoints"
check_https "https://${GITLAB_HOST}/users/sign_in" "$GITLAB_HOST" '200|302'
if [[ "$GITLAB_REGISTRY_ENABLED" == "true" ]]; then
  check_https "https://${REGISTRY_HOST}/v2/" "$REGISTRY_HOST" '200|401'
fi

log "checking SSH port $GITLAB_SSH_PORT"
for _ in $(seq 1 30); do
  timeout 3 bash -c "</dev/tcp/${NGINX_IP}/${GITLAB_SSH_PORT}" 2>/dev/null && break
  sleep 2
done
timeout 3 bash -c "</dev/tcp/${NGINX_IP}/${GITLAB_SSH_PORT}" 2>/dev/null ||
  die "SSH port $GITLAB_SSH_PORT is not reachable on $NGINX_IP"

cat <<EOF

GitLab CE is ready.

  Web:      https://${GITLAB_HOST}
  Registry: $([[ "$GITLAB_REGISTRY_ENABLED" == "true" ]] && echo "https://${REGISTRY_HOST}" || echo "not created yet (run: make cluster-use-gitlab-registry)")
  SSH:      ssh://git@${GITLAB_HOST}:${GITLAB_SSH_PORT}

  Root login: root / GITLAB_ROOT_PASSWORD (from .env)

External services:

  PostgreSQL: postgresql.${POSTGRES_NAMESPACE}.svc.cluster.local:5432
  Valkey:     valkey-primary.${VALKEY_NAMESPACE}.svc.cluster.local:6379
  Garage:     http://garage.${GARAGE_NAMESPACE}.svc.cluster.local:3900

The hostnames already resolve to ${NGINX_IP} via office-ingress on vmbr3:

  ${NGINX_IP} ${GITLAB_HOST}
  ${NGINX_IP} ${REGISTRY_HOST}

Monitoring: GitLab ServiceMonitors/PodMonitors are enabled and Prometheus
discovers them automatically.

Uninstall with:

  ./scripts/install-gitlab.sh --uninstall
EOF
