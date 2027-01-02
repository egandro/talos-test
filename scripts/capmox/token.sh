#!/usr/bin/env bash
# Create the Proxmox user, API token and ACLs used by CAPMOX.
# The token secret is written to the gitignored .env file.
set -Eeuo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib.sh
. "$script_dir/../lib.sh"

DELETE=false
while (($#)); do
  case "$1" in
    --delete)
      DELETE=true
      shift
      ;;
    -h|--help)
      cat <<EOF
Usage: $(basename "$0") [--delete]

Create the CAPMOX Proxmox API user/token and store the credentials in
${ROOT_DIR}/.env. --delete removes the token and user again.
EOF
      exit 0
      ;;
    *)
      die "unknown option: $1 (try --help)"
      ;;
  esac
done

CAPMOX_PVE_USER="${CAPMOX_PVE_USER:-capmox@pve}"
CAPMOX_PVE_TOKEN="${CAPMOX_PVE_TOKEN:-capi}"
CAPMOX_CAPI_POOL="${CAPMOX_CAPI_POOL:-capi}"
TALOS_TEMPLATE_POOL="${TALOS_TEMPLATE_POOL:-templates}"
TALOS_TEMPLATE_STORAGE="${TALOS_TEMPLATE_STORAGE:-local-zfs}"
CAPMOX_DATASTORES="${CAPMOX_DATASTORES:-$TALOS_TEMPLATE_STORAGE local-zfs local}"
CAPMOX_BRIDGES="${CAPMOX_BRIDGES:-vmbr0 vmbr1 vmbr2 vmbr3 vmbr4}"
PROXMOX_URL="${PROXMOX_URL:-https://${PVE_HOST}:8006}"
PROXMOX_SOURCENODE="${PROXMOX_SOURCENODE:-${PVE_NODE:-${PVE_HOST%%.*}}}"
TALOS_TEMPLATE_VMIDS="${TALOS_TEMPLATE_VMIDS:-pve1=9001 pve2=9002 pve3=9003}"

for cmd in ssh jq curl; do
  command -v "$cmd" >/dev/null 2>&1 || die "required command not found: $cmd"
done

q_user="$(printf '%q' "$CAPMOX_PVE_USER")"
q_token="$(printf '%q' "$CAPMOX_PVE_TOKEN")"

if $DELETE; then
  log "removing CAPMOX token ${CAPMOX_PVE_USER}!${CAPMOX_PVE_TOKEN}"
  pve_ssh "pveum user token remove $q_user $q_token" >/dev/null 2>&1 || true
  pve_ssh "pveum user delete $q_user" >/dev/null 2>&1 || true
  log "removed Proxmox token/user (roles, pools and .env were left unchanged)"
  exit 0
fi

pve_ssh "pveum version >/dev/null 2>&1 || pvesh get /version >/dev/null 2>&1" ||
  die "cannot run pveum on ${PVE_HOST}"

ensure_role() {
  local role="$1" privs="$2" q_role q_privs
  if ! pve_ssh "pveum role list --output-format json" | jq -e --arg r "$role" '.[] | select(.roleid == $r)' >/dev/null; then
    q_role="$(printf '%q' "$role")"
    q_privs="$(printf '%q' "$privs")"
    log "creating Proxmox role $role"
    pve_ssh "pveum role add $q_role --privs $q_privs" >/dev/null
  fi
}

ensure_pool() {
  local pool="$1" q_pool
  if ! pve_ssh "pveum pool list --output-format json" | jq -e --arg p "$pool" '.[] | select(.poolid == $p)' >/dev/null; then
    q_pool="$(printf '%q' "$pool")"
    log "creating Proxmox pool $pool"
    pve_ssh "pveum pool add $q_pool" >/dev/null
  fi
}

acl() {
  local path="$1" user="$2" role="$3" propagate="$4"
  pve_ssh "pveum acl modify $(printf '%q' "$path") --users $q_user --roles $(printf '%q' "$role") --propagate $propagate" >/dev/null
}

ensure_role CAPMOXAudit "Sys.Audit"
ensure_pool "$CAPMOX_CAPI_POOL"
ensure_pool "$TALOS_TEMPLATE_POOL"

if ! pve_ssh "pveum user list --output-format json" | jq -e --arg u "$CAPMOX_PVE_USER" '.[] | select(.userid == $u)' >/dev/null; then
  log "creating Proxmox user $CAPMOX_PVE_USER"
  pve_ssh "pveum user add $q_user --comment $(printf '%q' 'CAPMOX (Cluster API provider for Proxmox)')" >/dev/null
fi

log "granting CAPMOX Proxmox ACLs"
acl / "$CAPMOX_PVE_USER" CAPMOXAudit 0
acl /nodes "$CAPMOX_PVE_USER" CAPMOXAudit 1
acl "/pool/$CAPMOX_CAPI_POOL" "$CAPMOX_PVE_USER" PVEVMAdmin 0
acl "/pool/$TALOS_TEMPLATE_POOL" "$CAPMOX_PVE_USER" PVETemplateUser 0
for storage in $CAPMOX_DATASTORES; do
  acl "/storage/$storage" "$CAPMOX_PVE_USER" PVEDatastoreAdmin 0
done
for bridge in $CAPMOX_BRIDGES; do
  acl "/sdn/zones/localnetwork/$bridge" "$CAPMOX_PVE_USER" PVESDNUser 0
done

log "creating Proxmox API token ${CAPMOX_PVE_USER}!${CAPMOX_PVE_TOKEN}"
pve_ssh "pveum user token remove $q_user $q_token" >/dev/null 2>&1 || true
token_json="$(pve_ssh "pveum user token add $q_user $q_token --privsep 0 --output-format json")" ||
  die "could not create Proxmox API token"
secret="$(jq -r '.value // empty' <<<"$token_json")"
[[ -n "$secret" ]] || die "Proxmox did not return a token value: $token_json"
token_id="${CAPMOX_PVE_USER}!${CAPMOX_PVE_TOKEN}"

set_env_var() {
  local key="$1" value="$2" file="$ROOT_DIR/.env" tmp
  tmp="$(mktemp "${file}.XXXXXX")"
  chmod 600 "$tmp"
  if [[ -f "$file" ]]; then
    awk -v key="$key" -v val="$value" '
      BEGIN { found = 0 }
      index($0, key "=") == 1 { print key "=" val; found = 1; next }
      { print }
      END { if (!found) print key "=" val }
    ' "$file" >"$tmp"
  else
    printf '%s=%s\n' "$key" "$value" >"$tmp"
  fi
  mv "$tmp" "$file"
  chmod 600 "$file"
}

set_env_var PROXMOX_URL "$PROXMOX_URL"
set_env_var PROXMOX_TOKEN "$token_id"
set_env_var PROXMOX_SECRET "$secret"
set_env_var PROXMOX_SOURCENODE "$PROXMOX_SOURCENODE"
set_env_var TALOS_TEMPLATE_VMIDS "$TALOS_TEMPLATE_VMIDS"

version=""
version="$(curl -sk --max-time 10 \
  -H "Authorization: PVEAPIToken=${token_id}=${secret}" \
  "${PROXMOX_URL%/}/api2/json/version" | jq -r '.data.version // empty' 2>/dev/null || true)"
if [[ -n "$version" ]]; then
  log "verified Proxmox API token (Proxmox $version)"
else
  warn "could not verify ${PROXMOX_URL} with the new token; check PROXMOX_URL and API reachability"
fi

cat <<EOF

CAPMOX Proxmox API credentials saved to ${ROOT_DIR}/.env (mode 600)
  PROXMOX_URL:        ${PROXMOX_URL}
  PROXMOX_TOKEN:      ${token_id}
  PROXMOX_SECRET:     <stored in .env>
  PROXMOX_SOURCENODE:     ${PROXMOX_SOURCENODE}
  TALOS_TEMPLATE_VMIDS:   ${TALOS_TEMPLATE_VMIDS}
EOF
