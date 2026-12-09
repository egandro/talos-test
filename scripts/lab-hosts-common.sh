# Sourced by create-talos-cluster.sh, cluster-lab-hosts.sh and the registry scripts.
# The lab names every Talos node must resolve (image pulls use the node's own DNS, which does
# not know them): GITLAB_HOST, REGISTRY_HOST and AK_HOST -> NGINX_IP, plus what .env adds:
#   LAB_HOST_ALIASES        replaces the default names for NGINX_IP
#   LAB_EXTRA_HOST_ALIASES  more names for NGINX_IP, e.g. "ntfy.lab.home.arpa"
#   LAB_EXTRA_HOST_ENTRIES  entries for other IPs, "IP name [name...]" separated by ";",
#                           e.g. "172.16.173.50 nas.lab.home.arpa;10.0.0.5 a b"
# They are written into the machine config when the cluster is CREATED. Services are installed
# and removed without touching the node config; `make cluster-lab-hosts` is the manual way to
# add names to a running cluster.

# JSON: [{"ip": "...", "aliases": ["..."]}, ...]
lab_hosts_wanted() {
  local domain="${LAB_DOMAIN:-lab.home.arpa}"
  local ip="${NGINX_IP:-172.16.173.222}"
  local names="${LAB_HOST_ALIASES:-${GITLAB_HOST:-gitlab.$domain} ${REGISTRY_HOST:-registry.$domain} ${AK_HOST:-artifacts.$domain}}"
  jq -cn --arg ip "$ip" --arg names "$names ${LAB_EXTRA_HOST_ALIASES:-}" --arg extra "${LAB_EXTRA_HOST_ENTRIES:-}" '
    [{ip: $ip, aliases: ($names | split(" ") | map(select(length > 0)) | unique)}]
    + ($extra | split(";") | map(gsub("^\\s+|\\s+$"; "") | split(" ") | map(select(length > 0)))
       | map(select(length > 1)) | map({ip: .[0], aliases: .[1:]}))'
}

# Read-only check for the registry scripts: warn (never patch) when a node's /etc/hosts lacks the
# lab names. Needs KUBECONFIG and TALOSCONFIG. Returns 1 when something is missing.
lab_hosts_check() {
  local wanted ip current missing rc=0
  wanted="$(lab_hosts_wanted)"
  while read -r ip; do
    current="$(talosctl -e "$ip" -n "$ip" read /etc/hosts 2>/dev/null || true)"
    missing="$(jq -r --arg cur "$current" '
      ($cur | split("\n") | map(split(" ") | map(select(length > 0))) | map(select(length > 1))) as $lines
      | .[] | .ip as $i | .aliases[] | select(. as $a | ([$lines[] | select(.[0] == $i and (.[1:] | index($a)))] | length) == 0)
      | "\($i) \(.)"' <<<"$wanted")"
    if [[ -n "$missing" ]]; then
      echo "warning: node $ip has no /etc/hosts entry for: $(paste -sd, <<<"$missing")" >&2
      rc=1
    fi
  done < <(kubectl get nodes -o json | jq -r '.items[].status.addresses[] | select(.type=="InternalIP") | .address')
  if ((rc)); then
    echo "         Image pulls from these names will fail on those nodes. Add them with 'make cluster-lab-hosts'" >&2
    echo "         (or set LAB_EXTRA_HOST_* in .env before 'make cluster'); this script does not touch the hosts." >&2
  fi
  return "$rc"
}

# stdin: lab_hosts_wanted JSON -> YAML machine config patch with machine.network.extraHostEntries
lab_hosts_patch_yaml() {
  jq -r '"machine:\n  network:\n    extraHostEntries:", (.[] | "      - ip: \(.ip)\n        aliases:", (.aliases[] | "          - \(.)"))'
}
