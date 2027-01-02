#!/usr/bin/env bash
# Run by hand after 'make artifact-keeper' (not part of 'make all'). Makes the cluster pull
# container images from the Artifact Keeper registry (same host as Artifact Keeper), like
# 'make cluster-use-gitlab-registry' does for GitLab:
#   1. create a Docker/OCI repository (AK_REGISTRY_REPO, default "containers") and a read-only
#      user (AK_REGISTRY_USERNAME, default talos-registry, not an admin) with a "read" permission
#      rule on that repository (private repositories are invisible to users without a rule)
#   2. create imagePullSecrets in the namespaces and add them to the default ServiceAccounts
#   3. patch every Talos node (no reboot) so containerd trusts the step-ca root and logs in
# Images are then used as <AK_HOST>/<repository>/<image>:<tag>, for example
#   artifacts.lab.home.arpa/containers/alpine:3
#
#   cluster-use-ak-registry.sh              set up (idempotent)
#   cluster-use-ak-registry.sh --uninstall  remove the pull secrets, the password secret and the read-only user
#                                           (the repository and the node config entry stay)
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

LAB_DOMAIN="${LAB_DOMAIN:-lab.home.arpa}"
AK_NAMESPACE="${AK_NAMESPACE:-artifact-keeper}"
AK_HOST="${AK_HOST:-artifacts.${LAB_DOMAIN}}"
AK_ADMIN_USER="${AK_ADMIN_USER:-admin}"
AK_ADMIN_PASSWORD="${AK_ADMIN_PASSWORD:-LabArtifactKeeper2026!}"
AK_REGISTRY_SERVER="${AK_REGISTRY_SERVER:-$AK_HOST}"
AK_REGISTRY_REPO="${AK_REGISTRY_REPO:-containers}"
AK_REGISTRY_USERNAME="${AK_REGISTRY_USERNAME:-talos-registry}"
AK_REGISTRY_PULL_SECRET="${AK_REGISTRY_PULL_SECRET:-ak-registry}"
AK_REGISTRY_PASSWORD_SECRET="${AK_REGISTRY_PASSWORD_SECRET:-ak-registry-reader}"
AK_REGISTRY_NAMESPACES="${AK_REGISTRY_NAMESPACES:-default gitlab gitlab-runner gitlab-runner-airgap}"
NGINX_IP="${OFFICE_INGRESS_IP:?set OFFICE_INGRESS_IP in config/network.env}"
STEPCA_URL="${STEPCA_URL:?set STEPCA_URL in config/network.env}"

CLUSTER_DIR="$root_dir/cluster"
export KUBECONFIG="$CLUSTER_DIR/kubeconfig"
export TALOSCONFIG="$CLUSTER_DIR/talosconfig"
ROOT_CERT="$CLUSTER_DIR/rendered/step-ca-roots.pem"

log() { printf '==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

for cmd in kubectl talosctl curl jq base64; do
  command -v "$cmd" >/dev/null 2>&1 || die "required command not found: $cmd"
done
[[ -f "$KUBECONFIG" && -f "$TALOSCONFIG" ]] || die "missing cluster files; run 'make talos-cluster' first"
kubectl -n "$AK_NAMESPACE" get deployment/artifact-keeper-backend >/dev/null 2>&1 ||
  die "Artifact Keeper is not installed; run 'make artifact-keeper' first"

mkdir -p "$CLUSTER_DIR/rendered"
[[ -s "$ROOT_CERT" ]] || curl -sk --max-time 10 "${STEPCA_URL}/roots.pem" -o "$ROOT_CERT"
[[ -s "$ROOT_CERT" ]] || die "missing step-ca root certificate"

BASE="https://${AK_HOST}"
curl_ak() { curl -sS --max-time 30 --cacert "$ROOT_CERT" --resolve "${AK_HOST}:443:${NGINX_IP}" "$@"; }

# Admin API session (the password goes in the request body, not on the command line).
admin_token=""
admin_login() {
  admin_token="$(jq -n --arg u "$AK_ADMIN_USER" --arg p "$AK_ADMIN_PASSWORD" '{username:$u,password:$p}' |
    curl_ak -X POST "$BASE/api/v1/auth/login" -H 'Content-Type: application/json' -d @- | jq -r '.access_token // empty')"
  [[ -n "$admin_token" ]] || die "could not log in to $BASE as $AK_ADMIN_USER (check AK_ADMIN_PASSWORD; is Artifact Keeper healthy?)"
}
api() { # method path [curl args...]
  local method="$1" path="$2"
  shift 2
  curl_ak -X "$method" -H "Authorization: Bearer $admin_token" "$@" "$BASE$path"
}

find_user_id() {
  api GET "/api/v1/users?per_page=200" | jq -r --arg u "$AK_REGISTRY_USERNAME" '(.items // .users // [])[]? | select(.username == $u) | .id' | head -1
}

# GET /v2/ with the pull credentials -> HTTP code
registry_code() { # username password
  curl_ak -o /dev/null -w '%{http_code}' -u "$1:$2" "$BASE/v2/" 2>/dev/null || true
}

if [[ "${1:-}" == "--uninstall" ]]; then
  log "removing the Artifact Keeper registry pull credentials"
  for ns in $AK_REGISTRY_NAMESPACES; do
    kubectl -n "$ns" delete secret/"$AK_REGISTRY_PULL_SECRET" --ignore-not-found >/dev/null 2>&1 || true
    if kubectl -n "$ns" get serviceaccount/default >/dev/null 2>&1; then
      kubectl -n "$ns" get serviceaccount/default -o json |
        jq --arg n "$AK_REGISTRY_PULL_SECRET" '.imagePullSecrets |= ((. // []) | map(select(.name != $n)))' |
        kubectl apply -f - >/dev/null 2>&1 || true
    fi
  done
  kubectl -n "$AK_NAMESPACE" delete secret/"$AK_REGISTRY_PASSWORD_SECRET" --ignore-not-found >/dev/null 2>&1 || true
  admin_login
  uid="$(find_user_id)"
  [[ -z "$uid" ]] || api DELETE "/api/v1/users/$uid" -o /dev/null
  echo "Pull secrets, password secret and user $AK_REGISTRY_USERNAME removed; the repository and node config entry stay."
  exit 0
fi
[[ $# -eq 0 ]] || die "unknown argument: $1"

log "step 1/3: repository, read-only user and permission"
admin_login

code="$(jq -n --arg k "$AK_REGISTRY_REPO" '{key:$k,name:$k,format:"docker",repo_type:"local",description:"lab container images (cluster pulls)"}' |
  api POST /api/v1/repositories -H 'Content-Type: application/json' -d @- -o /dev/null -w '%{http_code}')"
case "$code" in
  200|201) log "created repository $AK_REGISTRY_REPO (Docker/OCI)" ;;
  409) log "repository $AK_REGISTRY_REPO exists" ;;
  *) die "could not create repository $AK_REGISTRY_REPO (HTTP $code)" ;;
esac
repo_id="$(api GET /api/v1/repositories | jq -r --arg k "$AK_REGISTRY_REPO" '.items[]? | select(.key == $k) | .id' | head -1)"
[[ -n "$repo_id" ]] || die "repository $AK_REGISTRY_REPO not found"

# The password is generated once and kept in the ak-registry-reader secret (or set AK_REGISTRY_PASSWORD).
password=""
if kubectl -n "$AK_NAMESPACE" get secret/"$AK_REGISTRY_PASSWORD_SECRET" >/dev/null 2>&1; then
  password="$(kubectl -n "$AK_NAMESPACE" get secret/"$AK_REGISTRY_PASSWORD_SECRET" -o jsonpath='{.data.password}' | base64 -d)"
fi
user_id="$(find_user_id)"
if [[ -n "$user_id" && ( -z "$password" || "$(registry_code "$AK_REGISTRY_USERNAME" "$password")" != 200 ) ]]; then
  log "user $AK_REGISTRY_USERNAME exists but its stored password does not work; recreating the user"
  api DELETE "/api/v1/users/$user_id" -o /dev/null
  user_id=""
  password=""
fi
if [[ -z "$user_id" ]]; then
  password="${password:-${AK_REGISTRY_PASSWORD:-$(openssl rand -hex 24)}}"
  log "creating user $AK_REGISTRY_USERNAME (not an admin)"
  user_id="$(jq -n --arg u "$AK_REGISTRY_USERNAME" --arg p "$password" --arg e "${AK_REGISTRY_USERNAME}@${LAB_DOMAIN}" \
    '{username:$u,email:$e,password:$p,is_admin:false}' |
    api POST /api/v1/users -H 'Content-Type: application/json' -d @- | jq -r '.user.id // .id // empty')"
  [[ -n "$user_id" ]] || die "could not create the user $AK_REGISTRY_USERNAME"
fi
kubectl -n "$AK_NAMESPACE" create secret generic "$AK_REGISTRY_PASSWORD_SECRET" \
  --from-literal=username="$AK_REGISTRY_USERNAME" --from-literal=password="$password" \
  --dry-run=client -o yaml | kubectl apply -f - >/dev/null

# Private repositories are invisible to users without a rule: grant "read" on this repository.
if api GET "/api/v1/permissions?per_page=200" | jq -e --arg u "$user_id" --arg r "$repo_id" \
     '[.items[]? | select(.principal_id == $u and .target_id == $r)] | length > 0' >/dev/null; then
  log "permission rule exists"
else
  code="$(jq -n --arg u "$user_id" --arg r "$repo_id" \
    '{principal_type:"user",principal_id:$u,target_type:"repository",target_id:$r,actions:["read"]}' |
    api POST /api/v1/permissions -H 'Content-Type: application/json' -d @- -o /dev/null -w '%{http_code}')"
  [[ "$code" =~ ^20[01]$ ]] || die "could not grant read on $AK_REGISTRY_REPO to $AK_REGISTRY_USERNAME (HTTP $code)"
  log "granted read on $AK_REGISTRY_REPO to $AK_REGISTRY_USERNAME"
fi
[[ "$(registry_code "$AK_REGISTRY_USERNAME" "$password")" == 200 ]] ||
  die "the registry at $BASE/v2/ rejects the pull credentials"

log "step 2/3: imagePullSecrets ($AK_REGISTRY_REPO is pulled as ${AK_REGISTRY_SERVER}/<repository>/<image>)"
for ns in $AK_REGISTRY_NAMESPACES; do
  kubectl get namespace "$ns" >/dev/null 2>&1 || continue
  log "creating $AK_REGISTRY_PULL_SECRET in $ns"
  kubectl -n "$ns" create secret docker-registry "$AK_REGISTRY_PULL_SECRET" \
    --docker-server="$AK_REGISTRY_SERVER" \
    --docker-username="$AK_REGISTRY_USERNAME" \
    --docker-password="$password" \
    --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  if kubectl -n "$ns" get serviceaccount/default >/dev/null 2>&1; then
    kubectl -n "$ns" get serviceaccount/default -o json |
      jq --arg name "$AK_REGISTRY_PULL_SECRET" \
        '.imagePullSecrets = ((.imagePullSecrets // []) + [{"name": $name}] | unique_by(.name))' |
      kubectl apply -f - >/dev/null
  fi
done

log "step 3/3: configuring the nodes"
ca_b64="$(base64 -w0 <"$ROOT_CERT")"
# The password is written to a private temp file, never to the repo.
patch_file="$(mktemp)"
trap 'rm -f "$patch_file"' EXIT
chmod 600 "$patch_file"
cat >"$patch_file" <<YAML
machine:
  registries:
    config:
      ${AK_REGISTRY_SERVER}:
        tls:
          ca: ${ca_b64}
        auth:
          username: ${AK_REGISTRY_USERNAME}
          password: ${password}
YAML

# The nodes cannot resolve the lab names through their own DNS; the hosts entries are set when the
# cluster is created (see lab-hosts-common.sh). Only check them here, never patch.
# shellcheck disable=SC1091
. "$script_dir/lab-hosts-common.sh"
lab_hosts_check || true

mapfile -t ips < <(kubectl get nodes -o json | jq -r '.items[].status.addresses[] | select(.type=="InternalIP") | .address')
((${#ips[@]} > 0)) || die "no nodes found"
for ip in "${ips[@]}"; do
  log "configuring $AK_REGISTRY_SERVER on $ip"
  talosctl -e "$ip" -n "$ip" patch machineconfig --patch @"$patch_file" --mode no-reboot >/dev/null
done

cat <<EOM

Nodes can now pull from ${AK_REGISTRY_SERVER} (CA trusted, read-only credentials).

  Repository:   ${AK_REGISTRY_REPO} (Docker/OCI)
  Pull user:    ${AK_REGISTRY_USERNAME} (not an admin; read on ${AK_REGISTRY_REPO} only)
  Secret:       ${AK_NAMESPACE}/${AK_REGISTRY_PASSWORD_SECRET}
  Pull secret:  ${AK_REGISTRY_PULL_SECRET} in: ${AK_REGISTRY_NAMESPACES}
  Image names:  ${AK_REGISTRY_SERVER}/${AK_REGISTRY_REPO}/<image>:<tag>
  Push (admin): docker login ${AK_REGISTRY_SERVER} -u ${AK_ADMIN_USER}; docker push ${AK_REGISTRY_SERVER}/${AK_REGISTRY_REPO}/alpine:3
EOM
