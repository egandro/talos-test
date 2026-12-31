#!/usr/bin/env bash
# Stop all CAPMOX-managed VMs (members of the CAPMOX CAPI pool), across all Proxmox nodes.
set -Eeuo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib.sh
. "$script_dir/../lib.sh"

CAPMOX_CAPI_POOL="${CAPMOX_CAPI_POOL:-capi}"

pool_json="$(pve_ssh "pvesh get /pools/$(printf '%q' "$CAPMOX_CAPI_POOL") --output-format json 2>/dev/null" || true)"
[[ -n "$pool_json" ]] || die "pool $CAPMOX_CAPI_POOL not found on ${PVE_HOST} (run 'make pve-token' first)"
mapfile -t vms < <(jq -r '.members[]? | select(.type == "qemu") |
  [(.vmid // (.id | split("/")[1])), (.node // "")] | @tsv' <<<"$pool_json")

if ((${#vms[@]} == 0)); then
  log "no CAPMOX VMs in pool $CAPMOX_CAPI_POOL"
  exit 0
fi

resources_json=""
for entry in "${vms[@]}"; do
  IFS=$'\t' read -r id node <<<"$entry"
  [[ -n "$id" ]] || continue
  if [[ -z "$node" ]]; then
    if [[ -z "$resources_json" ]]; then
      resources_json="$(pve_ssh "pvesh get /cluster/resources --type vm --output-format json 2>/dev/null" || true)"
    fi
    node="$(jq -r --argjson id "$id" '.[] | select(.vmid == $id) | .node // empty' <<<"$resources_json" | head -n1)"
  fi
  [[ -n "$node" ]] || { warn "could not find Proxmox node for VM $id"; continue; }

  q_node="$(printf '%q' "$node")"
  q_id="$(printf '%q' "$id")"
  status="$(pve_ssh "pvesh get /nodes/$q_node/qemu/$q_id/status/current --output-format json 2>/dev/null" |
    jq -r '.status // empty' 2>/dev/null || true)"
  if [[ "$status" == "running" ]]; then
    log "force-stopping VM $id on $node"
    pve_ssh "pvesh create /nodes/$q_node/qemu/$q_id/status/stop --skiplock 1 --overrule-shutdown 1" >/dev/null ||
      warn "could not force-stop VM $id on $node"
  else
    log "VM $id on $node is not running (${status:-missing})"
  fi
done
