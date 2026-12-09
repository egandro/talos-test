#!/usr/bin/env bash
# Create a Talos Kubernetes cluster with a floating API VIP and MetalLB.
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

FACTORY_URL="${TALOS_FACTORY_URL:-https://factory.talos.dev}"
TALOS_VERSION="${TALOS_VERSION:-v1.14.7}"
QEMU_GUEST_AGENT="${TALOS_QEMU_GUEST_AGENT:-true}"
CLUSTER_NAME="${TALOS_CLUSTER_NAME:-talos-test}"
VIP="${TALOS_VIP:-172.16.173.30}"
VIP_HOSTNAME="${TALOS_VIP_HOSTNAME:-talos-api.lab.home.arpa}"
VIP_INTERFACE="${TALOS_VIP_INTERFACE:-ens19}"
INSTALL_DISK="${TALOS_INSTALL_DISK:-/dev/sda}"
K8S_VERSION="${TALOS_K8S_VERSION:-1.37.1}"
METALLB_VERSION="${TALOS_METALLB_VERSION:-v0.16.2}"
METALLB_POOL="${TALOS_METALLB_POOL:-172.16.173.222-172.16.173.224}"
METALLB_INTERFACE="${TALOS_METALLB_INTERFACE:-ens19}"
CONTROL_COUNT="${TALOS_CONTROL_COUNT:-2}"
NODE_COUNT="${TALOS_NODE_COUNT:-3}"
NETWORK_POLICIES="${TALOS_NETWORK_POLICIES:-true}"

CLUSTER_DIR="$root_dir/cluster"
TALOSCONFIG="$CLUSTER_DIR/talosconfig"
KUBECONFIG_FILE="$CLUSTER_DIR/kubeconfig"

log() { printf '==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

is_true() {
  case "${1,,}" in
    1|true|yes|y|on) return 0 ;;
    *) return 1 ;;
  esac
}

for cmd in curl jq talosctl kubectl; do
  command -v "$cmd" >/dev/null 2>&1 || die "required command not found: $cmd"
done

expected_nodes=$((CONTROL_COUNT + NODE_COUNT))
if [[ -f "$KUBECONFIG_FILE" ]] &&
  KUBECONFIG="$KUBECONFIG_FILE" kubectl get nodes --no-headers >/dev/null 2>&1; then
  total_nodes="$(KUBECONFIG="$KUBECONFIG_FILE" kubectl get nodes --no-headers | wc -l)"
  ready_nodes="$(KUBECONFIG="$KUBECONFIG_FILE" kubectl get nodes --no-headers | awk '$2 == "Ready"' | wc -l)"
  if ((total_nodes >= expected_nodes && ready_nodes >= expected_nodes)); then
    log "cluster is already healthy; use 'make rebuild' to recreate it"
    "$script_dir/eject-talos-isos.sh"
    exit 0
  fi
fi

control_names=()
for ((i = 0; i < CONTROL_COUNT; i++)); do
  control_names+=("talos-control$i")
done

node_names=()
for ((i = 0; i < NODE_COUNT; i++)); do
  node_names+=("talos-node$i")
done

all_names=("${control_names[@]}" "${node_names[@]}")
declare -A VM_IP=()

refresh_ips() {
  local name ip
  VM_IP=()
  while read -r name ip; do
    [[ -n "${name:-}" ]] || continue
    VM_IP["$name"]="$ip"
  done < <("$script_dir/info-talos-vms.sh" --raw)
}

# --- VMs and their vmbr1 addresses -------------------------------------------

log "ensuring VMs exist"
"$script_dir/create-talos-vms.sh"

log "waiting for vmbr1 addresses"
deadline=$((SECONDS + 600))
while true; do
  refresh_ips
  missing=0
  for name in "${all_names[@]}"; do
    if [[ -z "${VM_IP[$name]:-}" || "${VM_IP[$name]}" == "-" ]]; then
      missing=1
    fi
  done
  ((missing == 0)) && break
  ((SECONDS < deadline)) || die "timed out waiting for VM addresses"
  sleep 5
done
for name in "${all_names[@]}"; do
  log "$name ${VM_IP[$name]}"
done

wait_maintenance_api() {
  local ip="$1" limit=$((SECONDS + 600))
  until talosctl version -n "$ip" --insecure >/dev/null 2>&1; do
    ((SECONDS < limit)) || return 1
    sleep 3
  done
}

log "waiting for Talos maintenance API"
for name in "${all_names[@]}"; do
  wait_maintenance_api "${VM_IP[$name]}" || die "Talos maintenance API did not come up on $name"
done

# --- Cluster configuration ----------------------------------------------------

log "creating Image Factory schematic"
if is_true "$QEMU_GUEST_AGENT"; then
  schematic_request='{"customization":{"systemExtensions":{"officialExtensions":["siderolabs/qemu-guest-agent"]}}}'
else
  schematic_request='{"customization":{}}'
fi
schematic_id="$(
  curl -fsS --retry 3 -X POST "$FACTORY_URL/schematics" \
    -H 'Content-Type: application/json' \
    --data "$schematic_request" |
    jq -r '.id'
)"
[[ "$schematic_id" =~ ^[0-9a-f]{64}$ ]] || die "could not create schematic"

mkdir -p "$CLUSTER_DIR"
chmod 700 "$CLUSTER_DIR"

if [[ ! -f "$CLUSTER_DIR/secrets.yaml" ]]; then
  log "generating Talos secrets"
  talosctl gen secrets -o "$CLUSTER_DIR/secrets.yaml"
fi

cat > "$CLUSTER_DIR/vip-patch.yaml" <<EOF
machine:
  network:
    interfaces:
      - interface: ${VIP_INTERFACE}
        dhcp: true
        vip:
          ip: ${VIP}
EOF

# Flannel does not enforce NetworkPolicy by default. Talos 1.14 can deploy
# kube-network-policies next to it; the airgap runner relies on this.
policy_args=()
if is_true "$NETWORK_POLICIES"; then
  cat > "$CLUSTER_DIR/flannel-patch.yaml" <<EOF
apiVersion: v1alpha1
kind: KubeFlannelCNIConfig
kubeNetworkPoliciesEnabled: true
EOF
  policy_args=(--config-patch-control-plane "@$CLUSTER_DIR/flannel-patch.yaml")
fi

# The lab names (GitLab, its registry, Artifact Keeper, plus LAB_EXTRA_HOST_* from .env) go into
# every node's /etc/hosts from first boot: the nodes' own DNS does not know them, and image pulls
# use it. Later installs/removals of services never touch this.
# shellcheck disable=SC1091
. "$script_dir/lab-hosts-common.sh"
lab_hosts_wanted | lab_hosts_patch_yaml > "$CLUSTER_DIR/hosts-patch.yaml"

log "generating machine configs"
talosctl gen config "$CLUSTER_NAME" "https://${VIP}:6443" \
  --with-secrets "$CLUSTER_DIR/secrets.yaml" \
  --config-patch "@$CLUSTER_DIR/hosts-patch.yaml" \
  --install-disk "$INSTALL_DISK" \
  --install-image "factory.talos.dev/metal-installer/${schematic_id}:${TALOS_VERSION}" \
  --kubernetes-version "$K8S_VERSION" \
  --additional-sans "$VIP_HOSTNAME" \
  --config-patch-control-plane "@$CLUSTER_DIR/vip-patch.yaml" \
  "${policy_args[@]}" \
  --output "$CLUSTER_DIR" --force

# Make every node trust the lab step-ca from first boot.
STEPCA_URL="${STEPCA_URL:-https://172.16.173.16:9000}"
STEPCA_ROOTS="$CLUSTER_DIR/step-ca-roots.pem"
if curl -sk --max-time 10 "${STEPCA_URL}/roots.pem" -o "$STEPCA_ROOTS" &&
  [[ -s "$STEPCA_ROOTS" ]]; then
  log "adding step-ca root CA to Talos trusted roots"
  for base in controlplane worker; do
    {
      printf '\n---\n'
      printf 'apiVersion: v1alpha1\nkind: TrustedRootsConfig\nname: step-ca\ncertificates: |-\n'
      sed 's/^/    /' "$STEPCA_ROOTS"
    } >> "$CLUSTER_DIR/$base.yaml"
  done
else
  log "warning: could not fetch ${STEPCA_URL}/roots.pem; nodes will not trust step-ca"
fi

# --- Apply machine configs ----------------------------------------------------

write_node_config() {
  local name="$1" base="$2" out="$CLUSTER_DIR/${name}.yaml"

  awk -v host="$name" '
    /^kind: HostnameConfig[[:space:]]*$/ { in_hostname = 1; print; next }
    in_hostname && /^auto: stable/ { print "hostname: " host; in_hostname = 0; next }
    { print }
  ' "$CLUSTER_DIR/$base" > "$out"

  printf '%s\n' "$out"
}

apply_config() {
  local name="$1" file="$2" ip="${VM_IP[$1]}"
  log "applying $(basename "$file") to $name ($ip)"
  talosctl apply-config --insecure -n "$ip" -f "$file"
}

for name in "${control_names[@]}"; do
  apply_config "$name" "$(write_node_config "$name" controlplane.yaml)"
done
for name in "${node_names[@]}"; do
  apply_config "$name" "$(write_node_config "$name" worker.yaml)"
done

wait_talos_api() {
  local name="$1" limit=$((SECONDS + 900)) ip
  while true; do
    refresh_ips
    ip="${VM_IP[$name]:-}"
    if [[ -n "$ip" && "$ip" != "-" ]] &&
      talosctl --talosconfig "$TALOSCONFIG" -e "$ip" -n "$ip" version >/dev/null 2>&1; then
      return 0
    fi
    ((SECONDS < limit)) || return 1
    sleep 5
  done
}

log "waiting for installed Talos nodes"
for name in "${all_names[@]}"; do
  wait_talos_api "$name" || die "timed out waiting for $name"
done

# Talos is installed to disk now, so the ISO is no longer needed.
log "ejecting Talos ISOs"
"$script_dir/eject-talos-isos.sh"

# --- Bootstrap ----------------------------------------------------------------

refresh_ips
control0_ip="${VM_IP[talos-control0]}"
[[ -n "$control0_ip" && "$control0_ip" != "-" ]] || die "no address for talos-control0"

if talosctl --talosconfig "$TALOSCONFIG" -e "$control0_ip" -n "$control0_ip" get etcd members >/dev/null 2>&1; then
  log "etcd is already bootstrapped"
else
  log "bootstrapping etcd on talos-control0"
  talosctl --talosconfig "$TALOSCONFIG" -e "$control0_ip" -n "$control0_ip" bootstrap
fi

log "fetching kubeconfig"
talosctl kubeconfig "$KUBECONFIG_FILE" \
  --talosconfig "$TALOSCONFIG" \
  -e "$control0_ip" -n "$control0_ip" \
  --merge=false --force

export KUBECONFIG="$KUBECONFIG_FILE"

log "waiting for Kubernetes API at $VIP"
deadline=$((SECONDS + 900))
until kubectl get --raw=/readyz >/dev/null 2>&1; do
  ((SECONDS < deadline)) || die "Kubernetes API did not become ready"
  sleep 5
done

# --- Wait for nodes -----------------------------------------------------------

# Talos ships with its built-in Flannel CNI, so no manual CNI install is needed.
log "waiting for all nodes to be Ready"
expected_nodes=$((CONTROL_COUNT + NODE_COUNT))
deadline=$((SECONDS + 900))
while true; do
  total="$(kubectl get nodes --no-headers 2>/dev/null | wc -l)"
  ready="$(kubectl get nodes --no-headers 2>/dev/null | awk '$2 == "Ready"' | wc -l)"
  if ((total >= expected_nodes && ready >= expected_nodes)); then
    break
  fi
  ((SECONDS < deadline)) || die "timed out waiting for nodes to become Ready"
  sleep 5
done
kubectl get nodes

# --- MetalLB ------------------------------------------------------------------

log "deploying MetalLB $METALLB_VERSION"
kubectl apply -f "https://raw.githubusercontent.com/metallb/metallb/${METALLB_VERSION}/config/manifests/metallb-native.yaml"
kubectl wait --for=condition=Established \
  crd/ipaddresspools.metallb.io crd/l2advertisements.metallb.io --timeout=120s

kubectl label namespace metallb-system \
  pod-security.kubernetes.io/enforce=privileged --overwrite >/dev/null
kubectl -n metallb-system rollout restart daemonset/speaker >/dev/null 2>&1 || true
kubectl -n metallb-system rollout status deployment/controller --timeout=300s
kubectl -n metallb-system rollout status daemonset/speaker --timeout=300s

log "configuring MetalLB pool $METALLB_POOL on $METALLB_INTERFACE"
kubectl apply -f - <<EOF
apiVersion: metallb.io/v1beta1
kind: IPAddressPool
metadata:
  name: talos-pool
  namespace: metallb-system
spec:
  addresses:
    - ${METALLB_POOL}
---
apiVersion: metallb.io/v1beta1
kind: L2Advertisement
metadata:
  name: talos-l2
  namespace: metallb-system
spec:
  ipAddressPools:
    - talos-pool
  interfaces:
    - ${METALLB_INTERFACE}
EOF

cat <<EOF

Cluster ready.

  Kubeconfig: ${KUBECONFIG_FILE}
  API:        https://${VIP}:6443
  VIP:        ${VIP} on ${VIP_INTERFACE}
  MetalLB:    ${METALLB_POOL} on ${METALLB_INTERFACE}

Add this line to /etc/hosts on your workstation:

  ${VIP} ${VIP_HOSTNAME}

Then:

  export KUBECONFIG=${KUBECONFIG_FILE}
  kubectl get nodes
EOF
