#!/usr/bin/env bash
# Show the CAPMOX base template, downloaded image and pool VMs.
set -Eeuo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib.sh
. "$script_dir/../lib.sh"

CLUSTER_NAME="${CAPMOX_CLUSTER_NAME:-${TALOS_CLUSTER_NAME:-talos-test}}"
TEMPLATE_VMID="${TALOS_TEMPLATE_VMID:-9000}"
TEMPLATE_POOL="${TALOS_TEMPLATE_POOL:-templates}"
CAPMOX_CAPI_POOL="${CAPMOX_CAPI_POOL:-capi}"
IMAGE_DIR="${TALOS_TEMPLATE_IMAGE_DIR:-/storage/talos-images}"

q_vmid="$(printf '%q' "$TEMPLATE_VMID")"
q_image_dir="$(printf '%q' "$IMAGE_DIR")"

if pve_ssh "qm config $q_vmid >/dev/null 2>&1"; then
  log "template VM $TEMPLATE_VMID for cluster $CLUSTER_NAME (${PVE_HOST})"
  pve_ssh "qm config $q_vmid" | grep -E '^(name|description|template|scsihw|scsi0|memory|cores|agent|tags|pool):' || true
else
  log "no VM with template VMID $TEMPLATE_VMID on ${PVE_HOST}"
fi

if pve_ssh "test -d $q_image_dir"; then
  log "downloaded images (${PVE_HOST}:${IMAGE_DIR})"
  pve_ssh "ls -lh $q_image_dir" | sed -n '1,$p'
fi

log "VMs in pool $CAPMOX_CAPI_POOL"
pool_json="$(pve_ssh "pvesh get /pools/$(printf '%q' "$CAPMOX_CAPI_POOL") --output-format json 2>/dev/null" || true)"
if [[ -n "$pool_json" ]]; then
  jq -r '.members[]? | select(.type == "qemu") | [(.vmid // (.id | split("/")[1]) | tostring), (.vmname // .name // "-")] | @tsv' <<<"$pool_json" |
    awk 'BEGIN { printf "%-10s %s\n", "VMID", "NAME" } { printf "%-10s %s\n", $1, $2 }'
else
  echo "  (pool not found or empty)"
fi
