#!/usr/bin/env bash
# Destroy all Talos VMs. No confirmation, no graceful shutdown.
set -Eeuo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root_dir="$(cd "$script_dir/.." && pwd)"

for env_file in "$root_dir/env.sample" "$root_dir/.env"; do
  if [[ -f "$env_file" ]]; then
    set -a
    # shellcheck disable=SC1090
    . "$env_file"
    set +a
  fi
done

PVE_HOST="${PVE_HOST:-pve1.lab.home.arpa}"
PVE_ROOT_USER="${PVE_ROOT_USER:-root}"
PVE_SSH_PORT="${PVE_SSH_PORT:-22}"

pve_ssh() {
  ssh -n -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 \
    -p "$PVE_SSH_PORT" "${PVE_ROOT_USER}@${PVE_HOST}" "$@"
}

mapfile -t vms < <(pve_ssh qm list | awk '$2 ~ /^talos(-(control|node))?[0-9]+$/ {print $1" "$2}')

for entry in "${vms[@]}"; do
  read -r id name <<<"$entry"
  [[ -n "${id:-}" ]] || continue

  pve_ssh "qm stop $id --skiplock 1" >/dev/null 2>&1 || true
  pve_ssh "qm destroy $id --purge 1 --destroy-unreferenced-disks 1 --skiplock 1" >/dev/null 2>&1 || true
  printf 'destroyed %s (%s)\n' "$name" "$id"
done
