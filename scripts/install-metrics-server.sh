#!/usr/bin/env bash
# Install metrics-server (for kubectl top, HPA and Freelens pod metrics).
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

CLUSTER_DIR="$root_dir/cluster"
KUBECONFIG_FILE="$CLUSTER_DIR/kubeconfig"
MANIFEST="$root_dir/cluster/rendered/metrics-server.yaml"

log() { printf '==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

for cmd in kubectl curl jq; do
  command -v "$cmd" >/dev/null 2>&1 || die "required command not found: $cmd"
done

[[ -f "$KUBECONFIG_FILE" ]] || die "missing $KUBECONFIG_FILE; run 'make talos-cluster' first"
export KUBECONFIG="$KUBECONFIG_FILE"

mkdir -p "$(dirname "$MANIFEST")"
curl -fsSL \
  "https://github.com/kubernetes-sigs/metrics-server/releases/latest/download/components.yaml" \
  -o "$MANIFEST"

if [[ "${1:-}" == "--uninstall" ]]; then
  log "uninstalling metrics-server"
  kubectl delete -f "$MANIFEST" --ignore-not-found=true >/dev/null
  exit 0
fi

[[ $# -eq 0 ]] || die "unknown argument: $1"

log "installing metrics-server"
kubectl apply -f "$MANIFEST" >/dev/null

# Talos kubelet serving certificates do not include the node IP.
if ! kubectl -n kube-system get deployment/metrics-server \
  -o json | jq -e '.spec.template.spec.containers[0].args | index("--kubelet-insecure-tls")' >/dev/null; then
  kubectl -n kube-system patch deployment/metrics-server --type=json \
    -p '[{"op":"add","path":"/spec/template/spec/containers/0/args/-","value":"--kubelet-insecure-tls"}]' >/dev/null
fi

kubectl -n kube-system rollout status deployment/metrics-server --timeout=180s
sleep 5
kubectl top nodes

cat <<EOF

metrics-server is ready.

  kubectl top nodes
  kubectl top pods -A

Uninstall with:

  ./scripts/install-metrics-server.sh --uninstall
EOF
