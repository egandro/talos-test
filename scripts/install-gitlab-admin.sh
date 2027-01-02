#!/usr/bin/env bash
# Create (or update) a dedicated GitLab administrator for the lab, so day-to-day
# tooling such as glab does not need the built-in root account.
#
#   install-gitlab-admin.sh              create/update the admin user (idempotent;
#                                        re-running resets its password and admin flag)
#   install-gitlab-admin.sh --uninstall  delete the user again
#
# Settings (env.sample / .env):
#   GITLAB_ADMIN_USER      default labadmin
#   GITLAB_ADMIN_EMAIL     default <user>@<LAB_DOMAIN>
#   GITLAB_ADMIN_NAME      default "Lab Admin"
#   GITLAB_ADMIN_PASSWORD  default: the GitLab root password (GITLAB_ROOT_PASSWORD)
#   GITLAB_ADMIN_AUTHORIZED_KEY  authorized_keys-style file; every public key in it is
#                          added to the user as a GitLab SSH key (same convention as
#                          PROXMOX_AUTHORIZED_KEY in ../proxmox-docker-testing).
#                          Default: that project's PROXMOX_AUTHORIZED_KEY, else
#                          $HOME/.ssh/authorized_keys. Missing/empty file = skipped.
# Works on the lab GitLab only; the host is checked against LAB_DOMAIN.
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
GITLAB_HOST="${GITLAB_HOST:-gitlab.${LAB_DOMAIN}}"
NGINX_IP="${OFFICE_INGRESS_IP:?set OFFICE_INGRESS_IP in config/network.env}"
STEPCA_URL="${STEPCA_URL:?set STEPCA_URL in config/network.env}"
GITLAB_ADMIN_USER="${GITLAB_ADMIN_USER:-labadmin}"
GITLAB_ADMIN_EMAIL="${GITLAB_ADMIN_EMAIL:-${GITLAB_ADMIN_USER}@${LAB_DOMAIN}}"
GITLAB_ADMIN_NAME="${GITLAB_ADMIN_NAME:-Lab Admin}"
GITLAB_ADMIN_PASSWORD="${GITLAB_ADMIN_PASSWORD:-${GITLAB_ROOT_PASSWORD:-LabGit2026!}}"

# Same key file the Proxmox test lab uses, unless overridden. Only that one
# variable is read from the other project's .env (it holds other secrets too).
if [[ -z "${GITLAB_ADMIN_AUTHORIZED_KEY:-}" ]]; then
  GITLAB_ADMIN_AUTHORIZED_KEY="${PROXMOX_AUTHORIZED_KEY:-}"
  other_env="$root_dir/../proxmox-docker-testing/.env"
  if [[ -z "$GITLAB_ADMIN_AUTHORIZED_KEY" && -f "$other_env" ]]; then
    GITLAB_ADMIN_AUTHORIZED_KEY="$(sed -n 's/^PROXMOX_AUTHORIZED_KEY=//p' "$other_env" | tail -1 | tr -d "\"'")"
    GITLAB_ADMIN_AUTHORIZED_KEY="${GITLAB_ADMIN_AUTHORIZED_KEY//\$HOME/$HOME}"
  fi
  GITLAB_ADMIN_AUTHORIZED_KEY="${GITLAB_ADMIN_AUTHORIZED_KEY:-$HOME/.ssh/authorized_keys}"
fi

CLUSTER_DIR="$root_dir/cluster"
export KUBECONFIG="$CLUSTER_DIR/kubeconfig"
ROOT_CERT="$CLUSTER_DIR/rendered/step-ca-roots.pem"
TMP_TOKEN_NAME="gitlab-admin-setup"

log() { printf '==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

UNINSTALL=0
case "${1:-}" in
  "") ;;
  --uninstall) UNINSTALL=1 ;;
  *) die "unknown argument: $1 (use --uninstall)" ;;
esac

# Lab only; and never the built-in root account.
[[ "$GITLAB_HOST" == *".${LAB_DOMAIN}" && "$GITLAB_HOST" != *keepit.com* ]] ||
  die "refusing to run against $GITLAB_HOST: not a host under .$LAB_DOMAIN"
[[ "$GITLAB_ADMIN_USER" =~ ^[a-z][a-z0-9_-]*$ && "$GITLAB_ADMIN_USER" != root ]] ||
  die "GITLAB_ADMIN_USER must be a lowercase username other than 'root': $GITLAB_ADMIN_USER"
if ((!UNINSTALL)); then
  ((${#GITLAB_ADMIN_PASSWORD} >= 8)) || die "GITLAB_ADMIN_PASSWORD must be at least 8 characters"
  [[ "${GITLAB_ADMIN_PASSWORD,,}" != *"${GITLAB_ADMIN_USER,,}"* ]] ||
    die "GitLab rejects passwords containing the username '$GITLAB_ADMIN_USER'"
fi

for cmd in kubectl curl jq; do
  command -v "$cmd" >/dev/null 2>&1 || die "required command not found: $cmd"
done
[[ -f "$KUBECONFIG" ]] || die "missing $KUBECONFIG; run 'make talos-cluster' first"
kubectl -n gitlab get deployment/gitlab-toolbox >/dev/null 2>&1 || die "GitLab is not installed; run 'make gitlab' first"

mkdir -p "$(dirname "$ROOT_CERT")"
[[ -s "$ROOT_CERT" ]] || curl -sk --max-time 10 "${STEPCA_URL}/roots.pem" -o "$ROOT_CERT"
[[ -s "$ROOT_CERT" ]] || die "missing step-ca root certificate"

admin_pat=""
cleanup() {
  [[ -n "$admin_pat" ]] || return 0
  kubectl -n gitlab exec deployment/gitlab-toolbox -c toolbox -- gitlab-rails runner \
    "PersonalAccessToken.where(name: '${TMP_TOKEN_NAME}').destroy_all" >/dev/null 2>&1 || true
}
trap cleanup EXIT

log "creating temporary API token (revoked on exit)"
admin_pat="$(kubectl -n gitlab exec deployment/gitlab-toolbox -c toolbox -- gitlab-rails runner "
  root = User.find_by_username('root')
  root.personal_access_tokens.where(name: '${TMP_TOKEN_NAME}').destroy_all
  t = root.personal_access_tokens.create!(name: '${TMP_TOKEN_NAME}', scopes: ['api'], expires_at: 1.day.from_now)
  t.set_token(SecureRandom.hex(20))
  t.save!
  puts t.token
" 2>/dev/null | grep -E '^[A-Za-z0-9_-]{20,}$' | tail -1)"
[[ -n "$admin_pat" ]] || die "could not create a temporary API token (is the root user present?)"

api() { # method path [curl args...]
  local method="$1" path="$2"
  shift 2
  curl -sS --cacert "$ROOT_CERT" --resolve "${GITLAB_HOST}:443:${NGINX_IP}" \
    -X "$method" -H "PRIVATE-TOKEN: ${admin_pat}" "$@" "https://${GITLAB_HOST}/api/v4${path}"
}

existing="$(api GET "/users?username=${GITLAB_ADMIN_USER}" | jq -c '.[0] // empty')"
uid=""
[[ -z "$existing" ]] || uid="$(jq -r '.id' <<<"$existing")"

if ((UNINSTALL)); then
  if [[ -z "$uid" ]]; then
    echo "user '$GITLAB_ADMIN_USER' does not exist; nothing to do."
    exit 0
  fi
  log "deleting user $GITLAB_ADMIN_USER (id $uid)"
  code="$(api DELETE "/users/$uid" -o /dev/null -w '%{http_code}')"
  [[ "$code" =~ ^(200|202|204)$ ]] || die "could not delete user (HTTP $code)"
  echo "user '$GITLAB_ADMIN_USER' deleted. (Any glab login for it: make glab-logout)"
  exit 0
fi

if [[ -z "$uid" ]]; then
  log "creating admin user $GITLAB_ADMIN_USER <$GITLAB_ADMIN_EMAIL>"
  resp="$(api POST /users \
    --data-urlencode "username=${GITLAB_ADMIN_USER}" \
    --data-urlencode "email=${GITLAB_ADMIN_EMAIL}" \
    --data-urlencode "name=${GITLAB_ADMIN_NAME}" \
    --data-urlencode "password=${GITLAB_ADMIN_PASSWORD}" \
    --data-urlencode "admin=true" \
    --data-urlencode "skip_confirmation=true" \
    --data-urlencode "projects_limit=100000")"
  uid="$(jq -r '.id // empty' <<<"$resp")"
  [[ -n "$uid" ]] || die "could not create user: $(jq -r '.message // .error // .' <<<"$resp")"
else
  log "user $GITLAB_ADMIN_USER exists (id $uid); resetting password and admin flag"
  resp="$(api PUT "/users/$uid" \
    --data-urlencode "password=${GITLAB_ADMIN_PASSWORD}" \
    --data-urlencode "admin=true" \
    --data-urlencode "skip_reconfirmation=true")"
  [[ "$(jq -r '.id // empty' <<<"$resp")" == "$uid" ]] || die "could not update user: $(jq -r '.message // .error // .' <<<"$resp")"
fi

# GitLab treats a password set through the admin API as temporary and expires
# it almost immediately ("403 Your password expired" on every API call, which
# would break glab). This is a lab account with a managed password, so clear it.
kubectl -n gitlab exec deployment/gitlab-toolbox -c toolbox -- gitlab-rails runner \
  "User.find_by_username('${GITLAB_ADMIN_USER}').update_columns(password_expires_at: nil, password_automatically_set: false)" \
  >/dev/null 2>&1 || die "could not clear the password expiry for $GITLAB_ADMIN_USER"

# --- SSH keys: add every public key from the authorized_keys file (idempotent)
keys_added=0 keys_present=0 keys_failed=0
if [[ -s "$GITLAB_ADMIN_AUTHORIZED_KEY" ]]; then
  log "adding SSH keys from $GITLAB_ADMIN_AUTHORIZED_KEY"
  keys_resp="$(api GET "/users/$uid/keys?per_page=100")" || die "could not list SSH keys of $GITLAB_ADMIN_USER (API call failed)"
  jq -e 'type == "array"' <<<"$keys_resp" >/dev/null 2>&1 ||
    die "could not list SSH keys of $GITLAB_ADMIN_USER: $(jq -r '.message // .error // .' <<<"$keys_resp" 2>/dev/null | head -c 300)"
  existing_keys="$(jq -r '.[].key' <<<"$keys_resp" | awk '{print $1" "$2}')"
  n=0
  # Normalise each line to "<type> <base64> [comment]", dropping leading
  # authorized_keys options; ignore comments and blank lines.
  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    n=$((n + 1))
    material="${line%% *} $(cut -d' ' -f2 <<<"$line")"
    if grep -qxF -- "$material" <<<"$existing_keys"; then
      keys_present=$((keys_present + 1))
      continue
    fi
    comment="$(cut -d' ' -f3- <<<"$line")"
    code="$(api POST "/users/$uid/keys" -o /dev/null -w '%{http_code}' \
      --data-urlencode "title=${comment:-authorized-key-$n}" \
      --data-urlencode "key=${line}")"
    if [[ "$code" == 201 ]]; then
      keys_added=$((keys_added + 1))
    else
      keys_failed=$((keys_failed + 1))
      echo "warning: could not add key #$n (${comment:-no comment}): HTTP $code (already used by another GitLab user?)" >&2
    fi
  done < <(awk '
    /^[[:space:]]*(#|$)/ { next }
    { for (i = 1; i <= NF; i++) if ($i ~ /^(ssh-|ecdsa-|sk-)/ && (i + 1) <= NF) {
        out = $i " " $(i + 1); for (j = i + 2; j <= NF; j++) out = out " " $j; print out; next } }
  ' "$GITLAB_ADMIN_AUTHORIZED_KEY")
else
  echo "note: no authorized keys file at '$GITLAB_ADMIN_AUTHORIZED_KEY'; skipping SSH keys (set GITLAB_ADMIN_AUTHORIZED_KEY)" >&2
fi

state="$(api GET "/users/$uid" | jq -r '"admin=\(.is_admin) state=\(.state)"')"
[[ "$state" == "admin=true state=active" ]] || die "unexpected user state: $state"

cat <<EOM

GitLab admin user is ready ($state).

  User:      ${GITLAB_ADMIN_USER}
  Email:     ${GITLAB_ADMIN_EMAIL}
  Password:  same as GITLAB_ROOT_PASSWORD (unless GITLAB_ADMIN_PASSWORD is set)
  Login:     https://${GITLAB_HOST}
  SSH keys:  ${keys_added} added, ${keys_present} already present, ${keys_failed} failed (from ${GITLAB_ADMIN_AUTHORIZED_KEY})
  Remove:    ./scripts/install-gitlab-admin.sh --uninstall
EOM
