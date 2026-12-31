#!/usr/bin/env bash
# Provision the GitLab Grafana dashboard.
set -Eeuo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root_dir="$(cd "$script_dir/.." && pwd)"

GITLAB_NAMESPACE="${GITLAB_NAMESPACE:-gitlab}"
CLUSTER_DIR="$root_dir/cluster"
KUBECONFIG_FILE="$CLUSTER_DIR/kubeconfig"
DASHBOARD_FILE="$root_dir/config/grafana-dashboards/gitlab.json"

log() { printf '==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

command -v kubectl >/dev/null 2>&1 || die "required command not found: kubectl"
[[ -f "$KUBECONFIG_FILE" ]] || die "missing $KUBECONFIG_FILE; run 'make talos-cluster' first"
export KUBECONFIG="$KUBECONFIG_FILE"

if [[ "${1:-}" == "--uninstall" ]]; then
  kubectl -n "$GITLAB_NAMESPACE" delete configmap/gitlab-dashboard --ignore-not-found=true
  exit 0
fi
[[ $# -eq 0 ]] || die "unknown argument: $1"

kubectl get namespace "$GITLAB_NAMESPACE" >/dev/null 2>&1 ||
  die "namespace $GITLAB_NAMESPACE not found; run 'make gitlab' first"
[[ -f "$DASHBOARD_FILE" ]] || die "missing $DASHBOARD_FILE"

log "creating GitLab dashboard ConfigMap"
kubectl -n "$GITLAB_NAMESPACE" create configmap gitlab-dashboard \
  --from-file=gitlab.json="$DASHBOARD_FILE" \
  --dry-run=client -o yaml | kubectl apply -f - >/dev/null
kubectl -n "$GITLAB_NAMESPACE" label configmap gitlab-dashboard \
  grafana_dashboard=1 --overwrite >/dev/null

cat <<EOF

GitLab dashboard is provisioned.

  Grafana dashboard: GitLab
  Namespace:         ${GITLAB_NAMESPACE}
EOF
