#!/usr/bin/env bash
# Install the management, office and public ingress-nginx controllers.
#
# Management ingress runs on regular workers over vmbr1. Office and public
# ingress are installed only when nodes labelled ingress-plane=office/public
# exist (created with 'make talos-ingress-nodes').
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
STEPCA_URL="${STEPCA_URL:?set STEPCA_URL in config/network.env}"

MANAGEMENT_CLASS="${INGRESS_CLASS_MANAGEMENT:-management-ingress}"
OFFICE_CLASS="${INGRESS_CLASS_OFFICE:-office-ingress}"
PUBLIC_CLASS="${INGRESS_CLASS_PUBLIC:-public-ingress}"
MANAGEMENT_IP="${MANAGEMENT_INGRESS_IP:?set MANAGEMENT_INGRESS_IP in config/network.env}"
OFFICE_IP="${OFFICE_INGRESS_IP:?set OFFICE_INGRESS_IP in config/network.env}"
PUBLIC_IP="${PUBLIC_INGRESS_IP:?set PUBLIC_INGRESS_IP in config/network.env}"

CLUSTER_DIR="$root_dir/cluster"
KUBECONFIG_FILE="$CLUSTER_DIR/kubeconfig"
RENDERED_DIR="$CLUSTER_DIR/rendered"
ROOT_CERT="$RENDERED_DIR/step-ca-roots.pem"

log() { printf '==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

for cmd in helm kubectl curl envsubst; do
  command -v "$cmd" >/dev/null 2>&1 || die "required command not found: $cmd"
done

[[ -f "$KUBECONFIG_FILE" ]] || die "missing $KUBECONFIG_FILE; run 'make talos-cluster' first"
export KUBECONFIG="$KUBECONFIG_FILE"

if [[ "${1:-}" == "--uninstall" ]]; then
  for ns in management-ingress office-ingress public-ingress; do
    helm uninstall "$ns" -n "$ns" 2>/dev/null || true
    kubectl delete namespace "$ns" --ignore-not-found=true --wait=false >/dev/null
  done
  exit 0
fi

[[ $# -eq 0 ]] || die "unknown argument: $1"

mkdir -p "$RENDERED_DIR"
log "fetching step-ca root certificate"
curl -sk --max-time 10 "${STEPCA_URL}/roots.pem" -o "$ROOT_CERT"
[[ -s "$ROOT_CERT" ]] || die "could not fetch ${STEPCA_URL}/roots.pem"

helm repo add ingress-nginx https://kubernetes.github.io/ingress-nginx --force-update >/dev/null
helm repo update ingress-nginx >/dev/null

write_values() {
  local plane="$1" class="$2" ip="$3"
  local file="$RENDERED_DIR/ingress-nginx-${plane}.yaml"
  cat >"$file" <<YAML
fullnameOverride: ${plane}-ingress
controller:
  replicaCount: 2
  ingressClassResource:
    name: ${class}
    controllerValue: "k8s.io/${class}"
    enabled: true
    default: false
  ingressClass: ${class}
  electionID: "ingress-controller-leader-${class}"
  service:
    type: LoadBalancer
    annotations:
      metallb.io/loadBalancerIPs: "${ip}"
      metallb.io/allow-shared-ip: "nginx"
  metrics:
    enabled: true
YAML
  if [[ "$plane" == management ]]; then
    cat >>"$file" <<YAML
  affinity:
    nodeAffinity:
      requiredDuringSchedulingIgnoredDuringExecution:
        nodeSelectorTerms:
          - matchExpressions:
              - key: ingress-plane
                operator: DoesNotExist
    podAntiAffinity:
      preferredDuringSchedulingIgnoredDuringExecution:
        - weight: 100
          podAffinityTerm:
            topologyKey: kubernetes.io/hostname
            labelSelector:
              matchLabels:
                app.kubernetes.io/name: ingress-nginx
                app.kubernetes.io/component: controller
YAML
  else
    cat >>"$file" <<YAML
  nodeSelector:
    ingress-plane: ${plane}
  affinity:
    podAntiAffinity:
      preferredDuringSchedulingIgnoredDuringExecution:
        - weight: 100
          podAffinityTerm:
            topologyKey: kubernetes.io/hostname
            labelSelector:
              matchLabels:
                app.kubernetes.io/name: ingress-nginx
                app.kubernetes.io/component: controller
YAML
  fi
  printf '%s\n' "$file"
}

installed_namespaces=()

install_controller() {
  local plane="$1" class="$2" ip="$3" release="${1}-ingress"
  local values
  values="$(write_values "$plane" "$class" "$ip")"
  log "installing $release ($INGRESS_NGINX_VERSION), class $class, LoadBalancer $ip"
  helm upgrade --install "$release" ingress-nginx/ingress-nginx \
    --namespace "$release" --create-namespace \
    --version "$INGRESS_NGINX_VERSION" \
    --values "$values" \
    --wait --timeout 10m

  log "waiting for $release/controller LoadBalancer IP $ip"
  local got=""
  for _ in $(seq 1 90); do
    got="$(kubectl -n "$release" get svc "${release}-controller" \
      -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || true)"
    [[ "$got" == "$ip" ]] && break
    sleep 2
  done
  [[ "$got" == "$ip" ]] || die "$release controller did not get $ip (got '${got:-none}')"
  installed_namespaces+=("$release")
}

install_controller management "$MANAGEMENT_CLASS" "$MANAGEMENT_IP"

for plane in office public; do
  count="$(kubectl get nodes -l "ingress-plane=$plane" --no-headers 2>/dev/null | wc -l | tr -d ' ')"
  if ((count == 0)); then
    log "skipping $plane-ingress: no nodes with ingress-plane=$plane (run 'make talos-ingress-nodes')"
    continue
  fi
  if [[ "$plane" == office ]]; then
    install_controller office "$OFFICE_CLASS" "$OFFICE_IP"
  else
    install_controller public "$PUBLIC_CLASS" "$PUBLIC_IP"
  fi
done

if kubectl get crd servicemonitors.monitoring.coreos.com >/dev/null 2>&1; then
  log "creating ingress-nginx ServiceMonitors"
  for ns in "${installed_namespaces[@]}"; do
    INGRESS_NAMESPACE="$ns" envsubst '${INGRESS_NAMESPACE}' \
      <"$root_dir/config/ingress-nginx-servicemonitor.yaml" | kubectl apply -f - >/dev/null
  done
fi

cat <<EOF

Ingress controllers are ready:

  management  ${MANAGEMENT_IP}:80 / :443  class ${MANAGEMENT_CLASS}  (regular workers, vmbr1)
EOF
for plane in office public; do
  for ns in "${installed_namespaces[@]}"; do
    if [[ "$ns" == "$plane-ingress" ]]; then
      if [[ "$plane" == office ]]; then
        echo "  office      ${OFFICE_IP}:80 / :443  class ${OFFICE_CLASS}  (ingress-plane=office, vmbr3)"
      else
        echo "  public      ${PUBLIC_IP}:80 / :443  class ${PUBLIC_CLASS}  (ingress-plane=public, vmbr4)"
      fi
    fi
  done
done
cat <<EOF

The public demo is installed separately with:

  make nginx-demo
EOF
