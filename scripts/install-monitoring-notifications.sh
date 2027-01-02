#!/usr/bin/env bash
# Send Alertmanager and Grafana alerts to the lab's ntfy server
# (proxmox-docker-testing: https://ntfy.lab.home.arpa).
#
#   - makes sure the ntfy name resolves (Technitium + a CoreDNS-independent check)
#   - stores the step-ca root in the ConfigMap monitoring/ntfy-ca (pods do not trust the lab CA)
#   - Alertmanager: adds an "ntfy" receiver as the default route (helm --reuse-values)
#   - Grafana: provisions the "ntfy" contact point and makes it the default policy
#
# Idempotent. Rerun it after `make monitoring`: that reinstall resets the Alertmanager config.
# Usage: install-monitoring-notifications.sh [--uninstall]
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

LAB_DOMAIN="${LAB_DOMAIN:-lab.home.arpa}"
MONITORING_NAMESPACE="${MONITORING_NAMESPACE:-monitoring}"
KUBE_PROMETHEUS_STACK_VERSION="${KUBE_PROMETHEUS_STACK_VERSION:-97.3.1}"
GRAFANA_HOST="${GRAFANA_HOST:-grafana.${LAB_DOMAIN}}"
NTFY_HOST="${NTFY_HOST:-ntfy.${LAB_DOMAIN}}"
NTFY_IP="${NTFY_IP:?set NTFY_IP in env.sample/.env}"
NTFY_TOPIC_ALERTMANAGER="${NTFY_TOPIC_ALERTMANAGER:-alertmanager}"
NTFY_TOPIC_GRAFANA="${NTFY_TOPIC_GRAFANA:-grafana}"
STEPCA_URL="${STEPCA_URL:?set STEPCA_URL in config/network.env}"
EXTRA_HOSTS="${EXTRA_HOSTS:-$root_dir/../proxmox-docker-testing/dnsmasq/hosts.d/extra.hosts}"

KUBECONFIG_FILE="$root_dir/cluster/kubeconfig"
RENDERED_DIR="$root_dir/cluster/rendered"
ROOT_CERT="$RENDERED_DIR/step-ca-roots.pem"
CA_CONFIGMAP="ntfy-ca"
CA_MOUNT="/etc/alertmanager/configmaps/$CA_CONFIGMAP/roots.pem"

log() { printf '==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

for cmd in helm kubectl curl jq; do
  command -v "$cmd" >/dev/null 2>&1 || die "required command not found: $cmd"
done
[[ -f "$KUBECONFIG_FILE" ]] || die "missing $KUBECONFIG_FILE; run 'make talos-cluster' first"
export KUBECONFIG="$KUBECONFIG_FILE"
mkdir -p "$RENDERED_DIR"

grafana_password() {
  kubectl -n "$MONITORING_NAMESPACE" get secret grafana-admin -o jsonpath='{.data.admin-password}' | base64 -d
}

# curl against Grafana through the ingress, verified with the lab CA.
grafana_api() {
  local method="$1" path="$2"
  shift 2
  curl -fsS -X "$method" --cacert "$ROOT_CERT" \
    -u "${GRAFANA_ADMIN_USER:-admin}:$(grafana_password)" \
    -H 'Content-Type: application/json' -H 'X-Disable-Provenance: true' \
    "https://${GRAFANA_HOST}${path}" "$@"
}

fetch_root() {
  curl -sk --max-time 10 "${STEPCA_URL}/roots.pem" -o "$ROOT_CERT"
  [[ -s "$ROOT_CERT" ]] || die "could not fetch ${STEPCA_URL}/roots.pem"
}

if [[ "${1:-}" == "--uninstall" ]]; then
  fetch_root
  log "removing the Grafana contact point"
  # Point the default policy back at the built-in receiver before deleting.
  if policy="$(grafana_api GET /api/v1/provisioning/policies 2>/dev/null)"; then
    default_receiver="$(grafana_api GET /api/v1/provisioning/contact-points | jq -r '[.[] | select(.name != "ntfy")][0].name // empty')"
    if [[ -n "$default_receiver" ]]; then
      jq --arg r "$default_receiver" '.receiver = $r' <<<"$policy" |
        grafana_api PUT /api/v1/provisioning/policies --data @- >/dev/null || true
    fi
    grafana_api DELETE /api/v1/provisioning/contact-points/ntfy >/dev/null 2>&1 || true
  fi
  log "removing the Alertmanager receiver"
  helm -n "$MONITORING_NAMESPACE" get values kube-prometheus-stack -o json |
    jq 'del(.alertmanager.config, .alertmanager.alertmanagerSpec.configMaps)' >"$RENDERED_DIR/ntfy-values-reset.json"
  helm upgrade kube-prometheus-stack prometheus-community/kube-prometheus-stack \
    --namespace "$MONITORING_NAMESPACE" --version "$KUBE_PROMETHEUS_STACK_VERSION" \
    --reset-values --values "$RENDERED_DIR/ntfy-values-reset.json" --wait --timeout 10m >/dev/null
  kubectl -n "$MONITORING_NAMESPACE" delete configmap "$CA_CONFIGMAP" --ignore-not-found >/dev/null
  log "done (the extra.hosts line for $NTFY_HOST was left in place)"
  exit 0
fi

kubectl -n "$MONITORING_NAMESPACE" get statefulset alertmanager-kube-prometheus-stack-alertmanager >/dev/null 2>&1 ||
  die "Alertmanager not found in $MONITORING_NAMESPACE; run 'make monitoring' first"

# --- name resolution ------------------------------------------------------------------------
# The vmbr1 address must be in dnsmasq's extra.hosts (the same place as the other lab names);
# without it the name can resolve to the Docker-network address, which the VMs cannot reach.
if [[ -d "$(dirname "$EXTRA_HOSTS")" ]]; then
  if grep -qE "[[:space:]]${NTFY_HOST//./\\.}([[:space:]]|\$)" "$EXTRA_HOSTS" 2>/dev/null; then
    if ! grep -qE "^${NTFY_IP//./\\.}[[:space:]].*${NTFY_HOST//./\\.}([[:space:]]|\$)" "$EXTRA_HOSTS"; then
      log "pointing $NTFY_HOST at $NTFY_IP in $EXTRA_HOSTS"
      sed -i -E "s/^[0-9.]+([[:space:]]+${NTFY_HOST//./\\.}([[:space:]]|\$))/${NTFY_IP}\1/" "$EXTRA_HOSTS"
    fi
  else
    log "adding '$NTFY_IP $NTFY_HOST' to $EXTRA_HOSTS (dnsmasq reloads it live)"
    printf '%s %s\n' "$NTFY_IP" "$NTFY_HOST" >>"$EXTRA_HOSTS"
  fi
else
  echo "warning: $(dirname "$EXTRA_HOSTS") not found; add '$NTFY_IP $NTFY_HOST' to dnsmasq extra.hosts" >&2
fi
getent hosts "$NTFY_HOST" >/dev/null 2>&1 ||
  echo "warning: $NTFY_HOST does not resolve on this workstation; add '$NTFY_IP $NTFY_HOST' to /etc/hosts" >&2

fetch_root
curl -fsS --max-time 10 --cacert "$ROOT_CERT" --resolve "${NTFY_HOST}:443:${NTFY_IP}" \
  "https://${NTFY_HOST}/v1/health" >/dev/null ||
  die "ntfy is not reachable at https://${NTFY_HOST} ($NTFY_IP); is the ntfy container up and 'make certs' done?"

# --- CA for the pods ------------------------------------------------------------------------
log "storing the step-ca root in ConfigMap $MONITORING_NAMESPACE/$CA_CONFIGMAP"
kubectl -n "$MONITORING_NAMESPACE" create configmap "$CA_CONFIGMAP" --from-file=roots.pem="$ROOT_CERT" \
  --dry-run=client -o yaml | kubectl apply -f - >/dev/null

# --- Alertmanager ---------------------------------------------------------------------------
log "configuring the Alertmanager ntfy receiver"
cat >"$RENDERED_DIR/ntfy-alertmanager-values.yaml" <<YAML
alertmanager:
  alertmanagerSpec:
    configMaps:
      - ${CA_CONFIGMAP}
  config:
    global:
      resolve_timeout: 5m
    inhibit_rules:
      - source_matchers:
          - 'severity = critical'
        target_matchers:
          - 'severity =~ warning|info'
        equal: ['namespace', 'alertname']
      - source_matchers:
          - 'severity = warning'
        target_matchers:
          - 'severity = info'
        equal: ['namespace', 'alertname']
      - source_matchers:
          - 'alertname = InfoInhibitor'
        target_matchers:
          - 'severity = info'
        equal: ['namespace']
    route:
      receiver: ntfy
      group_by: ['namespace', 'alertname']
      group_wait: 30s
      group_interval: 5m
      repeat_interval: 12h
      routes:
        - receiver: 'null'
          matchers:
            - alertname = "Watchdog"
        - receiver: 'null'
          matchers:
            - alertname = "InfoInhibitor"
    receivers:
      - name: 'null'
      - name: ntfy
        webhook_configs:
          - url: https://${NTFY_HOST}/${NTFY_TOPIC_ALERTMANAGER}?template=alertmanager
            send_resolved: true
            http_config:
              tls_config:
                ca_file: ${CA_MOUNT}
YAML
helm upgrade kube-prometheus-stack prometheus-community/kube-prometheus-stack \
  --namespace "$MONITORING_NAMESPACE" --version "$KUBE_PROMETHEUS_STACK_VERSION" \
  --reuse-values --values "$RENDERED_DIR/ntfy-alertmanager-values.yaml" \
  --wait --timeout 10m >/dev/null

# --- Grafana --------------------------------------------------------------------------------
log "waiting for Grafana at https://${GRAFANA_HOST}"
for i in $(seq 1 30); do
  curl -fsS --cacert "$ROOT_CERT" "https://${GRAFANA_HOST}/api/health" >/dev/null 2>&1 && break
  [[ "$i" -eq 30 ]] && die "Grafana is not reachable at https://${GRAFANA_HOST}"
  sleep 2
done

log "provisioning the Grafana ntfy contact point"
contact="$(jq -n --arg url "https://${NTFY_HOST}/${NTFY_TOPIC_GRAFANA}?template=grafana" --rawfile ca "$ROOT_CERT" '
  {uid: "ntfy", name: "ntfy", type: "webhook", disableResolveMessage: false,
   settings: {url: $url, httpMethod: "POST", tlsConfig: {caCertificate: $ca}}}')"
if grafana_api GET /api/v1/provisioning/contact-points/ntfy >/dev/null 2>&1 ||
   grafana_api GET /api/v1/provisioning/contact-points | jq -e 'any(.[]; .uid == "ntfy")' >/dev/null; then
  grafana_api PUT /api/v1/provisioning/contact-points/ntfy --data "$contact" >/dev/null
else
  grafana_api POST /api/v1/provisioning/contact-points --data "$contact" >/dev/null
fi

log "making ntfy the default Grafana notification policy"
grafana_api GET /api/v1/provisioning/policies |
  jq '.receiver = "ntfy"' |
  grafana_api PUT /api/v1/provisioning/policies --data @- >/dev/null

cat <<EOF

ntfy is connected:
  Alertmanager -> https://${NTFY_HOST}/${NTFY_TOPIC_ALERTMANAGER}
  Grafana      -> https://${NTFY_HOST}/${NTFY_TOPIC_GRAFANA}

Desktop notifications: add these topics to ~/.config/ntfy/client.yml (docs/ntfy.md).
EOF
