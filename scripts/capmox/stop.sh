#!/usr/bin/env bash
# Stop all CAPMOX-managed VMs (members of the CAPMOX CAPI pool).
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
  status="$(pve_ssh "qm status $q_id" 2>/dev/null | awk '{print $2}' || true)"
  if [[ "$status" == "running" ]]; then
    log "stopping VM $id"
    pve_ssh "qm stop $q_id --skiplock 1" >/dev/null || warn "could not stop VM $id"
  else
    log "VM $id is not running (${status:-unknown})"
  fi
done
