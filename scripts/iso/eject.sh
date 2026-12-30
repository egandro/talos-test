#!/usr/bin/env bash
# Eject the Talos ISO from every Talos VM (safe once Talos is installed to disk).
set -Eeuo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib.sh
. "$script_dir/../lib.sh"

PVE_HOST="${PVE_HOST:-pve1.lab.home.arpa}"
PVE_ROOT_USER="${PVE_ROOT_USER:-root}"
PVE_SSH_PORT="${PVE_SSH_PORT:-22}"

log() { printf '==> %s\n' "$*"; }

pve_ssh() {
  ssh -n -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 \
    -p "$PVE_SSH_PORT" "${PVE_ROOT_USER}@${PVE_HOST}" "$@"
}

while read -r id name; do
  [[ -n "${id:-}" ]] || continue
  cfg="$(pve_ssh qm config "$id")"
  if grep -q '^ide2:.*media=cdrom' <<<"$cfg" && ! grep -q '^ide2: none' <<<"$cfg"; then
    log "ejecting ISO from $name (VM $id)"
    pve_ssh qm set "$id" --ide2 none,media=cdrom --boot 'order=scsi0'
  fi
done < <(pve_ssh qm list | awk '$2 ~ /^talos-(control|node)[0-9]+$/ {print $1, $2}')
