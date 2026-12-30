#!/usr/bin/env bash
# Download the Talos NoCloud amd64 raw image from the Talos Image Factory
# onto the shared Proxmox storage for use as a CAPMOX VM template.
set -Eeuo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib.sh
. "$script_dir/../lib.sh"

FACTORY_URL="${TALOS_FACTORY_URL:-https://factory.talos.dev}"
TALOS_VERSION="${TALOS_VERSION:-v1.15.0}"
QEMU_GUEST_AGENT="${TALOS_QEMU_GUEST_AGENT:-true}"
IMAGE_DIR="${TALOS_TEMPLATE_IMAGE_DIR:-/shared/talos-images}"

url_only=false
force=false

usage() {
  cat <<EOF
Usage: $(basename "$0") [options]

Download a Talos NoCloud amd64 raw image from the Talos Image Factory to
'${IMAGE_DIR}' on ${PVE_HOST}.

Options:
  --version <vX.Y.Z|latest>   Talos version (default: ${TALOS_VERSION})
  --with-qemu-guest-agent     Include siderolabs/qemu-guest-agent
  --no-qemu-guest-agent       Do not include qemu-guest-agent
  --url-only                  Print version, schematic ID and URL, then exit
  --force                     Replace an existing downloaded image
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
    --url-only)
      url_only=true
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

log "querying Talos Image Factory versions"
TALOS_VERSION="$(talos_factory_version "$TALOS_VERSION" "$FACTORY_URL")"
log "using Talos $TALOS_VERSION"

log "creating Image Factory schematic"
schematic_id="$(talos_factory_schematic_id "$FACTORY_URL" "$QEMU_GUEST_AGENT")"

if is_true "$QEMU_GUEST_AGENT"; then
  extension_suffix="-qemu-guest-agent"
else
  extension_suffix=""
fi

image_url="$FACTORY_URL/image/$schematic_id/$TALOS_VERSION/nocloud-amd64.raw.xz"
image_name="talos-${TALOS_VERSION}-nocloud-amd64${extension_suffix}.raw.xz"
image_path="$IMAGE_DIR/$image_name"

if $url_only; then
  printf 'TALOS_VERSION=%s\n' "$TALOS_VERSION"
  printf 'TALOS_SCHEMATIC=%s\n' "$schematic_id"
  printf 'TALOS_IMAGE_NAME=%s\n' "$image_name"
  printf 'TALOS_IMAGE_URL=%s\n' "$image_url"
  printf 'TALOS_IMAGE_PATH=%s\n' "$image_path"
  exit 0
fi

q_image="$(printf '%q' "$image_path")"
q_tmp="$(printf '%q' "${image_path}.part")"
q_dir="$(printf '%q' "$IMAGE_DIR")"
q_url="$(printf '%q' "$image_url")"

if ! $force && pve_ssh "test -s $q_image"; then
  log "$image_path already exists on ${PVE_HOST} (use --force to replace it)"
  exit 0
fi

log "downloading $image_name to ${PVE_HOST}:${image_path}"
pve_ssh "set -eu; mkdir -p $q_dir; trap 'rm -f $q_tmp' EXIT; rm -f $q_tmp; curl -fsSL --retry 3 --output $q_tmp $q_url; xz -t $q_tmp; mv -f $q_tmp $q_image" ||
  die "could not download $image_url"

pve_ssh "test -s $q_image" || die "downloaded image is missing or empty: $image_path"
size="$(pve_ssh "wc -c < $q_image" | tr -d '[:space:]')"

cat <<EOF

Talos NoCloud image ready
  Version: $TALOS_VERSION
  Path:    ${PVE_HOST}:${image_path}
  Size:    $size bytes
EOF
