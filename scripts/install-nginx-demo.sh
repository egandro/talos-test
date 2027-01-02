#!/usr/bin/env bash
# Install only the demo nginx site behind public-ingress.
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

NGINX_IP="${PUBLIC_INGRESS_IP:?set PUBLIC_INGRESS_IP in config/network.env}"
NGINX_HOST="${NGINX_HOST:-nginx.lab.home.arpa}"
STEPCA_URL="${STEPCA_URL:?set STEPCA_URL in config/network.env}"

CLUSTER_DIR="$root_dir/cluster"
KUBECONFIG_FILE="$CLUSTER_DIR/kubeconfig"
RENDERED_DIR="$CLUSTER_DIR/rendered"
ROOT_CERT="$RENDERED_DIR/step-ca-roots.pem"

log() { printf '==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

for cmd in kubectl curl envsubst; do
  command -v "$cmd" >/dev/null 2>&1 || die "required command not found: $cmd"
done

[[ -f "$KUBECONFIG_FILE" ]] || die "missing $KUBECONFIG_FILE; run 'make talos-cluster' first"
export KUBECONFIG="$KUBECONFIG_FILE"

if [[ "${1:-}" == "--uninstall" ]]; then
  kubectl -n default delete ingress/nginx-demo svc/nginx-demo deployment/nginx-demo \
    certificate/nginx-demo-tls secret/nginx-demo-tls --ignore-not-found=true
  exit 0
fi

[[ $# -eq 0 ]] || die "unknown argument: $1"

kubectl -n public-ingress get service/public-ingress-controller >/dev/null 2>&1 ||
  die "public-ingress is not installed (create ingress nodes with 'make talos-ingress-nodes', then run 'make ingress')"

mkdir -p "$RENDERED_DIR"
log "fetching step-ca root certificate"
curl -sk --max-time 10 "${STEPCA_URL}/roots.pem" -o "$ROOT_CERT"
[[ -s "$ROOT_CERT" ]] || die "could not fetch ${STEPCA_URL}/roots.pem"

log "deploying nginx demo for $NGINX_HOST"
envsubst < "$root_dir/config/nginx-demo.yaml.tmpl" > "$RENDERED_DIR/nginx-demo.yaml"
kubectl apply -f "$RENDERED_DIR/nginx-demo.yaml"

log "waiting for the step-ca certificate"
for _ in $(seq 1 60); do
  kubectl -n default get certificate/nginx-demo-tls >/dev/null 2>&1 && break
  sleep 1
done
kubectl -n default wait --for=condition=Ready certificate/nginx-demo-tls --timeout=300s

log "waiting for HTTPS"
code=""
for _ in $(seq 1 30); do
  code="$(curl -sS -o /dev/null -w '%{http_code}' \
    --resolve "${NGINX_HOST}:443:${NGINX_IP}" \
    --cacert "$ROOT_CERT" \
    "https://${NGINX_HOST}" 2>/dev/null || true)"
  [[ "$code" == "200" ]] && break
  sleep 2
done
[[ "$code" == "200" ]] || die "HTTPS check failed for https://$NGINX_HOST (HTTP ${code:-none})"

cat <<EOF

nginx demo is ready.

  URL:      https://${NGINX_HOST}
  Address:  ${NGINX_IP}
  TLS:      nginx-demo-tls (issued by step-ca)
EOF
