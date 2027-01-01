#!/usr/bin/env bash
# Show the per-node CAPMOX Talos templates, downloaded image and pool VMs.
set -Eeuo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib.sh
. "$script_dir/../lib.sh"

CLUSTER_NAME="${CAPMOX_CLUSTER_NAME:-${TALOS_CLUSTER_NAME:-talos-test}}"
TEMPLATE_VMIDS="${TALOS_TEMPLATE_VMIDS:-pve1=9001 pve2=9002 pve3=9003}"
TEMPLATE_STORAGE="${TALOS_TEMPLATE_STORAGE:-local-zfs}"
TEMPLATE_POOL="${TALOS_TEMPLATE_POOL:-templates}"
CAPMOX_CAPI_POOL="${CAPMOX_CAPI_POOL:-capi}"
IMAGE_DIR="${TALOS_TEMPLATE_IMAGE_DIR:-/storage/talos-images}"

declare -a nodes vmids
for pair in $TEMPLATE_VMIDS; do
  [[ "$pair" == *=* ]] || die "TALOS_TEMPLATE_VMIDS entries must be node=vmid pairs: $pair"
  nodes+=("${pair%%=*}")
  vmids+=("${pair#*=}")
done
((${#nodes[@]} > 0)) || die "TALOS_TEMPLATE_VMIDS is empty"

for idx in "${!nodes[@]}"; do
  node="${nodes[$idx]}"
  vmid="${vmids[$idx]}"
  q_vmid="$(printf '%q' "$vmid")"
  if pve_node_ssh "$node" "qm config $q_vmid >/dev/null 2>&1"; then
    log "template VM $vmid for cluster $CLUSTER_NAME on $node (storage $TEMPLATE_STORAGE)"
    pve_node_ssh "$node" "qm config $q_vmid" | grep -E '^(name|description|template|scsihw|scsi0|memory|cores|cpulimit|cpu|agent|tags|pool):' || true
  else
    log "no template VM $vmid on $node (expected for cluster $CLUSTER_NAME)"
  fi
done

log "downloaded images (${PVE_HOST}:${IMAGE_DIR})"
if pve_ssh "test -d $(printf '%q' "$IMAGE_DIR")"; then
  pve_ssh "ls -lh $(printf '%q' "$IMAGE_DIR")" | sed -n '1,$p'
fi

log "VMs in pool $CAPMOX_CAPI_POOL"
pool_json="$(pve_ssh "pvesh get /pools/$(printf '%q' "$CAPMOX_CAPI_POOL") --output-format json 2>/dev/null" || true)"
if [[ -n "$pool_json" ]]; then
  jq -r '.members[]? | select(.type == "qemu") | [(.vmid // (.id | split("/")[1]) | tostring), (.vmname // .name // "-")] | @tsv' <<<"$pool_json" |
    awk 'BEGIN { printf "%-10s %s\n", "VMID", "NAME" } { printf "%-10s %s\n", $1, $2 }'
else
  echo "  (pool not found or empty)"
fi
