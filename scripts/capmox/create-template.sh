#!/usr/bin/env bash
# Create a reusable Talos NoCloud Proxmox VM template for CAPMOX.
set -Eeuo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib.sh
. "$script_dir/../lib.sh"

FACTORY_URL="${TALOS_FACTORY_URL:-https://factory.talos.dev}"
TALOS_VERSION="${TALOS_VERSION:-v1.15.0}"
QEMU_GUEST_AGENT="${TALOS_QEMU_GUEST_AGENT:-true}"
CLUSTER_NAME="${CAPMOX_CLUSTER_NAME:-${TALOS_CLUSTER_NAME:-talos-test}}"
TEMPLATE_VMID="${TALOS_TEMPLATE_VMID:-9000}"
TEMPLATE_STORAGE="${TALOS_TEMPLATE_STORAGE:-shared}"
TEMPLATE_CORES="${TALOS_TEMPLATE_CORES:-2}"
TEMPLATE_MEMORY="${TALOS_TEMPLATE_MEMORY_MB:-2048}"
TEMPLATE_POOL="${TALOS_TEMPLATE_POOL:-templates}"
TEMPLATE_TAGS="${TALOS_TEMPLATE_TAGS:-capi,talos,template,qemu}"
IMAGE_DIR="${TALOS_TEMPLATE_IMAGE_DIR:-/shared/talos-images}"

force=false

usage() {
  cat <<EOF
Usage: $(basename "$0") [options]

Create a Talos NoCloud Proxmox VM template (VMID ${TEMPLATE_VMID}) for CAPMOX
cluster ${CLUSTER_NAME}.

Options:
  --version <vX.Y.Z|latest>   Talos version (default: ${TALOS_VERSION})
  --with-qemu-guest-agent     Include siderolabs/qemu-guest-agent
  --no-qemu-guest-agent       Do not include qemu-guest-agent
  --force                     Replace an existing VM with this VMID
  -h, --help                  Show this help
EOF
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
[[ "$TEMPLATE_VMID" =~ ^[0-9]+$ ]] || die "TALOS_TEMPLATE_VMID must be numeric: $TEMPLATE_VMID"

TALOS_VERSION="$(talos_factory_version "$TALOS_VERSION" "$FACTORY_URL")"

if is_true "$QEMU_GUEST_AGENT"; then
  extension_suffix="-qemu-guest-agent"
  default_name="${CLUSTER_NAME}-talos-nocloud-qemu-${TALOS_VERSION}"
else
  extension_suffix=""
  default_name="${CLUSTER_NAME}-talos-nocloud-${TALOS_VERSION}"
fi
TEMPLATE_NAME="${TALOS_TEMPLATE_NAME:-$default_name}"
TEMPLATE_DESCRIPTION="CAPMOX cluster: ${CLUSTER_NAME}"
image_name="talos-${TALOS_VERSION}-nocloud-amd64${extension_suffix}.raw.xz"
image_path="$IMAGE_DIR/$image_name"

q_vmid="$(printf '%q' "$TEMPLATE_VMID")"
q_name="$(printf '%q' "$TEMPLATE_NAME")"
q_storage="$(printf '%q' "$TEMPLATE_STORAGE")"
q_tags="$(printf '%q' "$TEMPLATE_TAGS")"
q_pool="$(printf '%q' "$TEMPLATE_POOL")"
q_image="$(printf '%q' "$image_path")"
q_image_dir="$(printf '%q' "$IMAGE_DIR")"
q_tmp_raw="$(printf '%q' "$IMAGE_DIR/.talos-template-${TEMPLATE_VMID}.raw")"
q_description="$(printf '%q' "$TEMPLATE_DESCRIPTION")"

if pve_ssh "qm config $q_vmid >/dev/null 2>&1"; then
  existing_desc="$(pve_ssh "qm config $q_vmid" | sed -nE 's/^description: //p' | head -n1)"
  if [[ "$existing_desc" == CAPMOX\ cluster:* && "$existing_desc" != "$TEMPLATE_DESCRIPTION" ]]; then
    die "VM $TEMPLATE_VMID belongs to ${existing_desc#CAPMOX cluster: }; refusing to use it for cluster $CLUSTER_NAME"
  fi
  if $force; then
    log "replacing existing VM $TEMPLATE_VMID"
    pve_ssh "qm stop $q_vmid --skiplock 1 >/dev/null 2>&1 || true; qm destroy $q_vmid --purge 1 --destroy-unreferenced-disks 1 --skiplock 1" ||
      die "could not destroy existing VM $TEMPLATE_VMID"
  else
    log "VM $TEMPLATE_VMID already exists (use --force to replace it)"
    pve_ssh "qm config $q_vmid" | grep -E '^(name|template|scsihw|scsi0|memory|cores|agent|tags):' || true
    exit 0
  fi
fi

if ! pve_ssh "test -s $q_image"; then
  log "image $image_path not found; downloading it first"
  download_args=(--version "$TALOS_VERSION")
  if ! is_true "$QEMU_GUEST_AGENT"; then
    download_args+=(--no-qemu-guest-agent)
  else
    download_args+=(--with-qemu-guest-agent)
  fi
  "$script_dir/download.sh" "${download_args[@]}"
fi
pve_ssh "test -s $q_image" || die "missing Talos NoCloud image: $image_path"

cleanup_tmp() {
  pve_ssh "rm -f $q_tmp_raw" >/dev/null 2>&1 || true
}
trap cleanup_tmp EXIT

log "decompressing $image_name"
pve_ssh "set -eu; mkdir -p $q_image_dir; rm -f $q_tmp_raw; xz -dc $q_image > $q_tmp_raw" ||
  die "could not decompress $image_path"

log "creating VM $TEMPLATE_VMID ($TEMPLATE_NAME)"
pve_ssh "qm create $q_vmid --name $q_name --description $q_description --cpu host --cores $TEMPLATE_CORES --memory $TEMPLATE_MEMORY --balloon 0 --onboot 1 --scsihw virtio-scsi-single --ostype l26 --agent enabled=1 --serial0 socket --tags $q_tags" ||
  die "could not create VM $TEMPLATE_VMID"

log "importing disk into $TEMPLATE_STORAGE"
import_output="$(pve_ssh "qm disk import $q_vmid $q_tmp_raw $q_storage --format qcow2" 2>&1)" ||
  {
    printf '%s\n' "$import_output" >&2
    die "could not import disk into $TEMPLATE_STORAGE"
  }

volume="$(pve_ssh "qm config $q_vmid" | awk -F': ' '/^unused[0-9]+:/ {print $2; exit}')"
if [[ -z "$volume" ]]; then
  volume="$(sed -nE "s/.*as 'unused[0-9]+: ([^']+)'.*/\1/p" <<<"$import_output" | head -n1)"
fi
[[ -n "$volume" ]] || die "could not determine imported volume from: $import_output"

q_volume_opts="$(printf '%q' "${volume},discard=on,iothread=1,ssd=1")"
log "attaching disk $volume"
pve_ssh "qm set $q_vmid --scsihw virtio-scsi-single --scsi0 $q_volume_opts --boot order=scsi0 --rng0 source=/dev/urandom --tags $q_tags" ||
  die "could not attach imported disk"

cleanup_tmp
trap - EXIT

log "marking VM $TEMPLATE_VMID as a template"
pve_ssh "qm template $q_vmid" || die "could not mark VM $TEMPLATE_VMID as a template"

if ! pve_ssh "pveum pool list --output-format json" | jq -e --arg p "$TEMPLATE_POOL" '.[] | select(.poolid == $p)' >/dev/null; then
  log "creating pool $TEMPLATE_POOL"
  pve_ssh "pveum pool add $q_pool" >/dev/null || die "could not create pool $TEMPLATE_POOL"
fi
pve_ssh "pvesh set /pools --poolid $q_pool --vms $q_vmid --allow-move 1" >/dev/null ||
  die "could not add template $TEMPLATE_VMID to pool $TEMPLATE_POOL"

cat <<EOF

Talos CAPMOX template ready
  Cluster: $CLUSTER_NAME
  VMID:    $TEMPLATE_VMID
  Name:    $TEMPLATE_NAME
  Storage: $TEMPLATE_STORAGE
  Pool:    $TEMPLATE_POOL
  Image:   ${PVE_HOST}:${image_path}
EOF
