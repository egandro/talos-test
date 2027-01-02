#!/usr/bin/env bash
# Configure cert-manager to use the lab step-ca ACME issuer.
# clusterctl init normally provides cert-manager; reuse it when present (non-Helm),
# otherwise install it via Helm.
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

STEPCA_CONTAINER="${STEPCA_CONTAINER:-step-ca}"
STEPCA_VMBR1_IP="${STEPCA_VMBR1_IP:?set STEPCA_VMBR1_IP in config/network.env}"
STEPCA_ACME_DIRECTORY="${STEPCA_ACME_DIRECTORY:-https://${STEPCA_VMBR1_IP}:9000/acme/acme/directory}"
CERT_MANAGER_VERSION="${CERT_MANAGER_VERSION:-v1.22.0}"
CLUSTER_DIR="$root_dir/cluster"
KUBECONFIG_FILE="$CLUSTER_DIR/kubeconfig"

log() { printf '==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

for cmd in docker helm kubectl curl jq; do
  command -v "$cmd" >/dev/null 2>&1 || die "required command not found: $cmd"
done

[[ -f "$KUBECONFIG_FILE" ]] || die "missing $KUBECONFIG_FILE; run 'make talos-cluster' first"
export KUBECONFIG="$KUBECONFIG_FILE"

# Usage: install-cert-manager.sh [--uninstall]
if [[ "${1:-}" == "--uninstall" ]]; then kubectl delete clusterissuer/step-ca-acme clusterissuer/step-ca-acme-public clusterissuer/step-ca-acme-management --ignore-not-found; helm uninstall cert-manager -n cert-manager 2>/dev/null || true; kubectl delete crd -l app.kubernetes.io/instance=cert-manager --ignore-not-found; kubectl delete namespace cert-manager --ignore-not-found --wait=false; exit 0; fi

if ! docker exec "$STEPCA_CONTAINER" sh -c "ip -4 addr show | grep -q '${STEPCA_VMBR1_IP}/'" >/dev/null 2>&1; then
  die "step-ca is not on vmbr1 at ${STEPCA_VMBR1_IP}; attach it to the vmbr1 network first"
fi

log "checking step-ca ACME provisioner"
provisioners="$(docker exec "$STEPCA_CONTAINER" sh -c 'step ca provisioner list' 2>/dev/null)"
if ! jq -e '.[] | select(.name == "acme" and .type == "ACME")' <<<"$provisioners" >/dev/null; then
  log "adding ACME provisioner 'acme' to step-ca"
  docker exec -i "$STEPCA_CONTAINER" sh -c 'cat > /tmp/stepca-pass' <<<"${STEPCA_PASSWORD:?STEPCA_PASSWORD is not set}"
  docker exec "$STEPCA_CONTAINER" sh -c \
    'step ca provisioner add acme --type ACME --ca-config /home/step/config/ca.json --password-file /tmp/stepca-pass'
  docker exec "$STEPCA_CONTAINER" rm -f /tmp/stepca-pass
  docker restart "$STEPCA_CONTAINER" >/dev/null
  sleep 3
fi

for _ in $(seq 1 30); do
  curl -sk --max-time 3 "$STEPCA_ACME_DIRECTORY" >/dev/null 2>&1 && break
  sleep 1
done
curl -sk --max-time 3 "$STEPCA_ACME_DIRECTORY" >/dev/null 2>&1 ||
  die "step-ca ACME directory is not reachable at $STEPCA_ACME_DIRECTORY"

ensure_lab_dns() {
  local corefile new
  corefile="$(kubectl -n kube-system get configmap coredns -o jsonpath='{.data.Corefile}')"
  grep -qF "${LAB_DOMAIN}:53" <<<"$corefile" && return 0

  log "adding ${LAB_DOMAIN} forwarding to CoreDNS"
  new="${corefile}

${LAB_DOMAIN}:53 {
    errors
    cache 30
    forward . ${VMBR1_DNSMASQ_IP}
}
"
  kubectl -n kube-system patch configmap coredns --type merge \
    -p "$(jq -n --arg c "$new" '{data:{Corefile:$c}}')" >/dev/null
  kubectl -n kube-system rollout restart deployment/coredns >/dev/null
  kubectl -n kube-system rollout status deployment/coredns --timeout=120s >/dev/null
}

ensure_lab_dns

if helm -n cert-manager status cert-manager >/dev/null 2>&1; then
  log "upgrading Helm-managed cert-manager $CERT_MANAGER_VERSION"
  helm repo add jetstack https://charts.jetstack.io --force-update >/dev/null
  helm repo update jetstack >/dev/null
  helm upgrade --install cert-manager jetstack/cert-manager \
    --namespace cert-manager --create-namespace \
    --version "$CERT_MANAGER_VERSION" \
    --values "$root_dir/config/cert-manager-values.yaml" \
    --wait --timeout 10m
elif kubectl -n cert-manager get deployment cert-manager >/dev/null 2>&1; then
  log "cert-manager is already installed (not Helm-managed, e.g. by clusterctl); reusing it"
  kubectl -n cert-manager rollout status deployment/cert-manager --timeout=5m >/dev/null
  kubectl -n cert-manager rollout status deployment/cert-manager-webhook --timeout=5m >/dev/null
  kubectl -n cert-manager rollout status deployment/cert-manager-cainjector --timeout=5m >/dev/null
else
  log "installing cert-manager $CERT_MANAGER_VERSION"
  helm repo add jetstack https://charts.jetstack.io --force-update >/dev/null
  helm repo update jetstack >/dev/null
  helm upgrade --install cert-manager jetstack/cert-manager \
    --namespace cert-manager --create-namespace \
    --version "$CERT_MANAGER_VERSION" \
    --values "$root_dir/config/cert-manager-values.yaml" \
    --wait --timeout 10m
fi

kubectl wait --for=condition=Established \
  crd/clusterissuers.cert-manager.io --timeout=120s >/dev/null

log "creating ClusterIssuers step-ca-acme, step-ca-acme-public, step-ca-acme-management"
mkdir -p "$CLUSTER_DIR/rendered"
envsubst < "$root_dir/config/step-ca-issuer.yaml.tmpl" \
  > "$CLUSTER_DIR/rendered/step-ca-issuer.yaml"
kubectl apply -f "$CLUSTER_DIR/rendered/step-ca-issuer.yaml"

for issuer in step-ca-acme step-ca-acme-public step-ca-acme-management; do
  kubectl wait --for=condition=Ready "clusterissuer/$issuer" --timeout=120s ||
    die "ClusterIssuer $issuer did not become Ready"
done

log "cert-manager is ready; run 'make ingress' next"
