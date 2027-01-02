#!/usr/bin/env bash
# Install kube-prometheus-stack (Prometheus, Grafana, Alertmanager) plus
# local-path storage on the Talos test cluster.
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

MONITORING_NAMESPACE="${MONITORING_NAMESPACE:-monitoring}"
KUBE_PROMETHEUS_STACK_VERSION="${KUBE_PROMETHEUS_STACK_VERSION:-97.3.1}"
LOCAL_PATH_PROVISIONER_VERSION="${LOCAL_PATH_PROVISIONER_VERSION:-0.0.39}"
WORKLOAD_STORAGE_CLASS="${WORKLOAD_STORAGE_CLASS:-cephfs}"
export WORKLOAD_STORAGE_CLASS

GRAFANA_HOST="${GRAFANA_HOST:-grafana.${LAB_DOMAIN:-lab.home.arpa}}"
PROMETHEUS_HOST="${PROMETHEUS_HOST:-prometheus.${LAB_DOMAIN:-lab.home.arpa}}"
ALERTMANAGER_HOST="${ALERTMANAGER_HOST:-alertmanager.${LAB_DOMAIN:-lab.home.arpa}}"
GRAFANA_ADMIN_USER="${GRAFANA_ADMIN_USER:-admin}"
GRAFANA_ADMIN_PASSWORD="${GRAFANA_ADMIN_PASSWORD:-changeme}"

NGINX_IP="${OFFICE_INGRESS_IP:?set OFFICE_INGRESS_IP in config/network.env}"
STEPCA_URL="${STEPCA_URL:?set STEPCA_URL in config/network.env}"
VMBR1_DNSMASQ_IP="${VMBR1_DNSMASQ_IP:?set VMBR1_DNSMASQ_IP in config/network.env}"

CLUSTER_DIR="$root_dir/cluster"
KUBECONFIG_FILE="$CLUSTER_DIR/kubeconfig"
RENDERED_DIR="$CLUSTER_DIR/rendered"
VALUES_FILE="$RENDERED_DIR/kube-prometheus-stack-values.yaml"
ROOT_CERT="$RENDERED_DIR/step-ca-roots.pem"

log() { printf '==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

for cmd in helm kubectl curl tar envsubst; do
  command -v "$cmd" >/dev/null 2>&1 || die "required command not found: $cmd"
done

[[ -f "$KUBECONFIG_FILE" ]] || die "missing $KUBECONFIG_FILE; run 'make talos-cluster' first"
export KUBECONFIG="$KUBECONFIG_FILE"

# Usage: install-monitoring.sh [--uninstall]
if [[ "${1:-}" == "--uninstall" ]]; then
  log "uninstalling kube-prometheus-stack from namespace $MONITORING_NAMESPACE"
  helm uninstall kube-prometheus-stack -n "$MONITORING_NAMESPACE" 2>/dev/null || true

  if kubectl get namespace "$MONITORING_NAMESPACE" >/dev/null 2>&1; then
    # StatefulSet PVCs from volumeClaimTemplates are not removed by Helm.
    kubectl -n "$MONITORING_NAMESPACE" delete pvc --all --ignore-not-found=true >/dev/null 2>&1 || true
    kubectl delete namespace "$MONITORING_NAMESPACE" --ignore-not-found=true --wait=false >/dev/null
  fi

  log "removing Prometheus Operator CRDs"
  kubectl delete crd \
    alertmanagerconfigs.monitoring.coreos.com \
    alertmanagers.monitoring.coreos.com \
    podmonitors.monitoring.coreos.com \
    probes.monitoring.coreos.com \
    prometheusagents.monitoring.coreos.com \
    prometheuses.monitoring.coreos.com \
    prometheusrules.monitoring.coreos.com \
    scrapeconfigs.monitoring.coreos.com \
    servicemonitors.monitoring.coreos.com \
    thanosrulers.monitoring.coreos.com \
    --ignore-not-found=true >/dev/null

  cat <<EOF

Monitoring stack removed.

local-path-provisioner was only installed as a fallback if no default StorageClass existed.
To remove it as well:

  helm uninstall local-path-provisioner -n local-path-storage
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

check_dns() {
  command -v dig >/dev/null 2>&1 || { log "dig not found; skipping DNS preflight"; return 0; }

  local host missing=0
  for host in "$GRAFANA_HOST" "$PROMETHEUS_HOST" "$ALERTMANAGER_HOST"; do
    if [[ "$(dig +short "@$VMBR1_DNSMASQ_IP" "$host" A | tail -n1)" != "$NGINX_IP" ]]; then
      missing=1
    fi
  done

  if ((missing)); then
    cat >&2 <<EOF
error: monitoring hostnames do not resolve to $NGINX_IP via Technitium ($VMBR1_DNSMASQ_IP).

Add these records to ../proxmox-docker-testing/config/technitium.json (or run make technitium):

  $NGINX_IP $GRAFANA_HOST
  $NGINX_IP $PROMETHEUS_HOST
  $NGINX_IP $ALERTMANAGER_HOST

and the same lines to /etc/hosts on this workstation.
step-ca needs these records to validate the ACME HTTP-01 challenge.
EOF
    exit 1
  fi
}
check_dns

has_default_storage_class() {
  local name annotation
  while read -r name; do
    [[ -n "$name" ]] || continue
    annotation="$(kubectl get storageclass "$name" \
      -o jsonpath='{.metadata.annotations.storageclass\.kubernetes\.io/is-default-class}' 2>/dev/null || true)"
    [[ "$annotation" == "true" ]] && return 0
  done < <(kubectl get storageclass -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}')
  return 1
}

if has_default_storage_class; then
  log "default StorageClass already exists; skipping local-path-provisioner"
else
  log "installing local-path-provisioner $LOCAL_PATH_PROVISIONER_VERSION"
  kubectl create namespace local-path-storage --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  kubectl label namespace local-path-storage \
    pod-security.kubernetes.io/enforce=privileged --overwrite >/dev/null

  # The chart is not published to a Helm repository; install it from the
  # release source archive.
  tmp_dir="$(mktemp -d)"
  trap 'rm -rf "$tmp_dir"' EXIT
  curl -fsSL \
    "https://github.com/rancher/local-path-provisioner/archive/refs/tags/v${LOCAL_PATH_PROVISIONER_VERSION#v}.tar.gz" \
    -o "$tmp_dir/local-path-provisioner.tar.gz"
  tar -xzf "$tmp_dir/local-path-provisioner.tar.gz" -C "$tmp_dir"
  local_path_chart="$tmp_dir/local-path-provisioner-${LOCAL_PATH_PROVISIONER_VERSION#v}/deploy/chart/local-path-provisioner"

  helm upgrade --install local-path-provisioner "$local_path_chart" \
    --namespace local-path-storage \
    --values "$root_dir/config/local-path-provisioner-values.yaml" \
    --wait --timeout 5m
fi

log "creating namespace and Grafana admin secret"
kubectl create namespace "$MONITORING_NAMESPACE" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
# node-exporter needs hostNetwork/hostPID/hostPath.
kubectl label namespace "$MONITORING_NAMESPACE" \
  pod-security.kubernetes.io/enforce=privileged --overwrite >/dev/null

grafana_password_changed=0
current_grafana_password="$(kubectl -n "$MONITORING_NAMESPACE" get secret grafana-admin \
  -o jsonpath='{.data.admin-password}' 2>/dev/null | base64 -d 2>/dev/null || true)"
if [[ -n "$current_grafana_password" && "$current_grafana_password" != "$GRAFANA_ADMIN_PASSWORD" ]]; then
  grafana_password_changed=1
fi

kubectl -n "$MONITORING_NAMESPACE" create secret generic grafana-admin \
  --from-literal="admin-user=${GRAFANA_ADMIN_USER}" \
  --from-literal="admin-password=${GRAFANA_ADMIN_PASSWORD}" \
  --dry-run=client -o yaml | kubectl apply -f - >/dev/null

mkdir -p "$RENDERED_DIR"
VALUES_FILE="$root_dir/config/kube-prometheus-stack-values.yaml"

log "installing kube-prometheus-stack $KUBE_PROMETHEUS_STACK_VERSION"
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts --force-update >/dev/null
helm repo update prometheus-community >/dev/null
helm upgrade --install kube-prometheus-stack prometheus-community/kube-prometheus-stack \
  --namespace "$MONITORING_NAMESPACE" \
  --version "$KUBE_PROMETHEUS_STACK_VERSION" \
  --values "$VALUES_FILE" \
  --set grafana.persistence.storageClassName="$WORKLOAD_STORAGE_CLASS" \
  --set prometheus.prometheusSpec.storageSpec.volumeClaimTemplate.spec.storageClassName="$WORKLOAD_STORAGE_CLASS" \
  --set alertmanager.alertmanagerSpec.storage.volumeClaimTemplate.spec.storageClassName="$WORKLOAD_STORAGE_CLASS" \
  --wait --timeout 15m

log "creating the ingress-nginx ServiceMonitors"
for ns in management-ingress office-ingress public-ingress; do
  kubectl get namespace "$ns" >/dev/null 2>&1 || continue
  INGRESS_NAMESPACE="$ns" envsubst '${INGRESS_NAMESPACE}' \
    <"$root_dir/config/ingress-nginx-servicemonitor.yaml" | kubectl apply -f - >/dev/null
done

if ((grafana_password_changed)); then
  log "restarting Grafana to apply the new admin password"
  kubectl -n "$MONITORING_NAMESPACE" rollout restart deployment/kube-prometheus-stack-grafana >/dev/null
  kubectl -n "$MONITORING_NAMESPACE" rollout status deployment/kube-prometheus-stack-grafana --timeout=300s >/dev/null
fi

log "waiting for step-ca certificates"
for cert in grafana-tls prometheus-tls alertmanager-tls; do
  for _ in $(seq 1 60); do
    kubectl -n "$MONITORING_NAMESPACE" get certificate/"$cert" >/dev/null 2>&1 && break
    sleep 2
  done
  kubectl -n "$MONITORING_NAMESPACE" wait --for=condition=Ready certificate/"$cert" --timeout=300s >/dev/null
done

log "fetching step-ca root certificate"
curl -sk --max-time 10 "${STEPCA_URL}/roots.pem" -o "$ROOT_CERT"
[[ -s "$ROOT_CERT" ]] || die "could not fetch ${STEPCA_URL}/roots.pem"

check_https() {
  local host="$1" code=""
  for _ in $(seq 1 30); do
    code="$(curl -sS -o /dev/null -w '%{http_code}' \
      --resolve "${host}:443:${NGINX_IP}" \
      --cacert "$ROOT_CERT" \
      "https://${host}" 2>/dev/null || true)"
    [[ "$code" =~ ^[23] ]] && return 0
    sleep 2
  done
  die "HTTPS check failed for https://$host (HTTP ${code:-none})"
}

log "checking HTTPS endpoints"
check_https "$GRAFANA_HOST"
check_https "$PROMETHEUS_HOST"
check_https "$ALERTMANAGER_HOST"

cat <<EOF

Monitoring is ready.

  Grafana:      https://${GRAFANA_HOST}
  Prometheus:   https://${PROMETHEUS_HOST}
  Alertmanager: https://${ALERTMANAGER_HOST}

All hostnames resolve to the office-ingress address ${NGINX_IP} on vmbr3.

Grafana login: ${GRAFANA_ADMIN_USER} / password from GRAFANA_ADMIN_PASSWORD

Make sure these lines are present in /etc/hosts on this workstation:

  ${NGINX_IP} ${GRAFANA_HOST}
  ${NGINX_IP} ${PROMETHEUS_HOST}
  ${NGINX_IP} ${ALERTMANAGER_HOST}

and in ../proxmox-docker-testing/config/technitium.json:

  ${NGINX_IP} ${GRAFANA_HOST}
  ${NGINX_IP} ${PROMETHEUS_HOST}
  ${NGINX_IP} ${ALERTMANAGER_HOST}

Uninstall with:

  ./scripts/install-monitoring.sh --uninstall
EOF
