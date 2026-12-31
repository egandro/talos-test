#!/usr/bin/env bash
# Destroy the per-node CAPMOX Talos templates and (unless --keep-image is given)
# the downloaded NoCloud image.
set -Eeuo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib.sh
. "$script_dir/../lib.sh"

FACTORY_URL="${TALOS_FACTORY_URL:-https://factory.talos.dev}"
TALOS_VERSION="${TALOS_VERSION:-v1.15.0}"
QEMU_GUEST_AGENT="${TALOS_QEMU_GUEST_AGENT:-true}"
CLUSTER_NAME="${CAPMOX_CLUSTER_NAME:-${TALOS_CLUSTER_NAME:-talos-test}}"
TEMPLATE_VMIDS="${TALOS_TEMPLATE_VMIDS:-pve1=9001 pve2=9002 pve3=9003}"
IMAGE_DIR="${TALOS_TEMPLATE_IMAGE_DIR:-/storage/talos-images}"
keep_image=false

while (($#)); do
  case "$1" in
    --keep-image)
      keep_image=true
      shift
      ;;
    -h|--help)
      cat <<EOF2
Usage: $(basename "$0") [--keep-image]

Destroy the CAPMOX template VMs ${TEMPLATE_VMIDS} and (unless --keep-image is
given) remove the downloaded Talos NoCloud image.
EOF2
      exit 0
      ;;
    *)
      die "unknown option: $1 (try --help)"
      ;;
  esac
done

declare -a nodes vmids
for pair in $TEMPLATE_VMIDS; do
  [[ "$pair" == *=* ]] || die "TALOS_TEMPLATE_VMIDS entries must be node=vmid pairs: $pair"
  node="${pair%%=*}"
  vmid="${pair#*=}"
  [[ "$vmid" =~ ^[0-9]+$ ]] || die "invalid template VMID for $node: $vmid"
  nodes+=("$node")
  vmids+=("$vmid")
done
((${#nodes[@]} > 0)) || die "TALOS_TEMPLATE_VMIDS is empty"

for idx in "${!nodes[@]}"; do
  node="${nodes[$idx]}"
  vmid="${vmids[$idx]}"
  q_vmid="$(printf '%q' "$vmid")"
  if pve_node_ssh "$node" "qm config $q_vmid >/dev/null 2>&1"; then
    existing_desc="$(pve_node_ssh "$node" "qm config $q_vmid" | sed -nE 's/^description: //p' | head -n1)"
    if [[ "$existing_desc" == CAPMOX\ cluster:* && "$existing_desc" != "CAPMOX cluster: $CLUSTER_NAME" ]]; then
      die "VM $vmid on $node belongs to ${existing_desc#CAPMOX cluster: }; refusing to destroy it for cluster $CLUSTER_NAME"
    fi
    log "destroying template VM $vmid on $node for cluster $CLUSTER_NAME"
    pve_node_ssh "$node" "qm stop $q_vmid --skiplock 1 >/dev/null 2>&1 || true; qm destroy $q_vmid --purge 1 --destroy-unreferenced-disks 1 --skiplock 1" ||
      die "could not destroy template VM $vmid on $node"
  else
    log "no VM with template VMID $vmid on $node"
  fi
done

if ! $keep_image; then
  TALOS_VERSION="$(talos_factory_version "$TALOS_VERSION" "$FACTORY_URL")"
  if is_true "$QEMU_GUEST_AGENT"; then
    extension_suffix="-qemu-guest-agent"
  else
    extension_suffix=""
  fi
  image_path="$IMAGE_DIR/talos-${TALOS_VERSION}-nocloud-amd64${extension_suffix}.raw.xz"
  q_image="$(printf '%q' "$image_path")"
  if pve_ssh "test -e $q_image" || pve_ssh "test -e $(printf '%q' "${image_path}.part")"; then
    log "removing image $image_path"
    pve_ssh "rm -f $q_image $(printf '%q' "${image_path}.part")"
  else
    log "image $image_path already absent"
  fi
fi
