#!/usr/bin/env bash
# Manage opt-in groups of Talos worker nodes (fastlane, airgap, ...).
#
#   nodegroup.sh <group> create [N]          create VMs, join, label and taint
#   nodegroup.sh <group> drop [names...] [--force] [--yes]
#   nodegroup.sh <group> status
#   nodegroup.sh <group> taint               re-apply labels and taints
#   nodegroup.sh <group> prune               clean up after VMs that are gone
#
# A group is defined by TALOS_<GROUP>_* settings in env.sample / .env:
#   COUNT CORES MEMORY_MB DISK_GB VM_ID_BASE     (VM_ID_BASE is required)
#   VM_PREFIX  default talos-<group>             nodes are <prefix>0, <prefix>1, ...
#   LABELS     default "runner=true <group>=true"
#   TAINTS     default "<group>=true:NoSchedule"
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

log() { printf '==> %s\n' "$*"; }
warn() { printf 'warning: %s\n' "$*" >&2; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

USAGE="usage: $0 <group> create [N] | drop [names] [--force] [--yes] | status | taint | prune"
GROUP="${1:-}"
ACTION="${2:-}"
[[ -n "$GROUP" && -n "$ACTION" ]] || die "$USAGE"
shift 2
[[ "$GROUP" =~ ^[a-z][a-z0-9]*$ ]] || die "group name must be lowercase letters/digits: $GROUP"
GROUP_UP="${GROUP^^}"

# group_cfg NAME [default] -> value of TALOS_<GROUP>_<NAME>
group_cfg() {
  local var="TALOS_${GROUP_UP}_$1"
  printf '%s' "${!var:-${2:-}}"
}

PVE_HOST="${PVE_HOST:-pve1.lab.home.arpa}"
PVE_ROOT_USER="${PVE_ROOT_USER:-root}"
PVE_SSH_PORT="${PVE_SSH_PORT:-22}"
ISO_STORAGE="${TALOS_PVE_STORAGE:-shared}"
VM_STORAGE="${TALOS_VM_STORAGE:-shared}"
BRIDGE_NAT="${TALOS_VM_BRIDGE_NAT:-vmbr0}"
BRIDGE_LAB="${TALOS_VM_BRIDGE_LAB:-vmbr1}"
VM_START_AT_BOOT="${TALOS_VM_START_AT_BOOT:-false}"

PREFIX="$(group_cfg VM_PREFIX "talos-$GROUP")"
NG_COUNT="$(group_cfg COUNT 1)"
NG_CORES="$(group_cfg CORES 4)"
NG_MEMORY="$(group_cfg MEMORY_MB 8192)"
NG_DISK="$(group_cfg DISK_GB 32)"
NG_ID_BASE="$(group_cfg VM_ID_BASE)"
NG_LABELS="$(group_cfg LABELS "runner=true $GROUP=true")"
NG_TAINTS="$(group_cfg TAINTS "$GROUP=true:NoSchedule")"
NG_DRAIN_WAIT="$(group_cfg DRAIN_WAIT 600)"
# Namespaces whose running pods count as CI jobs when draining.
JOB_NAMESPACES="${GITLAB_RUNNER_NAMESPACE:-gitlab-runner} ${GITLAB_RUNNER_AIRGAP_NAMESPACE:-gitlab-runner-airgap}"

[[ "$NG_ID_BASE" =~ ^[0-9]+$ ]] ||
  die "TALOS_${GROUP_UP}_VM_ID_BASE is not set (add the $GROUP group to env.sample / .env)"

CLUSTER_DIR="$root_dir/cluster"
TALOSCONFIG="$CLUSTER_DIR/talosconfig"
KUBECONFIG_FILE="$CLUSTER_DIR/kubeconfig"
NAME_RE="^${PREFIX}[0-9]+\$"


is_true() {
  case "${1,,}" in
    1|true|yes|y|on) return 0 ;;
    *) return 1 ;;
  esac
}

for cmd in jq talosctl kubectl ssh; do
  command -v "$cmd" >/dev/null 2>&1 || die "required command not found: $cmd"
done
[[ -f "$KUBECONFIG_FILE" && -f "$TALOSCONFIG" ]] ||
  die "missing cluster files in $CLUSTER_DIR; run 'make cluster' first"
export KUBECONFIG="$KUBECONFIG_FILE"

if is_true "$VM_START_AT_BOOT"; then VM_ONBOOT=1; else VM_ONBOOT=0; fi

pve_ssh() {
  ssh -n -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 \
    -p "$PVE_SSH_PORT" "${PVE_ROOT_USER}@${PVE_HOST}" "$@"
}

# "id name status" for every $GROUP VM that exists in Proxmox.
vm_list() {
  pve_ssh qm list | awk -v re="$NAME_RE" '$2 ~ re {print $1, $2, $3}'
}

vm_id() { # name -> id (empty if no VM)
  vm_list | awk -v n="$1" '$2 == n {print $1; exit}'
}

node_exists() { kubectl get node "$1" >/dev/null 2>&1; }

node_ready() {
  [[ "$(kubectl get node "$1" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" == "True" ]]
}

# Names of $GROUP nodes registered in Kubernetes.
k8s_nodes() {
  kubectl get nodes -o name 2>/dev/null | sed 's#^node/##' | grep -E "$NAME_RE" || true
}

vm_ip() { # name -> vmbr1 address (empty if unknown)
  "$script_dir/info-talos-vms.sh" --raw | awk -v n="$1" '$1 == n && $2 != "-" {print $2}'
}

find_iso() {
  pve_ssh pvesm list "$ISO_STORAGE" --content iso |
    awk '{print $1}' |
    grep -E "^${ISO_STORAGE}:iso/talos-.*-metal-amd64.*\.iso$" |
    sort -V |
    tail -n1
}

# --- labels and taints --------------------------------------------------------

# Talos 1.14 keeps node taints in the KubeNodeConfig document, so the taint is
# part of the machine config and set when the node registers. Labels are not:
# NodeRestriction rejects kubelet-set labels like runner=true, so they are
# applied with kubectl after the node joins (apply_labels_taints, also
# `nodegroup.sh <group> taint`).
write_node_patch() {
  local out="$CLUSTER_DIR/${GROUP}-patch.yaml" t key rest
  {
    echo "apiVersion: v1alpha1"
    echo "kind: KubeNodeConfig"
    echo "taints:"
    for t in $NG_TAINTS; do
      [[ "$t" == *=*:* ]] || die "bad taint '$t' (want key=value:Effect)"
      key="${t%%=*}"
      rest="${t#*=}"
      printf '  %s: "%s"\n' "$key" "$rest"
    done
  } > "$out"
  talosctl machineconfig patch "$CLUSTER_DIR/worker.yaml" \
    --patch "@$out" --output "$CLUSTER_DIR/worker-${GROUP}.yaml"
  talosctl validate -c "$CLUSTER_DIR/worker-${GROUP}.yaml" -m metal >/dev/null ||
    die "generated $GROUP machine config is invalid"
}

apply_labels_taints() { # node
  local node="$1" t
  # shellcheck disable=SC2086
  kubectl label node "$node" $NG_LABELS --overwrite >/dev/null
  for t in $NG_TAINTS; do
    kubectl taint node "$node" "$t" --overwrite >/dev/null
  done
}

# Registered nodes of this group with their labels and taints.
show_nodes() {
  local -a nodes
  local kv keys=() node
  mapfile -t nodes < <(k8s_nodes)
  ((${#nodes[@]} > 0)) || return 0
  for kv in $NG_LABELS; do keys+=("${kv%%=*}"); done
  local IFS=,
  kubectl get nodes "${nodes[@]}" -L "${keys[*]}" 2>/dev/null || true
  unset IFS
  for node in "${nodes[@]}"; do
    printf '%s taints: %s\n' "$node" \
      "$(kubectl get node "$node" -o jsonpath='{range .spec.taints[*]}{.key}={.value}:{.effect} {end}' 2>/dev/null)"
  done
}

# --- create -------------------------------------------------------------------

create_vm() {
  local name="$1" id="$2" iso="$3"
  log "creating $name (VM $id)"
  pve_ssh "qm create $id --name $name --cpu host --cores $NG_CORES --memory $NG_MEMORY --balloon 0 --onboot $VM_ONBOOT --scsihw virtio-scsi-pci --scsi0 $VM_STORAGE:$NG_DISK --net0 virtio,bridge=$BRIDGE_NAT --net1 virtio,bridge=$BRIDGE_LAB --ide2 $iso,media=cdrom --boot 'order=scsi0;ide2' --ostype l26 --agent enabled=1 --serial0 socket"
  pve_ssh qm start "$id"
}

has_ip() { [[ -n "$(vm_ip "$1")" ]]; }

talos_up() { # ip: installed node answering with the cluster credentials
  talosctl --talosconfig "$TALOSCONFIG" -e "$1" -n "$1" version >/dev/null 2>&1
}

installed_or_joined() { # ip name
  talos_up "$1" || node_exists "$2"
}

maintenance_up() { # ip: fresh node waiting for a machine config
  talosctl version -n "$1" --insecure >/dev/null 2>&1
}

wait_for() { # seconds description command...
  local limit=$((SECONDS + $1)) what="$2"
  shift 2
  until "$@"; do
    ((SECONDS < limit)) || die "timed out waiting for $what"
    sleep 5
  done
}

cmd_create() {
  local count="${1:-$NG_COUNT}" iso name id ip i file
  [[ "$count" =~ ^[0-9]+$ ]] || die "count must be a number: $count"
  ((count > 0)) || die "count must be at least 1"
  kubectl get --raw=/readyz >/dev/null 2>&1 || die "Kubernetes API is not reachable"

  iso="$(find_iso || true)"
  [[ -n "$iso" ]] || die "no Talos ISO on '$ISO_STORAGE'; run 'make iso' first"
  write_node_patch

  local -a todo=()
  for ((i = 0; i < count; i++)); do
    name="${PREFIX}$i"
    if node_exists "$name"; then
      log "$name is already in the cluster"
      apply_labels_taints "$name"
      continue
    fi
    id="$(vm_id "$name")"
    [[ -n "$id" ]] || create_vm "$name" "$((NG_ID_BASE + i))" "$iso"
    todo+=("$name")
  done

  for name in "${todo[@]}"; do
    log "waiting for $name address"
    wait_for 600 "$name address" has_ip "$name"
    ip="$(vm_ip "$name")"

    if talos_up "$ip"; then
      log "$name already has a machine config"
    else
      wait_for 600 "$name maintenance API" maintenance_up "$ip"
      file="$CLUSTER_DIR/$name.yaml"
      awk -v host="$name" '
        /^kind: HostnameConfig[[:space:]]*$/ { in_hostname = 1; print; next }
        in_hostname && /^auto: stable/ { print "hostname: " host; in_hostname = 0; next }
        { print }
      ' "$CLUSTER_DIR/worker-${GROUP}.yaml" > "$file"
      log "applying machine config to $name ($ip)"
      talosctl apply-config --insecure -n "$ip" -f "$file"
    fi
  done

  for name in "${todo[@]}"; do
    ip="$(vm_ip "$name")"
    log "waiting for $name to install"
    # The Talos API check from the host can fail even though the node installed and joined;
    # a node that is already registered in Kubernetes counts as installed too.
    wait_for 900 "$name Talos API or Kubernetes node" installed_or_joined "$ip" "$name"
    id="$(vm_id "$name")"
    pve_ssh qm set "$id" --ide2 none,media=cdrom --boot 'order=scsi0' >/dev/null
    log "waiting for $name to join Kubernetes"
    wait_for 900 "$name node" node_exists "$name"
    apply_labels_taints "$name"
    wait_for 900 "$name Ready" node_ready "$name"
  done

  log "$GROUP nodes"
  show_nodes
}

# --- taint --------------------------------------------------------------------

cmd_taint() {
  local node found=0
  for node in $(k8s_nodes); do
    log "labelling and tainting $node"
    apply_labels_taints "$node"
    found=1
  done
  ((found)) || warn "no $GROUP nodes in the cluster"
}

# --- status -------------------------------------------------------------------

cmd_status() {
  local -A vm_state=() ip=()
  local id name state node ready ips
  while read -r id name state; do
    [[ -n "${name:-}" ]] && vm_state["$name"]="$state"
  done < <(vm_list)
  while read -r name node; do
    [[ -n "${name:-}" && "$name" =~ $NAME_RE ]] && ip["$name"]="$node"
  done < <("$script_dir/info-talos-vms.sh" --raw)

  mapfile -t nodes < <(k8s_nodes)
  local all
  all="$(printf '%s\n' "${!vm_state[@]}" "${nodes[@]}" | grep -E "$NAME_RE" | sort -uV || true)"

  printf '%-14s %-9s %-16s %-10s %s\n' NODE VM IP K8S NOTE
  while read -r name; do
    [[ -n "$name" ]] || continue
    state="${vm_state[$name]:--}"
    ips="${ip[$name]:--}"
    if node_exists "$name"; then
      if node_ready "$name"; then ready="Ready"; else ready="NotReady"; fi
    else
      ready="-"
    fi
    note=""
    [[ "$state" == "-" && "$ready" != "-" ]] && note="node without VM (run: make ${GROUP}-prune)"
    [[ "$state" != "-" && "$ready" == "-" ]] && note="VM not joined (run: make ${GROUP}-create)"
    printf '%-14s %-9s %-16s %-10s %s\n' "$name" "$state" "$ips" "$ready" "$note"
  done <<<"$all"
  echo
  show_nodes
}

# --- drop ---------------------------------------------------------------------

running_jobs() { # node -> count of running pods in the job namespaces
  local ns total=0 n
  for ns in $JOB_NAMESPACES; do
    n="$(kubectl -n "$ns" get pods --field-selector "spec.nodeName=$1,status.phase=Running" \
      --no-headers 2>/dev/null | wc -l)"
    total=$((total + n))
  done
  echo "$total"
}

drop_one() { # name force
  local name="$1" force="$2" id waited=0
  if node_exists "$name"; then
    log "cordoning $name"
    kubectl cordon "$name" >/dev/null || true
    if [[ "$force" != 1 ]]; then
      while (($(running_jobs "$name") > 0)) && ((waited < NG_DRAIN_WAIT)); do
        log "$name: waiting for $(running_jobs "$name") running job pod(s) ($waited/${NG_DRAIN_WAIT}s)"
        sleep 15
        waited=$((waited + 15))
      done
      log "draining $name"
      kubectl drain "$name" --ignore-daemonsets --delete-emptydir-data --timeout=180s ||
        warn "drain of $name did not finish; continuing"
    else
      log "force-draining $name"
      kubectl drain "$name" --ignore-daemonsets --delete-emptydir-data --force \
        --grace-period=10 --timeout=60s || warn "drain of $name did not finish; continuing"
    fi
    kubectl delete node "$name" --wait=false >/dev/null || true
  else
    log "$name is not in the cluster"
  fi

  id="$(vm_id "$name" || true)"
  if [[ -n "$id" ]]; then
    log "destroying VM $id ($name)"
    pve_ssh "qm stop $id --skiplock 1" >/dev/null 2>&1 || true
    pve_ssh "qm destroy $id --purge 1 --destroy-unreferenced-disks 1 --skiplock 1" >/dev/null 2>&1 ||
      warn "could not destroy VM $id"
  else
    log "no VM for $name"
  fi
  rm -f "$CLUSTER_DIR/$name.yaml"
}

cmd_drop() {
  local force=0 yes=0 arg
  local -a names=()
  for arg in "$@"; do
    case "$arg" in
      --force) force=1 ;;
      --yes|-y) yes=1 ;;
      all) ;;
      -*) die "unknown option: $arg" ;;
      *) [[ "$arg" =~ $NAME_RE ]] || die "not a $GROUP node name: $arg"; names+=("$arg") ;;
    esac
  done
  if ((${#names[@]} == 0)); then
    mapfile -t names < <({ vm_list | awk '{print $2}'; k8s_nodes; } | sort -uV)
  fi
  ((${#names[@]} > 0)) || { log "no $GROUP nodes to drop"; return 0; }

  printf 'This will remove: %s\n' "${names[*]}"
  if ((!yes)); then
    read -r -p "Delete these nodes and destroy their VMs? [y/N] " answer
    [[ "${answer,,}" == y || "${answer,,}" == yes ]] || die "aborted"
  fi
  for name in "${names[@]}"; do
    drop_one "$name" "$force"
  done
}

# --- prune --------------------------------------------------------------------

cmd_prune() {
  local name pods
  local -A have_vm=()
  while read -r _ name _; do
    [[ -n "${name:-}" ]] && have_vm["$name"]=1
  done < <(vm_list)

  for name in $(k8s_nodes); do
    [[ -z "${have_vm[$name]:-}" ]] || continue
    log "$name has no VM; cleaning up"
    kubectl get pods -A --field-selector "spec.nodeName=$name" \
      -o jsonpath='{range .items[*]}{.metadata.namespace}{" "}{.metadata.name}{"\n"}{end}' 2>/dev/null |
      while read -r ns pod; do
        [[ -n "${pod:-}" ]] && kubectl -n "$ns" delete pod "$pod" --force --grace-period=0 >/dev/null 2>&1 || true
      done
    kubectl delete node "$name" --wait=false >/dev/null || true
  done

  for f in "$CLUSTER_DIR"/${PREFIX}*.yaml; do
    [[ -e "$f" ]] || continue
    name="$(basename "$f" .yaml)"
    if [[ -z "${have_vm[$name]:-}" ]]; then
      log "removing stale $(basename "$f")"
      rm -f "$f"
    fi
  done

  for name in "${!have_vm[@]}"; do
    node_exists "$name" || warn "$name exists but has not joined the cluster; run 'make ${GROUP}-create'"
  done
  log "prune done"
}

# --- main ---------------------------------------------------------------------

case "$ACTION" in
  create) cmd_create "$@" ;;
  drop) cmd_drop "$@" ;;
  status) cmd_status ;;
  taint) cmd_taint ;;
  prune) cmd_prune ;;
  *) die "unknown command: $ACTION ($USAGE)" ;;
esac
