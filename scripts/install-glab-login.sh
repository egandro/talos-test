#!/usr/bin/env bash
# Create a personal access token for the lab admin user (GITLAB_ADMIN_USER,
# default labadmin; created by install-gitlab-admin.sh) and log the local glab
# CLI in to this lab's GitLab with it.
#
#   install-glab-login.sh              create a new token and (re)configure glab for the
#                                      lab host; running it again replaces the old token
#   install-glab-login.sh --uninstall  revoke the token, remove the lab host from glab
#                                      (works without glab: edits the config file)
#   install-glab-login.sh --manual     print how to undo it by hand (glab or file edit)
#
# Only the lab host's entry in glab's config is touched; other hosts and
# settings (gitlab.com, work/production instances, ...) are never touched, and
# the script refuses any host outside the lab domain. If glab is not
# installed the script says so and exits without doing anything.
# glab's config dir can be redirected with GLAB_CONFIG_DIR (used for testing).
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

GITLAB_HOST="${GITLAB_HOST:-gitlab.${LAB_DOMAIN:-lab.home.arpa}}"
NGINX_IP="${OFFICE_INGRESS_IP:?set OFFICE_INGRESS_IP in config/network.env}"
STEPCA_URL="${STEPCA_URL:?set STEPCA_URL in config/network.env}"
GITLAB_ADMIN_USER="${GITLAB_ADMIN_USER:-labadmin}"
GLAB_TOKEN_NAME="${GLAB_TOKEN_NAME:-glab-cli}"
GLAB_TOKEN_DAYS="${GLAB_TOKEN_DAYS:-365}"
GLAB_TOKEN_SCOPES="${GLAB_TOKEN_SCOPES:-api read_repository write_repository}"

# SAFETY: this script only ever touches the lab GitLab. Refuse any other host
# (production, gitlab.com, ...) no matter what the environment says.
LAB_DOMAIN="${LAB_DOMAIN:-lab.home.arpa}"
if [[ "$GITLAB_HOST" != *".${LAB_DOMAIN}" || "$GITLAB_HOST" == *keepit.com* || "$GITLAB_HOST" == gitlab.com ]]; then
  printf 'error: refusing to touch glab for %s: not a host under .%s\n' "$GITLAB_HOST" "$LAB_DOMAIN" >&2
  exit 1
fi

# Keep the caller's glab environment (tokens, default host) out of our calls.
unset GITLAB_TOKEN GITLAB_ACCESS_TOKEN GITLAB_OAUTH_TOKEN GITLAB_API_HOST GITLAB_URI GITLAB_CLIENT_ID
glab() { env -u GITLAB_HOST glab "$@"; }

CLUSTER_DIR="$root_dir/cluster"
export KUBECONFIG="$CLUSTER_DIR/kubeconfig"
GLAB_DIR="${GLAB_CONFIG_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/glab-cli}"
GLAB_CONFIG="$GLAB_DIR/config.yml"
GLAB_CA="$GLAB_DIR/${GITLAB_HOST}-ca.pem"
ROOT_CERT="$CLUSTER_DIR/rendered/step-ca-roots.pem"

log() { printf '==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

manual_uninstall() {
  cat <<EOM
Manual removal of the lab login (only the ${GITLAB_HOST} entry; never touch other hosts)

A. With glab
     glab auth logout --hostname ${GITLAB_HOST}
   Optionally clear the leftover per-host settings (glab cannot delete keys, so
   use method B for a fully clean file):
     glab config set ca_cert "" -h ${GITLAB_HOST}

B. By editing glab's config file
   1. Back it up:   cp ${GLAB_CONFIG} ${GLAB_CONFIG}.bak
   2. Open ${GLAB_CONFIG} and delete the whole block under "hosts:" for the lab host,
      i.e. this line and the indented lines below it, and nothing else:
          ${GITLAB_HOST}:
              api_host / ca_cert / api_protocol / git_protocol / token ...
      Leave every other host (gitlab.com, work instances, ...) exactly as it is.
   3. Remove the CA copy:   rm -f ${GLAB_CA}
   4. Verify:   grep -c '${GITLAB_HOST}' ${GLAB_CONFIG}     (expect 0)
                glab auth status                          (other hosts unchanged)
   Or restore the backup made before the first login, if it exists:
          cp ${GLAB_CONFIG}.pre-lab-login ${GLAB_CONFIG}
   (only if you made no other glab changes since; it overwrites the whole file)

C. Revoke the token in GitLab (either one)
   - Web UI: https://${GITLAB_HOST}/-/user_settings/personal_access_tokens
     (as ${GITLAB_ADMIN_USER}) -> revoke "${GLAB_TOKEN_NAME}".
   - Rails console:
     kubectl -n gitlab exec deployment/gitlab-toolbox -c toolbox -- gitlab-rails runner \
       "PersonalAccessToken.where(name: '${GLAB_TOKEN_NAME}', user: User.find_by_username('${GITLAB_ADMIN_USER}')).destroy_all"

Or simply:  make glab-logout
EOM
}

UNINSTALL=0
case "${1:-}" in
  "") ;;
  --uninstall) UNINSTALL=1 ;;
  --manual|--help|-h) manual_uninstall; exit 0 ;;
  *) die "unknown argument: $1 (use --uninstall or --manual)" ;;
esac

HAVE_GLAB=1
command -v glab >/dev/null 2>&1 || HAVE_GLAB=0
if ((!HAVE_GLAB && !UNINSTALL)); then
  echo "glab is not installed; nothing to do (see https://gitlab.com/gitlab-org/cli)"
  exit 0
fi
for cmd in kubectl curl jq python3; do
  command -v "$cmd" >/dev/null 2>&1 || die "required command not found: $cmd"
done

# Does the lab host's token in glab authenticate?
glab_token_works() {
  local tok code
  tok="$(glab config get token -h "$GITLAB_HOST" 2>/dev/null || true)"
  [[ -n "$tok" && -s "$GLAB_CA" ]] || return 1
  code="$(curl -sS -o /dev/null -w '%{http_code}' --cacert "$GLAB_CA" \
    --resolve "${GITLAB_HOST}:443:${NGINX_IP}" -H "PRIVATE-TOKEN: $tok" \
    "https://${GITLAB_HOST}/api/v4/user" 2>/dev/null || true)"
  [[ "$code" == 200 ]]
}

toolbox_rails() { # ruby code
  kubectl -n gitlab exec deployment/gitlab-toolbox -c toolbox -- gitlab-rails runner "$1" 2>/dev/null
}

revoke_token_in_gitlab() {
  [[ -f "$KUBECONFIG" ]] || return 0
  toolbox_rails "PersonalAccessToken.where(name: '${GLAB_TOKEN_NAME}', user: User.find_by_username('${GITLAB_ADMIN_USER}')).destroy_all" \
    >/dev/null || log "could not revoke token in GitLab (cluster unreachable?); revoke '${GLAB_TOKEN_NAME}' manually"
}

remove_host_from_config() {
  [[ -f "$GLAB_CONFIG" ]] || return 0
  python3 - "$GLAB_CONFIG" "$GITLAB_HOST" <<'PY'
import re, sys
path, host = sys.argv[1], sys.argv[2]
text = open(path).read()
# Drop only the "    <host>:" block (and its indented keys) under hosts:.
pat = re.compile(r'^    %s:\n(?:        .*\n)*' % re.escape(host), re.M)
new = pat.sub('', text)
if new != text:
    open(path, 'w').write(new)
PY
}

if ((UNINSTALL)); then
  log "removing $GITLAB_HOST from glab ($GLAB_DIR)"
  revoke_token_in_gitlab
  if ((HAVE_GLAB)) && glab config get token -h "$GITLAB_HOST" >/dev/null 2>&1; then
    glab auth logout --hostname "$GITLAB_HOST" >/dev/null 2>&1 || true
  fi
  remove_host_from_config   # also covers glab missing / settings logout leaves behind
  rm -f "$GLAB_CA"
  if [[ -f "$GLAB_CONFIG" ]] && grep -qF "$GITLAB_HOST" "$GLAB_CONFIG"; then
    echo "warning: $GITLAB_HOST is still mentioned in $GLAB_CONFIG; remove it by hand:" >&2
    echo "         ./scripts/install-glab-login.sh --manual" >&2
    exit 1
  fi
  echo "glab no longer has a login for $GITLAB_HOST; other hosts were not touched."
  exit 0
fi

[[ -f "$KUBECONFIG" ]] || die "missing $KUBECONFIG; run 'make talos-cluster' first"
kubectl -n gitlab get deployment/gitlab-toolbox >/dev/null 2>&1 || die "GitLab is not installed; run 'make gitlab' first"
getent hosts "$GITLAB_HOST" >/dev/null 2>&1 ||
  echo "warning: $GITLAB_HOST does not resolve on this machine; add '$NGINX_IP $GITLAB_HOST' to /etc/hosts for glab to work" >&2

mkdir -p "$GLAB_DIR"
[[ -s "$ROOT_CERT" ]] || { mkdir -p "$(dirname "$ROOT_CERT")"; curl -sk --max-time 10 "${STEPCA_URL}/roots.pem" -o "$ROOT_CERT"; }
[[ -s "$ROOT_CERT" ]] || die "missing step-ca root certificate"
install -m 0644 "$ROOT_CERT" "$GLAB_CA"

# One-time backup of glab's config before the first change.
if [[ -f "$GLAB_CONFIG" && ! -f "$GLAB_CONFIG.pre-lab-login" ]]; then
  cp -p "$GLAB_CONFIG" "$GLAB_CONFIG.pre-lab-login"
fi

"$script_dir/install-gitlab-admin.sh"

log "creating personal access token '$GLAB_TOKEN_NAME' for $GITLAB_ADMIN_USER"
scopes_rb="[$(printf "'%s'," $GLAB_TOKEN_SCOPES | sed 's/,$//')]"
token="$(toolbox_rails "
  user = User.find_by_username('${GITLAB_ADMIN_USER}')
  user.personal_access_tokens.where(name: '${GLAB_TOKEN_NAME}').destroy_all
  t = user.personal_access_tokens.create!(name: '${GLAB_TOKEN_NAME}', scopes: ${scopes_rb}, expires_at: ${GLAB_TOKEN_DAYS}.days.from_now)
  t.set_token(SecureRandom.hex(20))
  t.save!
  puts t.token
" | grep -E '^[A-Za-z0-9_-]{20,}$' | tail -1)"
[[ -n "$token" ]] || die "could not create a token for $GITLAB_ADMIN_USER (run: make gitlab-admin)"

log "configuring glab for $GITLAB_HOST"
glab config set ca_cert "$GLAB_CA" -h "$GITLAB_HOST" >/dev/null
glab config set api_protocol https -h "$GITLAB_HOST" >/dev/null
glab config set git_protocol https -h "$GITLAB_HOST" >/dev/null
printf '%s' "$token" | glab auth login --hostname "$GITLAB_HOST" --stdin >/dev/null

echo
glab_token_works || die "glab was configured but the token does not authenticate"
cat <<EOM
glab is logged in to https://${GITLAB_HOST} as ${GITLAB_ADMIN_USER}.

  Token:   '${GLAB_TOKEN_NAME}' (scopes: ${GLAB_TOKEN_SCOPES}, ${GLAB_TOKEN_DAYS} days)
  Config:  ${GLAB_CONFIG} (only the ${GITLAB_HOST} entry was added)
  Use:     glab repo list --hostname ${GITLAB_HOST}   |   GITLAB_HOST=${GITLAB_HOST} glab ...
  Remove:  make glab-logout   (manual steps: ./scripts/install-glab-login.sh --manual)
EOM
