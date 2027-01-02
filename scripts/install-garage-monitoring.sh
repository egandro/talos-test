#!/usr/bin/env bash
# Monitor the external Garage S3 cluster (proxmox-docker-testing VMs) from the
# Talos Prometheus/Grafana stack: scrape :3903/metrics with the Garage metrics
# bearer token and install the official Garage Grafana dashboard.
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

NAMESPACE="${GARAGE_MONITORING_NAMESPACE:-monitoring}"
GARAGE_PVES="${GARAGE_PVES:-pve1 pve2 pve3}"
GARAGE_NODES_PER_PVE="${GARAGE_NODES_PER_PVE:-3}"
GARAGE_NODE_IP_START="${GARAGE_NODE_IP_START:?set GARAGE_NODE_IP_START in env.sample/.env}"
GARAGE_DASHBOARD_URL="${GARAGE_DASHBOARD_URL:-https://raw.githubusercontent.com/deuxfleurs-org/garage/v2.6.0/script/telemetry/grafana-garage-dashboard-prometheus.json}"
GARAGE_SECRETS_FILE="${GARAGE_SECRETS_FILE:-$root_dir/../proxmox-docker-testing/storage/garage/secrets.env}"
CLUSTER_DIR="$root_dir/cluster"
KUBECONFIG_FILE="$CLUSTER_DIR/kubeconfig"
RENDERED_DIR="$CLUSTER_DIR/rendered"
DASHBOARD_FILE="$RENDERED_DIR/garage-dashboard.json"

log() { printf '==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

command -v kubectl >/dev/null 2>&1 || die "required command not found: kubectl"
command -v curl >/dev/null 2>&1 || die "required command not found: curl"
command -v jq >/dev/null 2>&1 || die "required command not found: jq"
[[ -f "$KUBECONFIG_FILE" ]] || die "missing $KUBECONFIG_FILE; run 'make talos-cluster' first"
export KUBECONFIG="$KUBECONFIG_FILE"

if [[ "${1:-}" == "--uninstall" ]]; then
  kubectl -n "$NAMESPACE" delete scrapeconfig garage --ignore-not-found >/dev/null 2>&1 || true
  kubectl -n "$NAMESPACE" delete secret garage-metrics-token --ignore-not-found >/dev/null 2>&1 || true
  kubectl -n "$NAMESPACE" delete configmap garage-dashboard --ignore-not-found >/dev/null 2>&1 || true
  echo "Garage monitoring removed (ScrapeConfig, token secret, dashboard ConfigMap)."
  exit 0
fi
[[ $# -eq 0 ]] || die "usage: $(basename "$0") [--uninstall]"

if [[ -z "${GARAGE_METRICS_TOKEN:-}" ]]; then
  [[ -f "$GARAGE_SECRETS_FILE" ]] || die "missing GARAGE_METRICS_TOKEN and $GARAGE_SECRETS_FILE"
  GARAGE_METRICS_TOKEN="$(sed -nE 's/^GARAGE_METRICS_TOKEN=//p' "$GARAGE_SECRETS_FILE" | head -n1)"
fi
[[ -n "$GARAGE_METRICS_TOKEN" ]] || die "GARAGE_METRICS_TOKEN is empty"

read -r -a pve_list <<<"${GARAGE_PVES//,/ }"
targets=""
idx=0
for _ in "${pve_list[@]}"; do
  for _n in $(seq 1 "$GARAGE_NODES_PER_PVE"); do
    base="${GARAGE_NODE_IP_START%.*}"
    last="${GARAGE_NODE_IP_START##*.}"
    targets+="        - $(printf '%s.%d' "$base" "$((last + idx))"):3903"$'\n'
    idx=$((idx + 1))
  done
done

kubectl -n "$NAMESPACE" create secret generic garage-metrics-token \
  --from-literal=token="$GARAGE_METRICS_TOKEN" \
  --dry-run=client -o yaml | kubectl apply -f - >/dev/null

log "creating ScrapeConfig garage ($((idx)) nodes on :3903)"
kubectl apply -f - <<EOF2 >/dev/null
apiVersion: monitoring.coreos.com/v1alpha1
kind: ScrapeConfig
metadata:
  name: garage
  namespace: ${NAMESPACE}
  labels:
    release: kube-prometheus-stack
    app.kubernetes.io/name: garage-monitoring
spec:
  jobName: garage
  scrapeInterval: 30s
  scrapeTimeout: 25s
  metricsPath: /metrics
  authorization:
    type: Bearer
    credentials:
      name: garage-metrics-token
      key: token
  staticConfigs:
    - targets:
${targets}      labels:
        service: garage
EOF2

mkdir -p "$RENDERED_DIR"
log "downloading Garage dashboard"
curl -fsSL "$GARAGE_DASHBOARD_URL" -o "$DASHBOARD_FILE.tmp"
mv "$DASHBOARD_FILE.tmp" "$DASHBOARD_FILE"
json_ok="$(jq -e . "$DASHBOARD_FILE" >/dev/null 2>&1 && echo yes || echo no)"
[[ "$json_ok" == "yes" ]] || die "downloaded dashboard is not valid JSON"
"$script_dir/patch-grafana-dashboard.py" garage "$DASHBOARD_FILE"

log "creating Garage dashboard ConfigMap"
kubectl -n "$NAMESPACE" create configmap garage-dashboard \
  --from-file=garage-dashboard.json="$DASHBOARD_FILE" \
  --dry-run=client -o yaml | kubectl apply --server-side --force-conflicts -f - >/dev/null
kubectl -n "$NAMESPACE" label configmap garage-dashboard \
  grafana_dashboard=1 --overwrite >/dev/null

cat <<EOF2

Garage monitoring is provisioned.

  Scrape targets:  $((idx)) Garage nodes :3903/metrics (job "garage")
  Metric token:    ${NAMESPACE}/garage-metrics-token
  Dashboard:       Grafana "Garage" (uid ys3pnpZ4k)

Uninstall with:

  make garage-cluster-monitoring-remove
EOF2
