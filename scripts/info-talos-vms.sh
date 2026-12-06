#!/usr/bin/env bash
# Show each Talos VM and its vmbr1 IP using the QEMU guest agent.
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
BRIDGE_LAB="${TALOS_VM_BRIDGE_LAB:-vmbr1}"

raw=false
[[ "${1:-}" == "--raw" ]] && raw=true

pve_ssh() {
  ssh -n -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 \
    -p "$PVE_SSH_PORT" "${PVE_ROOT_USER}@${PVE_HOST}" "$@"
}

if ! $raw; then
  printf '%-16s %s\n' "VM" "$BRIDGE_LAB IP"
fi

while read -r id name; do
  [[ -n "${id:-}" ]] || continue

  cfg="$(pve_ssh qm config "$id" 2>/dev/null || true)"
  mac="$(
    awk -v br="$BRIDGE_LAB" '
      /^net[0-9]+:/ && $0 ~ ("bridge=" br "([, ]|$)") {
        n = split($0, parts, /[ ,]/)
        for (i = 1; i <= n; i++) {
          if (parts[i] ~ /^virtio=/) {
            sub(/^virtio=/, "", parts[i])
            print parts[i]
            exit
          }
        }
      }
    ' <<<"$cfg"
  )"

  json="$(pve_ssh qm guest cmd "$id" network-get-interfaces 2>/dev/null || true)"
  ip=""

  if [[ -n "$json" && -n "$mac" ]]; then
    ip="$(
      jq -r --arg mac "${mac,,}" '
        .[] |
        select((."hardware-address" // "" | ascii_downcase) == $mac) |
        ."ip-addresses"[]? |
        select(."ip-address-type" == "ipv4") |
        ."ip-address"
      ' <<<"$json" 2>/dev/null | head -n1 || true
    )"
  fi

  if $raw; then
    printf '%s %s\n' "$name" "${ip:--}"
  else
    printf '%-16s %s\n' "$name" "${ip:--}"
  fi
done < <(pve_ssh qm list | awk '$2 ~ /^talos(-(control|node))?[0-9]+$/ {print $1, $2}')
