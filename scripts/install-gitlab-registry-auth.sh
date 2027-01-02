#!/usr/bin/env bash
# Create a read-only GitLab instance service account for the registry,
# add it to all top-level groups/projects, and distribute imagePullSecrets.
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

GITLAB_REGISTRY_USERNAME="${GITLAB_REGISTRY_USERNAME:-talos-registry}"
GITLAB_REGISTRY_TOKEN="${GITLAB_REGISTRY_TOKEN:-talos-registry-read}"
GITLAB_REGISTRY_PULL_SECRET="${GITLAB_REGISTRY_PULL_SECRET:-gitlab-registry}"
GITLAB_REGISTRY_TOKEN_SECRET="${GITLAB_REGISTRY_TOKEN_SECRET:-gitlab-registry-service-account}"
GITLAB_REGISTRY_TOKEN_NAMESPACE="${GITLAB_REGISTRY_TOKEN_NAMESPACE:-gitlab}"
GITLAB_REGISTRY_NAMESPACES="${GITLAB_REGISTRY_NAMESPACES:-default gitlab gitlab-runner gitlab-runner-airgap}"
GITLAB_REGISTRY_EXPIRES_AT="${GITLAB_REGISTRY_EXPIRES_AT:-$(date -u -d '+365 days' +%F)}"
GITLAB_REGISTRY_SERVER="${GITLAB_REGISTRY_SERVER:-registry.${LAB_DOMAIN:-lab.home.arpa}}"
GITLAB_HOST="${GITLAB_HOST:-gitlab.${LAB_DOMAIN:-lab.home.arpa}}"
NGINX_IP="${OFFICE_INGRESS_IP:?set OFFICE_INGRESS_IP in config/network.env}"
STEPCA_URL="${STEPCA_URL:?set STEPCA_URL in config/network.env}"

CLUSTER_DIR="$root_dir/cluster"
KUBECONFIG_FILE="$CLUSTER_DIR/kubeconfig"
RENDERED_DIR="$CLUSTER_DIR/rendered"
ROOT_CERT="$RENDERED_DIR/step-ca-roots.pem"

log() { printf '==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

for cmd in kubectl curl jq; do
  command -v "$cmd" >/dev/null 2>&1 || die "required command not found: $cmd"
done
[[ -f "$KUBECONFIG_FILE" ]] || die "missing $KUBECONFIG_FILE; run 'make talos-cluster' first"
export KUBECONFIG="$KUBECONFIG_FILE"

[[ "${1:-}" == "--uninstall" ]] && {
  for ns in $GITLAB_REGISTRY_NAMESPACES; do
    kubectl -n "$ns" delete secret/"$GITLAB_REGISTRY_PULL_SECRET" --ignore-not-found >/dev/null 2>&1 || true
  done
  kubectl -n "$GITLAB_REGISTRY_TOKEN_NAMESPACE" delete secret/"$GITLAB_REGISTRY_TOKEN_SECRET" --ignore-not-found >/dev/null 2>&1 || true
  exit 0
}
[[ $# -eq 0 ]] || die "unknown argument: $1"

[[ -s "$ROOT_CERT" ]] || {
  curl -sk --max-time 10 "${STEPCA_URL}/roots.pem" -o "$ROOT_CERT"
}
[[ -s "$ROOT_CERT" ]] || die "missing step-ca root certificate"

admin_pat=""
cleanup() {
  if [[ -n "$admin_pat" ]]; then
    kubectl -n gitlab exec deployment/gitlab-toolbox -c toolbox -- \
      gitlab-rails runner 'PersonalAccessToken.where(name: "registry-auth-setup").destroy_all' \
      >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

create_admin_pat() {
  kubectl -n gitlab exec deployment/gitlab-toolbox -c toolbox -- \
    gitlab-rails runner '
      user = User.find_by_username("root")
      token = user.personal_access_tokens.create!(
        name: "registry-auth-setup",
        scopes: ["api"],
        expires_at: 1.day.from_now
      )
      token.set_token(SecureRandom.hex(20))
      token.save!
      puts token.token
    ' 2>/dev/null | grep -E '^[A-Za-z0-9_-]{20,}$' | tail -1
}

api() {
  local method="$1" path="$2"
  shift 2
  curl -sS --cacert "$ROOT_CERT" \
    --resolve "${GITLAB_HOST}:443:${NGINX_IP}" \
    -X "$method" \
    -H "PRIVATE-TOKEN: ${admin_pat}" \
    "$@" \
    "https://${GITLAB_HOST}/api/v4${path}"
}

log "creating temporary admin API token"
admin_pat="$(create_admin_pat)"
[[ -n "$admin_pat" ]] || die "could not create temporary GitLab admin token"

service_account="$(api GET /service_accounts | jq -c --arg u "$GITLAB_REGISTRY_USERNAME" '.[] | select(.username == $u)')"
if [[ -z "$service_account" ]]; then
  log "creating instance service account $GITLAB_REGISTRY_USERNAME"
  service_account="$(api POST /service_accounts \
    --data-urlencode "name=Talos registry reader" \
    --data-urlencode "username=$GITLAB_REGISTRY_USERNAME")"
fi
sa_id="$(jq -r '.id // empty' <<<"$service_account")"
sa_username="$(jq -r '.username // empty' <<<"$service_account")"
[[ -n "$sa_id" && -n "$sa_username" ]] || die "could not determine service account id/username"

log "granting Reporter on all top-level groups and projects"
while read -r group_id; do
  [[ -n "$group_id" ]] || continue
  api POST "/groups/$group_id/members" \
    --data-urlencode "user_id=$sa_id" \
    --data-urlencode "access_level=20" >/dev/null || true
done < <(api GET '/groups?top_level_only=true&per_page=100' | jq -r '.[].id')

while read -r project_id; do
  [[ -n "$project_id" ]] || continue
  api POST "/projects/$project_id/members" \
    --data-urlencode "user_id=$sa_id" \
    --data-urlencode "access_level=20" >/dev/null || true
done < <(api GET '/projects?simple=true&per_page=100' | jq -r '.[].id')

token=""
if kubectl -n "$GITLAB_REGISTRY_TOKEN_NAMESPACE" get secret/"$GITLAB_REGISTRY_TOKEN_SECRET" >/dev/null 2>&1; then
  token="$(kubectl -n "$GITLAB_REGISTRY_TOKEN_NAMESPACE" get secret/"$GITLAB_REGISTRY_TOKEN_SECRET" \
    -o jsonpath='{.data.token}' | base64 -d)"
fi

token_valid=0
if [[ -n "$token" ]]; then
  code="$(curl -sS -o /dev/null -w '%{http_code}' --cacert "$ROOT_CERT" \
    --resolve "${GITLAB_HOST}:443:${NGINX_IP}" \
    -H "PRIVATE-TOKEN: $token" \
    "https://${GITLAB_HOST}/api/v4/user" || true)"
  [[ "$code" == "200" ]] && token_valid=1
fi

if ((token_valid == 0)); then
  log "creating service-account token with read_registry"
  response="$(api POST "/users/$sa_id/personal_access_tokens" \
    --data-urlencode "name=$GITLAB_REGISTRY_TOKEN" \
    --data-urlencode "scopes[]=read_registry" \
    --data-urlencode "expires_at=$GITLAB_REGISTRY_EXPIRES_AT")"
  token="$(jq -r '.token // empty' <<<"$response")"
  [[ -n "$token" ]] || die "could not create service-account token"
  kubectl -n "$GITLAB_REGISTRY_TOKEN_NAMESPACE" create secret generic "$GITLAB_REGISTRY_TOKEN_SECRET" \
    --from-literal=username="$sa_username" \
    --from-literal=token="$token" \
    --dry-run=client -o yaml | kubectl apply -f - >/dev/null
fi

for ns in $GITLAB_REGISTRY_NAMESPACES; do
  kubectl get namespace "$ns" >/dev/null 2>&1 || continue
  log "creating $GITLAB_REGISTRY_PULL_SECRET in $ns"
  kubectl -n "$ns" create secret docker-registry "$GITLAB_REGISTRY_PULL_SECRET" \
    --docker-server="$GITLAB_REGISTRY_SERVER" \
    --docker-username="$sa_username" \
    --docker-password="$token" \
    --dry-run=client -o yaml | kubectl apply -f - >/dev/null

  if kubectl -n "$ns" get serviceaccount/default >/dev/null 2>&1; then
    kubectl -n "$ns" get serviceaccount/default -o json |
      jq --arg name "$GITLAB_REGISTRY_PULL_SECRET" \
        '.imagePullSecrets = ((.imagePullSecrets // []) + [{"name": $name}] | unique_by(.name))' |
      kubectl apply -f - >/dev/null
  fi
done

cat <<EOF

Registry service account is ready.

  Username:     ${sa_username}
  Secret:       ${GITLAB_REGISTRY_TOKEN_NAMESPACE}/${GITLAB_REGISTRY_TOKEN_SECRET}
  Pull secret:  ${GITLAB_REGISTRY_PULL_SECRET}
  Namespaces:   ${GITLAB_REGISTRY_NAMESPACES}
  Registry:     ${GITLAB_REGISTRY_SERVER}
  Scope:        read_registry only (Reporter membership)
EOF
