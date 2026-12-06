#!/usr/bin/env bash
# Install the default GitLab Runner and expose its metrics to Prometheus.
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

RUNNER_NAMESPACE="${GITLAB_RUNNER_NAMESPACE:-gitlab-runner}"
RUNNER_RELEASE="${GITLAB_RUNNER_RELEASE:-gitlab-runner-default}"
RUNNER_CHART_VERSION="${GITLAB_RUNNER_CHART_VERSION:-0.95.2}"
RUNNER_CONCURRENCY="${GITLAB_RUNNER_CONCURRENCY:-2}"
RUNNER_TOKEN_SECRET="${GITLAB_RUNNER_TOKEN_SECRET:-gitlab-runner-default-token}"
RUNNER_CA_SECRET="${GITLAB_RUNNER_CA_SECRET:-gitlab-runner-ca}"
RUNNER_DESCRIPTION="${GITLAB_RUNNER_DESCRIPTION:-default}"
RUNNER_TAG="${GITLAB_RUNNER_TAG:-default}"
GITLAB_HOST="${GITLAB_HOST:-gitlab.${LAB_DOMAIN:-lab.home.arpa}}"
NGINX_IP="${NGINX_IP:-10.50.0.222}"
STEPCA_URL="${STEPCA_URL:-https://10.50.0.16:9000}"

export GITLAB_HOST RUNNER_NAMESPACE RUNNER_CONCURRENCY
export RUNNER_TOKEN_SECRET RUNNER_CA_SECRET

CLUSTER_DIR="$root_dir/cluster"
KUBECONFIG_FILE="$CLUSTER_DIR/kubeconfig"
RENDERED_DIR="$CLUSTER_DIR/rendered"
VALUES_FILE="$RENDERED_DIR/gitlab-runner-default-values.yaml"
ROOT_CERT="$RENDERED_DIR/step-ca-roots.pem"

log() { printf '==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

for cmd in helm kubectl curl jq envsubst; do
  command -v "$cmd" >/dev/null 2>&1 || die "required command not found: $cmd"
done

[[ -f "$KUBECONFIG_FILE" ]] || die "missing $KUBECONFIG_FILE; run 'make cluster' first"
export KUBECONFIG="$KUBECONFIG_FILE"

if [[ "${1:-}" == "--uninstall" ]]; then
  log "uninstalling $RUNNER_RELEASE"
  helm uninstall "$RUNNER_RELEASE" -n "$RUNNER_NAMESPACE" 2>/dev/null || true
  kubectl -n "$RUNNER_NAMESPACE" delete secret/"$RUNNER_TOKEN_SECRET" \
    secret/"$RUNNER_CA_SECRET" --ignore-not-found=true >/dev/null 2>&1 || true
  cat <<EOF

Runner removed. The runner may still be listed as offline in GitLab until
you delete it under Admin -> CI/CD -> Runners.
EOF
  exit 0
fi

[[ $# -eq 0 ]] || die "unknown argument: $1"

kubectl -n gitlab get deployment/gitlab-toolbox >/dev/null 2>&1 ||
  die "GitLab toolbox not found; run 'make gitlab' first"

[[ -s "$ROOT_CERT" ]] || {
  kubectl create namespace "$RUNNER_NAMESPACE" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  curl -sk --max-time 10 "${STEPCA_URL}/roots.pem" -o "$ROOT_CERT"
}
[[ -s "$ROOT_CERT" ]] || die "missing step-ca root certificate"

log "creating namespace and CA secret"
kubectl create namespace "$RUNNER_NAMESPACE" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
kubectl -n "$RUNNER_NAMESPACE" create secret generic "$RUNNER_CA_SECRET" \
  --from-file=ca.crt="$ROOT_CERT" \
  --dry-run=client -o yaml | kubectl apply -f - >/dev/null

registry_token() {
  local pat response
  pat="$(kubectl -n gitlab exec deployment/gitlab-toolbox -c toolbox -- \
    gitlab-rails runner '
      user = User.find_by_username("root")
      token = user.personal_access_tokens.create!(
        name: "runner-setup",
        scopes: ["api"],
        expires_at: 1.day.from_now
      )
      token.set_token(SecureRandom.hex(20))
      token.save!
      puts token.token
    ' 2>/dev/null | grep -E '^[A-Za-z0-9_-]{20,}$' | tail -1)"
  [[ -n "$pat" ]] || die "could not create a GitLab API token"

  response="$(curl -fsS --cacert "$ROOT_CERT" \
    --resolve "${GITLAB_HOST}:443:${NGINX_IP}" \
    -X POST "https://${GITLAB_HOST}/api/v4/user/runners" \
    -H "PRIVATE-TOKEN: ${pat}" \
    --data-urlencode 'runner_type=instance_type' \
    --data-urlencode "description=${RUNNER_DESCRIPTION}" \
    --data-urlencode "tag_list=${RUNNER_TAG}" \
    --data-urlencode 'run_untagged=true' \
    --data-urlencode 'locked=false')" ||
    die "GitLab runner registration API failed"

  kubectl -n gitlab exec deployment/gitlab-toolbox -c toolbox -- \
    gitlab-rails runner 'PersonalAccessToken.where(name: "runner-setup").destroy_all' \
    >/dev/null 2>&1 || true

  jq -r '.token // empty' <<<"$response"
}

if kubectl -n "$RUNNER_NAMESPACE" get secret/"$RUNNER_TOKEN_SECRET" >/dev/null 2>&1; then
  log "using existing runner token secret"
else
  log "creating default runner in GitLab"
  token="$(registry_token)"
  [[ -n "$token" ]] || die "GitLab did not return a runner token"
  kubectl -n "$RUNNER_NAMESPACE" create secret generic "$RUNNER_TOKEN_SECRET" \
    --from-literal=runner-token="$token" \
    --dry-run=client -o yaml | kubectl apply -f - >/dev/null
fi

mkdir -p "$RENDERED_DIR"
envsubst '${GITLAB_HOST} ${RUNNER_CONCURRENCY} ${RUNNER_CA_SECRET} ${RUNNER_TOKEN_SECRET} ${RUNNER_NAMESPACE}' \
  < "$root_dir/config/gitlab-runner-default-values.yaml.tmpl" > "$VALUES_FILE"

log "installing $RUNNER_RELEASE ($RUNNER_CHART_VERSION)"
helm repo add gitlab https://charts.gitlab.io --force-update >/dev/null
helm repo update gitlab >/dev/null
helm upgrade --install "$RUNNER_RELEASE" gitlab/gitlab-runner \
  --namespace "$RUNNER_NAMESPACE" \
  --version "$RUNNER_CHART_VERSION" \
  --values "$VALUES_FILE" \
  --wait --timeout 10m

log "runner resources"
kubectl -n "$RUNNER_NAMESPACE" get deployment,service,servicemonitor

cat <<EOF

Default runner is installed.

  GitLab runner entry: ${RUNNER_DESCRIPTION}
  Tag:                 ${RUNNER_TAG}
  Metrics:             http://${RUNNER_RELEASE}.${RUNNER_NAMESPACE}.svc.cluster.local:9252/metrics
  ServiceMonitor:      ${RUNNER_RELEASE} (namespace ${RUNNER_NAMESPACE})

Jobs using this runner need:

  tags: [${RUNNER_TAG}]

or no tags, because run_untagged is enabled for this runner.

Uninstall with:

  ./scripts/install-gitlab-runner.sh --uninstall
EOF
