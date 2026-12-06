#!/usr/bin/env bash
# Install ingress-nginx and a demo nginx site with a step-ca certificate.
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

INGRESS_NGINX_VERSION="${INGRESS_NGINX_VERSION:-4.15.1}"
NGINX_IP="${NGINX_IP:-10.50.0.222}"
NGINX_HOST="${NGINX_HOST:-nginx.lab.home.arpa}"
STEPCA_URL="${STEPCA_URL:-https://10.50.0.16:9000}"

CLUSTER_DIR="$root_dir/cluster"
KUBECONFIG_FILE="$CLUSTER_DIR/kubeconfig"
RENDERED_DIR="$CLUSTER_DIR/rendered"

log() { printf '==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

for cmd in helm kubectl curl envsubst; do
  command -v "$cmd" >/dev/null 2>&1 || die "required command not found: $cmd"
done

[[ -f "$KUBECONFIG_FILE" ]] || die "missing $KUBECONFIG_FILE; run 'make cluster' first"
export KUBECONFIG="$KUBECONFIG_FILE"

# Usage: install-nginx.sh [--uninstall]
if [[ "${1:-}" == "--uninstall" ]]; then helm uninstall ingress-nginx -n ingress-nginx 2>/dev/null || true; kubectl -n default delete ingress/nginx-demo svc/nginx-demo deployment/nginx-demo certificate/nginx-demo-tls secret/nginx-demo-tls --ignore-not-found; exit 0; fi

mkdir -p "$RENDERED_DIR"

ROOT_CERT="$RENDERED_DIR/step-ca-roots.pem"
log "fetching step-ca root certificate"
curl -sk --max-time 10 "${STEPCA_URL}/roots.pem" -o "$ROOT_CERT"
[[ -s "$ROOT_CERT" ]] || die "could not fetch ${STEPCA_URL}/roots.pem"

log "installing ingress-nginx $INGRESS_NGINX_VERSION"
helm repo add ingress-nginx https://kubernetes.github.io/ingress-nginx --force-update >/dev/null
helm repo update ingress-nginx >/dev/null
envsubst < "$root_dir/config/ingress-nginx-values.yaml.tmpl" \
  > "$RENDERED_DIR/ingress-nginx-values.yaml"
helm upgrade --install ingress-nginx ingress-nginx/ingress-nginx \
  --namespace ingress-nginx --create-namespace \
  --version "$INGRESS_NGINX_VERSION" \
  --values "$RENDERED_DIR/ingress-nginx-values.yaml" \
  --wait --timeout 10m

log "waiting for ingress-nginx LoadBalancer IP $NGINX_IP"
for _ in $(seq 1 60); do
  ip="$(kubectl -n ingress-nginx get svc ingress-nginx-controller \
    -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || true)"
  [[ "$ip" == "$NGINX_IP" ]] && break
  sleep 2
done
[[ "$ip" == "$NGINX_IP" ]] || die "ingress-nginx did not get $NGINX_IP (got '${ip:-none}')"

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

nginx is ready.

  URL:      https://${NGINX_HOST}
  Address:  ${NGINX_IP}
  TLS:      nginx-demo-tls (issued by step-ca)

Add this line to /etc/hosts if it is not there yet:

  ${NGINX_IP} ${NGINX_HOST}
EOF
