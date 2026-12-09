#!/usr/bin/env bash
# Give every Talos node hosts entries for the lab ingress names (GitLab, its registry, Artifact Keeper).
#
#   cluster-lab-hosts.sh              add the entries on all nodes (no reboot)
#   cluster-lab-hosts.sh --uninstall  remove them again
#
# Why: image pulls are done by the node's container runtime, which uses the node's own DNS
# (DHCP gives the nodes 172.30.0.1), not CoreDNS. That server does not know the lab names, so
# pulling from registry.lab.home.arpa or artifacts.lab.home.arpa fails with "no such host" even
# though pods resolve them. This is a workaround through Talos'
# machine.network.extraHostEntries (it ends up in the node's /etc/hosts). The proper fix is a
# DNS server for the nodes that knows the lab names. The entries must follow NGINX_IP.
# --uninstall removes the whole extraHostEntries list, so do not use it if you added your own.
set -Eeuo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root_dir="$(cd "$script_dir/.." && pwd)"

for env_file in "$root_dir/env.sample" "$root_dir/.env" "$root_dir/config/network.env"; do
  if [[ -f "$env_file" ]]; then
    set -a
    # shellcheck disable=SC1090
    . "$env_file"
    set +a
  fi
done

LAB_DOMAIN="${LAB_DOMAIN:-lab.home.arpa}"
NGINX_IP="${NGINX_IP:-172.16.173.222}"
LAB_HOST_ALIASES="${LAB_HOST_ALIASES:-${GITLAB_HOST:-gitlab.$LAB_DOMAIN} ${REGISTRY_HOST:-registry.$LAB_DOMAIN} ${AK_HOST:-artifacts.$LAB_DOMAIN}}"
# Extra names, set in .env (see env.sample):
#   LAB_EXTRA_HOST_ALIASES="ntfy.lab.home.arpa foo.lab.home.arpa"      more names -> NGINX_IP
#   LAB_EXTRA_HOST_ENTRIES="172.16.173.50 nas.lab.home.arpa;10.0.0.5 a b"   "IP name [name...]" entries, ";" separated
LAB_EXTRA_HOST_ALIASES="${LAB_EXTRA_HOST_ALIASES:-}"
LAB_EXTRA_HOST_ENTRIES="${LAB_EXTRA_HOST_ENTRIES:-}"

export KUBECONFIG="$root_dir/cluster/kubeconfig"
export TALOSCONFIG="$root_dir/cluster/talosconfig"

log() { printf '==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

for cmd in kubectl talosctl jq; do
  command -v "$cmd" >/dev/null 2>&1 || die "required command not found: $cmd"
done
[[ -f "$KUBECONFIG" && -f "$TALOSCONFIG" ]] || die "missing cluster files; run 'make cluster' first"

mapfile -t ips < <(kubectl get nodes -o json | jq -r '.items[].status.addresses[] | select(.type=="InternalIP") | .address')
((${#ips[@]} > 0)) || die "no nodes found"

if [[ "${1:-}" == "--uninstall" ]]; then
  for ip in "${ips[@]}"; do
    log "removing the lab hosts entries on $ip"
    talosctl -e "$ip" -n "$ip" patch machineconfig --mode no-reboot \
      --patch '[{"op":"remove","path":"/machine/network/extraHostEntries"}]' >/dev/null 2>&1 || true
  done
  exit 0
fi
[[ $# -eq 0 ]] || die "unknown argument: $1"

# Wanted entries: the lab names -> NGINX_IP, plus whatever .env adds (see the header).
wanted="$(jq -cn --arg ip "$NGINX_IP" --arg names "$LAB_HOST_ALIASES $LAB_EXTRA_HOST_ALIASES" --arg extra "$LAB_EXTRA_HOST_ENTRIES" '
  [{ip: $ip, aliases: ($names | split(" ") | map(select(length > 0)) | unique)}]
  + ($extra | split(";") | map(gsub("^\\s+|\\s+$"; "") | split(" ") | map(select(length > 0)))
     | map(select(length > 1)) | map({ip: .[0], aliases: .[1:]}))')"

patch_file="$(mktemp)"
trap 'rm -f "$patch_file"' EXIT

# Talos merges the extraHostEntries list by APPENDING, and 1.14 does not accept JSON patches on
# machine configs, so a plain re-run would add another copy of every entry. Instead look at the
# node's /etc/hosts and only patch in the names that are not mapped there yet.
for ip in "${ips[@]}"; do
  current="$(talosctl -e "$ip" -n "$ip" read /etc/hosts 2>/dev/null || true)"
  missing="$(jq -c --arg cur "$current" '
    ($cur | split("\n") | map(split(" ") | map(select(length > 0))) | map(select(length > 1))) as $lines
    | map(. as $e | {ip: $e.ip, aliases: [$e.aliases[] | select(. as $a | ([$lines[] | select(.[0] == $e.ip and (.[1:] | index($a)))] | length) == 0)]})
    | map(select(.aliases | length > 0))' <<<"$wanted")"
  if [[ "$missing" == "[]" ]]; then
    log "hosts entries already present on $ip"
    continue
  fi
  jq -r '"machine:\n  network:\n    extraHostEntries:" , (.[] | "      - ip: \(.ip)\n        aliases:", (.aliases[] | "          - \(.)"))' <<<"$missing" >"$patch_file"
  log "adding hosts entries on $ip: $(jq -r '.[] | "\(.ip) \(.aliases | join(","))"' <<<"$missing" | paste -sd';' -)"
  talosctl -e "$ip" -n "$ip" patch machineconfig --patch @"$patch_file" --mode no-reboot >/dev/null
done
