#!/usr/bin/env bash
# Destroy all CAPMOX-managed VMs (members of the CAPMOX CAPI pool).
# The base template is not touched; use 'make destroy-template' for that.
set -Eeuo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib.sh
. "$script_dir/../lib.sh"

CAPMOX_CAPI_POOL="${CAPMOX_CAPI_POOL:-capi}"
q_pool="$(printf '%q' "$CAPMOX_CAPI_POOL")"

pool_json="$(pve_ssh "pvesh get /pools/$q_pool --output-format json 2>/dev/null" || true)"
[[ -n "$pool_json" ]] || die "pool $CAPMOX_CAPI_POOL not found on ${PVE_HOST} (run 'make token' first)"
mapfile -t vms < <(jq -r '.members[]? | select(.type == "qemu") | (.vmid // (.id | split("/")[1]))' <<<"$pool_json")

if ((${#vms[@]} == 0)); then
  log "no CAPMOX VMs in pool $CAPMOX_CAPI_POOL"
  exit 0
fi

for id in "${vms[@]}"; do
  [[ -n "$id" ]] || continue
  q_id="$(printf '%q' "$id")"
  log "destroying VM $id"
  pve_ssh "qm stop $q_id --skiplock 1 >/dev/null 2>&1 || true; qm destroy $q_id --purge 1 --destroy-unreferenced-disks 1 --skiplock 1" ||
    warn "could not destroy VM $id"
done
