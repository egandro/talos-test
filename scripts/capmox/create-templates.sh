#!/usr/bin/env bash
# Create reusable Talos NoCloud Proxmox VM templates, one per PVE node on
# that node's local storage (default pve1=9001 pve2=9002 pve3=9003).
set -Eeuo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib.sh
. "$script_dir/../lib.sh"

FACTORY_URL="${TALOS_FACTORY_URL:-https://factory.talos.dev}"
TALOS_VERSION="${TALOS_VERSION:-v1.15.0}"
QEMU_GUEST_AGENT="${TALOS_QEMU_GUEST_AGENT:-true}"
CLUSTER_NAME="${CAPMOX_CLUSTER_NAME:-${TALOS_CLUSTER_NAME:-talos-test}}"
TEMPLATE_VMIDS="${TALOS_TEMPLATE_VMIDS:-pve1=9001 pve2=9002 pve3=9003}"
TEMPLATE_STORAGE="${TALOS_TEMPLATE_STORAGE:-local-zfs}"
TEMPLATE_CORES="${TALOS_TEMPLATE_CORES:-2}"
TEMPLATE_MEMORY="${TALOS_TEMPLATE_MEMORY_MB:-2048}"
TEMPLATE_CPULIMIT="${TALOS_TEMPLATE_CPULIMIT:-0}"
TEMPLATE_POOL="${TALOS_TEMPLATE_POOL:-templates}"
TEMPLATE_TAGS="${TALOS_TEMPLATE_TAGS:-capi,talos,template,qemu}"
TEMPLATE_NAME_BASE="${TALOS_TEMPLATE_NAME:-}"
IMAGE_DIR="${TALOS_TEMPLATE_IMAGE_DIR:-/storage/talos-images}"

force=false

usage() {
  cat <<EOF2
Usage: $(basename "$0") [options]

Create one Talos NoCloud Proxmox VM template per PVE node on its local storage:
  $TEMPLATE_VMIDS

Options:
  --version <vX.Y.Z|latest>   Talos version (default: ${TALOS_VERSION})
  --with-qemu-guest-agent     Include siderolabs/qemu-guest-agent
  --no-qemu-guest-agent       Do not include qemu-guest-agent
  --force                     Replace existing templates with these VMIDs
  -h, --help                  Show this help
EOF2
}

while (($#)); do
  case "$1" in
    --version)
      (($# >= 2)) || die "--version requires a value"
      TALOS_VERSION="$2"
      shift 2
      ;;
    --with-qemu-guest-agent)
      QEMU_GUEST_AGENT=true
      shift
      ;;
    --no-qemu-guest-agent)
      QEMU_GUEST_AGENT=false
      shift
      ;;
    --force)
      force=true
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      die "unknown option: $1 (try --help)"
      ;;
  esac
done

for cmd in curl jq ssh; do
  command -v "$cmd" >/dev/null 2>&1 || die "required command not found: $cmd"
done

declare -a nodes vmids
for pair in $TEMPLATE_VMIDS; do
  [[ "$pair" == *=* ]] || die "TALOS_TEMPLATE_VMIDS entries must be node=vmid pairs: $pair"
  node="${pair%%=*}"
  vmid="${pair#*=}"
  [[ "$vmid" =~ ^[0-9]+$ ]] || die "invalid template VMID for $node: $vmid"
  for existing in "${vmids[@]}"; do
    [[ "$existing" != "$vmid" ]] || die "duplicate template VMID $vmid"
  done
  nodes+=("$node")
  vmids+=("$vmid")
done
((${#nodes[@]} > 0)) || die "TALOS_TEMPLATE_VMIDS is empty"

[[ "$TEMPLATE_CPULIMIT" =~ ^[0-9]+([.][0-9]+)?$ ]] || die "invalid TALOS_TEMPLATE_CPULIMIT: $TEMPLATE_CPULIMIT"
awk -v v="$TEMPLATE_CPULIMIT" 'BEGIN { exit !(v >= 0 && v <= 128) }' || die "TALOS_TEMPLATE_CPULIMIT must be 0-128"

TALOS_VERSION="$(talos_factory_version "$TALOS_VERSION" "$FACTORY_URL")"

if is_true "$QEMU_GUEST_AGENT"; then
  extension_suffix="-qemu-guest-agent"
  default_name="${CLUSTER_NAME}-talos-nocloud-qemu-${TALOS_VERSION}"
else
  extension_suffix=""
  default_name="${CLUSTER_NAME}-talos-nocloud-${TALOS_VERSION}"
fi
image_name="talos-${TALOS_VERSION}-nocloud-amd64${extension_suffix}.raw.xz"
image_path="$IMAGE_DIR/$image_name"

if ! pve_ssh "test -s $(printf '%q' "$image_path")"; then
  log "image $image_path not found; downloading it first"
  download_args=(--version "$TALOS_VERSION")
  if ! is_true "$QEMU_GUEST_AGENT"; then
    download_args+=(--no-qemu-guest-agent)
  else
    download_args+=(--with-qemu-guest-agent)
  fi
  "$script_dir/download.sh" "${download_args[@]}"
fi
pve_ssh "test -s $(printf '%q' "$image_path")" || die "missing Talos NoCloud image: $image_path"

for idx in "${!nodes[@]}"; do
  node="${nodes[$idx]}"
  vmid="${vmids[$idx]}"
  if [[ -n "$TEMPLATE_NAME_BASE" ]]; then
    template_name="${TEMPLATE_NAME_BASE}-${node}"
  else
    template_name="${default_name}"
  fi
  description="CAPMOX cluster: ${CLUSTER_NAME}"
  q_vmid="$(printf '%q' "$vmid")"
  q_name="$(printf '%q' "$template_name")"
  q_desc="$(printf '%q' "$description")"
  q_storage="$(printf '%q' "$TEMPLATE_STORAGE")"
  q_tags="$(printf '%q' "$TEMPLATE_TAGS")"
  q_pool="$(printf '%q' "$TEMPLATE_POOL")"
  q_image="$(printf '%q' "$image_path")"
  q_tmp_raw="$(printf '%q' "$IMAGE_DIR/.talos-template-${vmid}.raw")"

  echo
  log "=== $node: template VM $vmid on $TEMPLATE_STORAGE ==="

  if pve_node_ssh "$node" "qm config $q_vmid >/dev/null 2>&1"; then
    existing_desc="$(pve_node_ssh "$node" "qm config $q_vmid" | sed -nE 's/^description: //p' | head -n1)"
    if [[ "$existing_desc" == CAPMOX\ cluster:* && "$existing_desc" != "$description" ]]; then
      die "VM $vmid on $node belongs to ${existing_desc#CAPMOX cluster: }; refusing to use it for cluster $CLUSTER_NAME"
    fi
    if $force; then
      log "replacing existing VM $vmid on $node"
      pve_node_ssh "$node" "qm stop $q_vmid --skiplock 1 >/dev/null 2>&1 || true; qm destroy $q_vmid --purge 1 --destroy-unreferenced-disks 1 --skiplock 1" ||
        die "could not destroy existing VM $vmid on $node"
    else
      log "VM $vmid already exists on $node (use --force to replace it)"
      pve_node_ssh "$node" "qm config $q_vmid" | grep -E '^(name|template|scsihw|scsi0|memory|cores|cpulimit|cpu|agent|tags):' || true
      continue
    fi
  fi

  cleanup_tmp() {
    pve_node_ssh "$node" "rm -f $q_tmp_raw" >/dev/null 2>&1 || true
  }
  trap cleanup_tmp EXIT

  log "decompressing $image_name on $node"
  pve_node_ssh "$node" "set -eu; mkdir -p $(printf '%q' "$IMAGE_DIR"); rm -f $q_tmp_raw; xz -dc $q_image > $q_tmp_raw" ||
    die "could not decompress $image_path on $node"

  cpulimit_opt=""
  [[ "$TEMPLATE_CPULIMIT" == "0" ]] || cpulimit_opt="--cpulimit $TEMPLATE_CPULIMIT"
  log "creating VM $vmid ($template_name) on $node"
  pve_node_ssh "$node" "qm create $q_vmid --name $q_name --description $q_desc --cpu host --cores $TEMPLATE_CORES --memory $TEMPLATE_MEMORY --balloon 0 --onboot 1 $cpulimit_opt --scsihw virtio-scsi-single --ostype l26 --agent enabled=1 --serial0 socket --tags $q_tags" ||
    die "could not create VM $vmid on $node"

  log "importing disk into $TEMPLATE_STORAGE on $node"
  import_output="$(pve_node_ssh "$node" "qm disk import $q_vmid $q_tmp_raw $q_storage --format qcow2" 2>&1)" ||
    {
      printf '%s\n' "$import_output" >&2
      die "could not import disk into $TEMPLATE_STORAGE on $node"
    }

  volume="$(pve_node_ssh "$node" "qm config $q_vmid" | awk -F': ' '/^unused[0-9]+:/ {print $2; exit}')"
  if [[ -z "$volume" ]]; then
    volume="$(sed -nE "s/.*as 'unused[0-9]+: ([^']+)'.*/\1/p" <<<"$import_output" | head -n1)"
  fi
  [[ -n "$volume" ]] || die "could not determine imported volume on $node from: $import_output"

  q_volume_opts="$(printf '%q' "${volume},discard=on,iothread=1,ssd=1")"
  log "attaching disk $volume on $node"
  pve_node_ssh "$node" "qm set $q_vmid --scsihw virtio-scsi-single --scsi0 $q_volume_opts --boot order=scsi0 --rng0 source=/dev/urandom --tags $q_tags" ||
    die "could not attach imported disk on $node"

  cleanup_tmp
  trap - EXIT

  log "marking VM $vmid on $node as a template"
  pve_node_ssh "$node" "qm template $q_vmid" || die "could not mark VM $vmid on $node as a template"

  if ! pve_node_ssh "$node" "pveum pool list --output-format json" | jq -e --arg p "$TEMPLATE_POOL" '.[] | select(.poolid == $p)' >/dev/null; then
    log "creating pool $TEMPLATE_POOL"
    pve_node_ssh "$node" "pveum pool add $q_pool" >/dev/null || die "could not create pool $TEMPLATE_POOL"
  fi
  pve_node_ssh "$node" "pvesh set /pools --poolid $q_pool --vms $q_vmid --allow-move 1" >/dev/null ||
    die "could not add template $vmid to pool $TEMPLATE_POOL"

  printf '\nTalos CAPMOX template ready\n  Cluster: %s\n  Node:    %s\n  VMID:    %s\n  Name:    %s\n  Storage: %s\n  Pool:    %s\n  Image:   %s:%s\n\n' \
    "$CLUSTER_NAME" "$node" "$vmid" "$template_name" "$TEMPLATE_STORAGE" "$TEMPLATE_POOL" "$node" "$image_path"
done
