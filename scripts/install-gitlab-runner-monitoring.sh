#!/usr/bin/env bash
# Provision the GitLab Runner Grafana dashboard (dashboard 21662).
set -Eeuo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root_dir="$(cd "$script_dir/.." && pwd)"

RUNNER_NAMESPACE="${GITLAB_RUNNER_NAMESPACE:-gitlab-runner}"
RUNNER_RELEASE="${GITLAB_RUNNER_RELEASE:-gitlab-runner-default}"
GITLAB_RUNNER_DASHBOARD_ID="${GITLAB_RUNNER_DASHBOARD_ID:-21662}"
CLUSTER_DIR="$root_dir/cluster"
KUBECONFIG_FILE="$CLUSTER_DIR/kubeconfig"
RENDERED_DIR="$CLUSTER_DIR/rendered"
DASHBOARD_FILE="$RENDERED_DIR/gitlab-runner-dashboard.json"

log() { printf '==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

for cmd in kubectl jq; do
  command -v "$cmd" >/dev/null 2>&1 || die "required command not found: $cmd"
done
[[ -f "$KUBECONFIG_FILE" ]] || die "missing $KUBECONFIG_FILE; run 'make talos-cluster' first"
export KUBECONFIG="$KUBECONFIG_FILE"

if [[ "${1:-}" == "--uninstall" ]]; then
  kubectl -n "$RUNNER_NAMESPACE" delete configmap/gitlab-runner-dashboard --ignore-not-found=true
  exit 0
fi
[[ $# -eq 0 ]] || die "unknown argument: $1"

kubectl get namespace "$RUNNER_NAMESPACE" >/dev/null 2>&1 ||
  die "namespace $RUNNER_NAMESPACE not found; run 'make gitlab-runner' first"

mkdir -p "$RENDERED_DIR"
"$script_dir/download-grafana-dashboard.sh" "$GITLAB_RUNNER_DASHBOARD_ID" "$DASHBOARD_FILE" \
  --datasource-uid prometheus

log "creating GitLab Runner dashboard ConfigMap"
kubectl -n "$RUNNER_NAMESPACE" create configmap gitlab-runner-dashboard \
  --from-file=gitlab-runner.json="$DASHBOARD_FILE" \
  --dry-run=client -o yaml | kubectl apply -f - >/dev/null
kubectl -n "$RUNNER_NAMESPACE" label configmap gitlab-runner-dashboard \
  grafana_dashboard=1 --overwrite >/dev/null

cat <<EOF

GitLab Runner dashboard is provisioned.

  Grafana dashboard: Gitlab Runner (${GITLAB_RUNNER_DASHBOARD_ID})
  Namespace:         ${RUNNER_NAMESPACE}
  Metrics:           http://${RUNNER_RELEASE}.${RUNNER_NAMESPACE}.svc:9252/metrics
EOF
