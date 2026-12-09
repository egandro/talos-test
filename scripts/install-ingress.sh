#!/usr/bin/env bash
# Install only the cluster-wide ingress-nginx controller.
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
NGINX_IP="${NGINX_IP:-172.16.173.222}"
STEPCA_URL="${STEPCA_URL:-https://172.16.173.16:9000}"

CLUSTER_DIR="$root_dir/cluster"
KUBECONFIG_FILE="$CLUSTER_DIR/kubeconfig"
RENDERED_DIR="$CLUSTER_DIR/rendered"
ROOT_CERT="$RENDERED_DIR/step-ca-roots.pem"

log() { printf '==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

for cmd in helm kubectl curl envsubst; do
  command -v "$cmd" >/dev/null 2>&1 || die "required command not found: $cmd"
done

[[ -f "$KUBECONFIG_FILE" ]] || die "missing $KUBECONFIG_FILE; run 'make cluster' first"
export KUBECONFIG="$KUBECONFIG_FILE"

if [[ "${1:-}" == "--uninstall" ]]; then
  helm uninstall ingress-nginx -n ingress-nginx 2>/dev/null || true
  kubectl delete namespace ingress-nginx --ignore-not-found=true --wait=false >/dev/null
  exit 0
fi

[[ $# -eq 0 ]] || die "unknown argument: $1"

mkdir -p "$RENDERED_DIR"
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

if kubectl get crd servicemonitors.monitoring.coreos.com >/dev/null 2>&1; then
  log "creating the ingress-nginx ServiceMonitor"
  kubectl apply -f "$root_dir/config/ingress-nginx-servicemonitor.yaml" >/dev/null
fi

log "waiting for ingress-nginx LoadBalancer IP $NGINX_IP"
for _ in $(seq 1 90); do
  ip="$(kubectl -n ingress-nginx get svc ingress-nginx-controller \
    -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || true)"
  [[ "$ip" == "$NGINX_IP" ]] && break
  sleep 2
done
[[ "$ip" == "$NGINX_IP" ]] || die "ingress-nginx did not get $NGINX_IP (got '${ip:-none}')"

cat <<EOF

Ingress controller is ready.

  Address: ${NGINX_IP}:80 / ${NGINX_IP}:443
  Class:   nginx

The demo site is installed separately with:

  make nginx-demo
EOF
