#!/usr/bin/env bash
# Destroy all CAPMOX-managed VMs (members of the CAPMOX CAPI pool), across all Proxmox nodes.
# The base template is not touched; use 'make destroy-templates' for that.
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

  if [[ -n "$status" && "$status" != "stopped" ]]; then
    log "force-stopping VM $id on $node"
    pve_ssh "pvesh create /nodes/$q_node/qemu/$q_id/status/stop --skiplock 1 --overrule-shutdown 1" >/dev/null ||
      warn "could not force-stop VM $id on $node"
    for _ in $(seq 1 60); do
      status="$(pve_ssh "pvesh get /nodes/$q_node/qemu/$q_id/status/current --output-format json 2>/dev/null" |
        jq -r '.status // empty' 2>/dev/null || true)"
      [[ -z "$status" || "$status" == "stopped" ]] && break
      sleep 1
    done
    if [[ -n "$status" && "$status" != "stopped" ]]; then
      warn "VM $id on $node is still $status; skipping destroy"
      continue
    fi
  fi

  log "destroying VM $id on $node"
  pve_ssh "pvesh delete /nodes/$q_node/qemu/$q_id --purge 1 --destroy-unreferenced-disks 1 --skiplock 1" >/dev/null ||
    warn "could not destroy VM $id on $node"
  for _ in $(seq 1 30); do
    if ! pve_ssh "pvesh get /nodes/$q_node/qemu/$q_id/config --output-format json >/dev/null 2>&1"; then
      break
    fi
    sleep 1
  done
done
