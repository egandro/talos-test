#!/usr/bin/env bash
# Install Proxmox monitoring: prometheus-pve-exporter, its Prometheus scrape
# config and the Proxmox Grafana dashboard.
#
# The PVE API token is created over SSH with pveum on the Proxmox node. The
# exporter itself talks to the PVE API, so no Proxmox password is stored.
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

PROXMOX_MONITORING_NAMESPACE="${PROXMOX_MONITORING_NAMESPACE:-monitoring}"
PROXMOX_MONITORING_USER="${PROXMOX_MONITORING_USER:-prometheus@pve}"
PROXMOX_MONITORING_TOKEN_NAME="${PROXMOX_MONITORING_TOKEN_NAME:-proxmox-monitoring}"
PROXMOX_MONITORING_TARGETS="${PROXMOX_MONITORING_TARGETS:?set PROXMOX_MONITORING_TARGETS in env.sample/.env}"
PROXMOX_MONITORING_VERIFY_SSL="${PROXMOX_MONITORING_VERIFY_SSL:-false}"
PROXMOX_MONITORING_EXPORTER_VERSION="${PROXMOX_MONITORING_EXPORTER_VERSION:-3.12.0}"
PROXMOX_MONITORING_EXPORTER_IMAGE="${PROXMOX_MONITORING_EXPORTER_IMAGE:-prompve/prometheus-pve-exporter:${PROXMOX_MONITORING_EXPORTER_VERSION}}"
PROXMOX_MONITORING_DASHBOARD_ID="${PROXMOX_MONITORING_DASHBOARD_ID:-10347}"
PROXMOX_MONITORING_DASHBOARD_REVISION="${PROXMOX_MONITORING_DASHBOARD_REVISION:-5}"

PVE_HOST="${PVE_HOST:-pve1.lab.home.arpa}"
PVE_ROOT_USER="${PVE_ROOT_USER:-root}"
PVE_SSH_PORT="${PVE_SSH_PORT:-22}"

RESOURCE_NAME="proxmox-monitoring"
DASHBOARD_CONFIGMAP="proxmox-monitoring-dashboard"
CONFIG_FILE="proxmox-monitoring.yml"

CLUSTER_DIR="$root_dir/cluster"
KUBECONFIG_FILE="$CLUSTER_DIR/kubeconfig"
RENDERED_DIR="$CLUSTER_DIR/rendered"
VALUES_FILE="$RENDERED_DIR/proxmox-monitoring.yaml"
DASHBOARD_RENDERED="$RENDERED_DIR/proxmox-monitoring-dashboard.json"

# Resources from the earlier pve-exporter naming. They are removed on install
# and uninstall so a rename does not leave duplicate scrape targets.
OLD_RESOURCE_NAME="pve-exporter"
OLD_DASHBOARD_CONFIGMAP="grafana-dashboard-proxmox"

log() { printf '==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

case "${1:-}" in
  --uninstall) mode=uninstall ;;
  --rotate-token) mode=install; rotate_token=1 ;;
  "") mode=install; rotate_token=0 ;;
  *) die "unknown argument: $1" ;;
esac
shift || true
[[ $# -eq 0 ]] || die "unknown argument: $1"

command -v kubectl >/dev/null 2>&1 || die "required command not found: kubectl"

[[ -f "$KUBECONFIG_FILE" ]] || die "missing $KUBECONFIG_FILE; run 'make talos-cluster' first"
export KUBECONFIG="$KUBECONFIG_FILE"

remove_resources() {
  local name="$1" dashboard="$2"
  kubectl -n "$PROXMOX_MONITORING_NAMESPACE" delete scrapeconfig/"$name" --ignore-not-found >/dev/null
  kubectl -n "$PROXMOX_MONITORING_NAMESPACE" delete deployment/"$name" service/"$name" --ignore-not-found >/dev/null
  kubectl -n "$PROXMOX_MONITORING_NAMESPACE" delete configmap/"$dashboard" --ignore-not-found >/dev/null
  kubectl -n "$PROXMOX_MONITORING_NAMESPACE" delete secret/"$name" --ignore-not-found >/dev/null
}

if [[ "$mode" == uninstall ]]; then
  log "removing Proxmox monitoring"
  if kubectl get namespace "$PROXMOX_MONITORING_NAMESPACE" >/dev/null 2>&1; then
    remove_resources "$RESOURCE_NAME" "$DASHBOARD_CONFIGMAP"
    remove_resources "$OLD_RESOURCE_NAME" "$OLD_DASHBOARD_CONFIGMAP"
  fi

  cat <<EOF

Proxmox monitoring removed from Kubernetes. The PVE user and API token were
left on the Proxmox cluster. To remove them as well:

  ssh -p ${PVE_SSH_PORT} ${PVE_ROOT_USER}@${PVE_HOST} \\
    "pveum user token remove '${PROXMOX_MONITORING_USER}' '${PROXMOX_MONITORING_TOKEN_NAME}' && pveum user delete '${PROXMOX_MONITORING_USER}'"
EOF
  exit 0
fi

for cmd in envsubst curl jq ssh python3; do
  command -v "$cmd" >/dev/null 2>&1 || die "required command not found: $cmd"
done

case "${PROXMOX_MONITORING_VERIFY_SSL,,}" in
  true|false) ;;
  *) die "PROXMOX_MONITORING_VERIFY_SSL must be true or false" ;;
esac

[[ -n "${PROXMOX_MONITORING_TARGETS// /}" ]] || die "PROXMOX_MONITORING_TARGETS is empty"
for target in $PROXMOX_MONITORING_TARGETS; do
  [[ "$target" =~ ^[A-Za-z0-9._:-]+$ ]] || die "invalid target: $target"
done

kubectl get namespace "$PROXMOX_MONITORING_NAMESPACE" >/dev/null 2>&1 ||
  die "namespace $PROXMOX_MONITORING_NAMESPACE not found; run 'make monitoring' first"
kubectl get crd scrapeconfigs.monitoring.coreos.com >/dev/null 2>&1 ||
  die "ScrapeConfig CRD not found; run 'make monitoring' first"

tmp_dir="$(mktemp -d)"
pf_pid=""
cleanup() {
  if [[ -n "$pf_pid" ]]; then
    kill "$pf_pid" >/dev/null 2>&1 || true
    wait "$pf_pid" 2>/dev/null || true
  fi
  rm -rf "$tmp_dir"
}
trap cleanup EXIT

pve_ssh() {
  ssh -n -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 \
    -p "$PVE_SSH_PORT" "${PVE_ROOT_USER}@${PVE_HOST}" "$@"
}

ensure_pve_access() {
  local users
  users="$(pve_ssh "pveum user list --output-format json")" ||
    die "cannot list PVE users on ${PVE_HOST}"

  if ! jq -e --arg user "$PROXMOX_MONITORING_USER" '.[] | select(.userid == $user)' \
    <<<"$users" >/dev/null; then
    log "creating PVE user $PROXMOX_MONITORING_USER"
    pve_ssh "pveum user add '${PROXMOX_MONITORING_USER}' --comment 'Proxmox monitoring (prometheus-pve-exporter)'" >/dev/null
  fi

  log "granting PVEAuditor on / to $PROXMOX_MONITORING_USER"
  pve_ssh "pveum acl modify / --users '${PROXMOX_MONITORING_USER}' --roles PVEAuditor" >/dev/null
}

create_pve_token() {
  local json value
  log "rotating PVE API token ${PROXMOX_MONITORING_USER}!${PROXMOX_MONITORING_TOKEN_NAME}" >&2
  pve_ssh "pveum user token remove '${PROXMOX_MONITORING_USER}' '${PROXMOX_MONITORING_TOKEN_NAME}'" \
    >/dev/null 2>&1 || true

  json="$(pve_ssh "pveum user token add '${PROXMOX_MONITORING_USER}' '${PROXMOX_MONITORING_TOKEN_NAME}' --privsep 0 --output-format json")" ||
    die "cannot create PVE token ${PROXMOX_MONITORING_USER}!${PROXMOX_MONITORING_TOKEN_NAME}"

  value="$(jq -r '.value // empty' <<<"$json")"
  if [[ -z "$value" ]]; then
    printf '%s\n' "$json" >&2
    die "PVE did not return a token value"
  fi
  printf '%s\n' "$value"
}

current_token=""
if kubectl -n "$PROXMOX_MONITORING_NAMESPACE" get secret/"$RESOURCE_NAME" >/dev/null 2>&1; then
  current_token="$(kubectl -n "$PROXMOX_MONITORING_NAMESPACE" get secret/"$RESOURCE_NAME" \
    -o jsonpath="{.data.${CONFIG_FILE//./\\.}}" 2>/dev/null |
    base64 -d 2>/dev/null |
    awk '/^[[:space:]]*token_value:/ { sub(/^[^:]*:[[:space:]]*/, ""); gsub(/"/, ""); print; exit }' ||
    true)"
fi

persist_env_token() {
  local env_file="$root_dir/.env"
  [[ -f "$env_file" ]] || return 0
  if grep -q '^PROXMOX_MONITORING_TOKEN_VALUE=' "$env_file"; then
    sed -i "s|^PROXMOX_MONITORING_TOKEN_VALUE=.*|PROXMOX_MONITORING_TOKEN_VALUE=${token_value}|" "$env_file"
  else
    printf '\nPROXMOX_MONITORING_TOKEN_VALUE=%s\n' "$token_value" >>"$env_file"
  fi
  log "updated PROXMOX_MONITORING_TOKEN_VALUE in .env"
}

token_value="${PROXMOX_MONITORING_TOKEN_VALUE:-}"
if (( rotate_token )); then
  token_value=""
fi
if [[ -z "$token_value" ]] && (( ! rotate_token )); then
  token_value="$current_token"
fi

token_valid() {
  local url status
  [[ -n "$token_value" ]] || return 1
  url="${PROXMOX_URL:-https://${PVE_HOST}:8006}"
  status="$(curl -sk --max-time 5 -o /dev/null -w '%{http_code}' \
    -H "Authorization: PVEAPIToken=${PROXMOX_MONITORING_USER}!${PROXMOX_MONITORING_TOKEN_NAME}=${token_value}" \
    "${url%/}/api2/json/version" 2>/dev/null || true)"
  [[ "$status" == "200" ]]
}

if ! token_valid; then
  if [[ -n "$token_value" && ! $rotate_token ]]; then
    log "stored PVE monitoring token is stale/invalid; recreating it"
  fi
  ensure_pve_access
  token_created=1
  token_value="$(create_pve_token)"
  persist_env_token
fi

log "removing old pve-exporter resources"
remove_resources "$OLD_RESOURCE_NAME" "$OLD_DASHBOARD_CONFIGMAP"

log "creating $RESOURCE_NAME secret"
cat >"$tmp_dir/$CONFIG_FILE" <<EOF
default:
  user: "${PROXMOX_MONITORING_USER}"
  token_name: "${PROXMOX_MONITORING_TOKEN_NAME}"
  token_value: "${token_value}"
  verify_ssl: ${PROXMOX_MONITORING_VERIFY_SSL}
EOF

kubectl -n "$PROXMOX_MONITORING_NAMESPACE" create secret generic "$RESOURCE_NAME" \
  --from-file="$CONFIG_FILE=$tmp_dir/$CONFIG_FILE" \
  --dry-run=client -o yaml | kubectl apply -f - >/dev/null

targets_yaml=""
for target in $PROXMOX_MONITORING_TARGETS; do
  targets_yaml+="      - ${target}"$'\n'
done
targets_yaml="${targets_yaml%$'\n'}"

export PROXMOX_MONITORING_NAMESPACE PROXMOX_MONITORING_EXPORTER_IMAGE \
  PROXMOX_MONITORING_TARGETS_YAML="$targets_yaml"

mkdir -p "$RENDERED_DIR"
envsubst "\${PROXMOX_MONITORING_NAMESPACE} \${PROXMOX_MONITORING_EXPORTER_IMAGE} \${PROXMOX_MONITORING_TARGETS_YAML}" \
  <"$root_dir/config/proxmox-monitoring.yaml.tmpl" >"$VALUES_FILE"

log "applying $RESOURCE_NAME"
kubectl apply -f "$VALUES_FILE" >/dev/null

# The config is mounted from a Secret, so restart to pick up a rotated token.
kubectl -n "$PROXMOX_MONITORING_NAMESPACE" rollout restart deployment/"$RESOURCE_NAME" >/dev/null

log "downloading the Proxmox Grafana dashboard"
mkdir -p "$RENDERED_DIR"
"$script_dir/download-grafana-dashboard.sh" "$PROXMOX_MONITORING_DASHBOARD_ID" \
  "$DASHBOARD_RENDERED" --revision "$PROXMOX_MONITORING_DASHBOARD_REVISION" \
  --datasource-uid prometheus
"$script_dir/patch-grafana-dashboard.py" "$PROXMOX_MONITORING_DASHBOARD_ID" "$DASHBOARD_RENDERED"

kubectl -n "$PROXMOX_MONITORING_NAMESPACE" create configmap "$DASHBOARD_CONFIGMAP" \
  --from-file=proxmox-monitoring-dashboard.json="$DASHBOARD_RENDERED" \
  --dry-run=client -o yaml | kubectl apply -f - >/dev/null
kubectl -n "$PROXMOX_MONITORING_NAMESPACE" label configmap "$DASHBOARD_CONFIGMAP" \
  grafana_dashboard=1 --overwrite >/dev/null

log "waiting for $RESOURCE_NAME"
kubectl -n "$PROXMOX_MONITORING_NAMESPACE" rollout status deployment/"$RESOURCE_NAME" --timeout=180s >/dev/null

local_port=19221
first_target="${PROXMOX_MONITORING_TARGETS%% *}"
forward_log="$tmp_dir/port-forward.log"
kubectl -n "$PROXMOX_MONITORING_NAMESPACE" port-forward service/"$RESOURCE_NAME" \
  "${local_port}:9221" >"$forward_log" 2>&1 &
pf_pid=$!

metrics_file="$tmp_dir/metrics.txt"
ok=0
for _ in $(seq 1 30); do
  if curl -fsS --max-time 10 \
    "http://127.0.0.1:${local_port}/pve?target=${first_target}&cluster=1&node=1" \
    >"$metrics_file" 2>/dev/null &&
    grep -q '^pve_up' "$metrics_file"; then
    ok=1
    break
  fi
  sleep 2
done

if (( ! ok )); then
  printf '%s\n' "--- port-forward log ---" >&2
  cat "$forward_log" >&2 || true
  die "$RESOURCE_NAME did not return metrics for ${first_target}; check the PVE token and network access"
fi

cat <<EOF

Proxmox monitoring is ready.

  Exporter:  ${RESOURCE_NAME}.${PROXMOX_MONITORING_NAMESPACE}.svc:9221
  Targets:   ${PROXMOX_MONITORING_TARGETS}
  Dashboard: Grafana -> Dashboards -> Proxmox via Prometheus

Verify in Prometheus:

  up{job="${RESOURCE_NAME}"}
  pve_node_info
  pve_up

The PVE user ${PROXMOX_MONITORING_USER} has the read-only PVEAuditor role on /.
The dashboard is downloaded from Grafana dashboard ${PROXMOX_MONITORING_DASHBOARD_ID}
revision ${PROXMOX_MONITORING_DASHBOARD_REVISION} on each install.

To rotate the token and update the secret:

  ./scripts/install-proxmox-monitoring.sh --rotate-token

Uninstall:

  ./scripts/install-proxmox-monitoring.sh --uninstall
EOF
