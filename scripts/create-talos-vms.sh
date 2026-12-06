#!/usr/bin/env bash
# Create Talos VMs on the Proxmox node.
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
PVE_NODE="${PVE_NODE:-${PVE_HOST%%.*}}"
ISO_STORAGE="${TALOS_PVE_STORAGE:-shared}"
VM_STORAGE="${TALOS_VM_STORAGE:-shared}"
CONTROL_COUNT="${TALOS_CONTROL_COUNT:-2}"
CONTROL_CORES="${TALOS_CONTROL_CORES:-2}"
CONTROL_MEMORY="${TALOS_CONTROL_MEMORY_MB:-4096}"
CONTROL_DISK="${TALOS_CONTROL_DISK_GB:-32}"
NODE_COUNT="${TALOS_NODE_COUNT:-3}"
NODE_CORES="${TALOS_NODE_CORES:-2}"
NODE_MEMORY="${TALOS_NODE_MEMORY_MB:-4096}"
NODE_DISK="${TALOS_NODE_DISK_GB:-32}"
VM_ID_BASE="${TALOS_VM_ID_BASE:-200}"
BRIDGE_NAT="${TALOS_VM_BRIDGE_NAT:-vmbr0}"
BRIDGE_LAB="${TALOS_VM_BRIDGE_LAB:-vmbr1}"
VM_START="${TALOS_VM_START:-true}"
VM_START_AT_BOOT="${TALOS_VM_START_AT_BOOT:-false}"

log() { printf '==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

is_true() {
  case "${1,,}" in
    1|true|yes|y|on) return 0 ;;
    *) return 1 ;;
  esac
}

if is_true "$VM_START_AT_BOOT"; then
  VM_ONBOOT=1
else
  VM_ONBOOT=0
fi

pve_ssh() {
  ssh -n -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 \
    -p "$PVE_SSH_PORT" "${PVE_ROOT_USER}@${PVE_HOST}" "$@"
}

find_iso() {
  pve_ssh pvesm list "$ISO_STORAGE" --content iso |
    awk '{print $1}' |
    grep -E "^${ISO_STORAGE}:iso/talos-.*-metal-amd64.*\.iso$" |
    sort -V |
    tail -n1
}

iso_volid="$(find_iso || true)"
if [[ -z "$iso_volid" ]]; then
  log "no Talos ISO on '$ISO_STORAGE'; downloading one"
  "$script_dir/install-talos-iso.sh"
  iso_volid="$(find_iso || true)"
fi
[[ -n "$iso_volid" ]] || die "no Talos ISO found on '$ISO_STORAGE'"
log "using ISO $iso_volid"

create_vm() {
  local name="$1" id="$2" cores="$3" memory="$4" disk="$5" existing

  existing="$(pve_ssh qm list | awk -v n="$name" '$2 == n {print $1; exit}')"
  if [[ -n "$existing" ]]; then
    log "$name already exists (VM $existing); setting onboot=$VM_ONBOOT"
    pve_ssh qm set "$existing" --onboot "$VM_ONBOOT"
    return 0
  fi

  log "creating $name (VM $id)"
  pve_ssh "qm create $id --name $name --cpu host --cores $cores --memory $memory --balloon 0 --onboot $VM_ONBOOT --scsihw virtio-scsi-pci --scsi0 $VM_STORAGE:$disk --net0 virtio,bridge=$BRIDGE_NAT --net1 virtio,bridge=$BRIDGE_LAB --ide2 $iso_volid,media=cdrom --boot 'order=scsi0;ide2' --ostype l26 --agent enabled=1 --serial0 socket"

  if is_true "$VM_START"; then
    log "starting $name"
    pve_ssh qm start "$id"
  fi
}

next_id=$VM_ID_BASE
for ((i = 0; i < CONTROL_COUNT; i++)); do
  create_vm "talos-control$i" "$next_id" "$CONTROL_CORES" "$CONTROL_MEMORY" "$CONTROL_DISK"
  next_id=$((next_id + 1))
done

for ((i = 0; i < NODE_COUNT; i++)); do
  create_vm "talos-node$i" "$next_id" "$NODE_CORES" "$NODE_MEMORY" "$NODE_DISK"
  next_id=$((next_id + 1))
done

log "done"
