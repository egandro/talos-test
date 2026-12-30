#!/usr/bin/env bash
# Generate the private clusterctl config from the environment.
set -Eeuo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
. "$script_dir/common.sh"

for var in PROXMOX_TOKEN PROXMOX_SECRET; do
  [[ -n "${!var:-}" ]] || die "$var is not set (add it to the root .env or capmox-bootstrap/.env)"
done
api_url="${CAPMOX_PROXMOX_URL:-$PROXMOX_URL}"
[[ -n "$api_url" ]] || die "PROXMOX_URL / CAPMOX_PROXMOX_URL is not set"

ensure_state_dir
umask 077

yaml_quote() {
  python3 -c 'import json, sys; print(json.dumps(sys.argv[1]))' "$1"
}

{
  printf 'PROXMOX_URL: %s\n' "$(yaml_quote "$api_url")"
  printf 'PROXMOX_TOKEN: %s\n' "$(yaml_quote "$PROXMOX_TOKEN")"
  printf 'PROXMOX_SECRET: %s\n' "$(yaml_quote "$PROXMOX_SECRET")"
  printf 'PROXMOX_SOURCENODE: %s\n' "$(yaml_quote "$PROXMOX_SOURCENODE")"
  printf 'TEMPLATE_VMID: %s\n' "$(yaml_quote "$TEMPLATE_VMID")"
} >"$CLUSTERCTL_CONFIG"
chmod 600 "$CLUSTERCTL_CONFIG"
log "wrote $CLUSTERCTL_CONFIG"
