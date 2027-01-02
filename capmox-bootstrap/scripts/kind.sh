#!/usr/bin/env bash
# Create or delete the temporary kind bootstrap cluster.
set -Eeuo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
. "$script_dir/common.sh"

action="${1:-}"
case "$action" in
  create)
    require_cmd docker
    require_cmd kubectl
    ensure_state_dir
    [[ -x "$KIND_BIN" ]] || "$script_dir/install-tools.sh"
    if kind_exists; then
      log "kind cluster $BOOTSTRAP_CLUSTER_NAME already exists"
      if [[ ! -f "$KIND_KUBECONFIG" ]]; then
        "$KIND_BIN" get kubeconfig --name "$BOOTSTRAP_CLUSTER_NAME" >"$KIND_KUBECONFIG"
        chmod 600 "$KIND_KUBECONFIG"
      fi
    else
      log "creating kind cluster $BOOTSTRAP_CLUSTER_NAME"
      kind_config=""
      registry_host="${CAPMOX_IMAGE%%/*}"
      if [[ -n "$CAPMOX_IMAGE" && "$registry_host" == *:* ]]; then
        kind_config="$STATE_DIR/kind-config.yaml"
        cat >"$kind_config" <<EOF
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
nodes:
  - role: control-plane
    image: ${KIND_NODE_IMAGE}
containerdConfigPatches:
  - |-
    [plugins."io.containerd.cri.v1.images".registry]
      config_path = "/etc/containerd/certs.d"
EOF
      fi
      if [[ -n "$kind_config" ]]; then
        "$KIND_BIN" create cluster \
          --name "$BOOTSTRAP_CLUSTER_NAME" \
          --kubeconfig "$KIND_KUBECONFIG" \
          --config "$kind_config" \
          --wait 180s
      else
        "$KIND_BIN" create cluster \
          --name "$BOOTSTRAP_CLUSTER_NAME" \
          --image "$KIND_NODE_IMAGE" \
          --kubeconfig "$KIND_KUBECONFIG" \
          --wait 180s
      fi
      chmod 600 "$KIND_KUBECONFIG"
    fi

    # The kind node needs a route to the Proxmox API on the lab vmbr1 Docker
    # network. Attach it there and masquerade pod traffic leaving that interface.
    lab_network="${CAPMOX_PROXMOX_DOCKER_NETWORK:-pve-cluster_vmbr1}"
    node_container="${BOOTSTRAP_CLUSTER_NAME}-control-plane"
    if docker network inspect "$lab_network" >/dev/null 2>&1; then
      if ! docker inspect "$node_container" \
        --format '{{range $name, $_ := .NetworkSettings.Networks}}{{$name}} {{end}}' |
        grep -qw "$lab_network"; then
        log "attaching $node_container to Docker network $lab_network"
        docker network connect "$lab_network" "$node_container"
      fi
      # Find the interface on that network and masquerade pod traffic (10.244.0.0/16).
      lab_ip="$(docker inspect -f '{{range $k, $v := .NetworkSettings.Networks}}{{if eq $k "'"$lab_network"'"}}{{$v.IPAddress}}{{end}}{{end}}' "$node_container" 2>/dev/null || true)"
      lab_iface=""
      if [[ -n "$lab_ip" ]]; then
        lab_iface="$(docker exec "$node_container" ip -4 -o addr show |
          awk -v ip="$lab_ip" 'index($4, ip "/") == 1 {print $2}' | head -n1)"
      fi
      if [[ -n "$lab_iface" ]]; then
        docker exec "$node_container" iptables -t nat -C POSTROUTING \
          -s 10.244.0.0/16 -o "$lab_iface" -j MASQUERADE >/dev/null 2>&1 ||
          docker exec "$node_container" iptables -t nat -A POSTROUTING \
            -s 10.244.0.0/16 -o "$lab_iface" -j MASQUERADE
      else
        warn "could not find lab interface on $node_container for network $lab_network"
      fi
    else
      warn "Docker network $lab_network not found; CAPMOX controller may not reach the Proxmox API"
    fi

    registry_host="${CAPMOX_IMAGE%%/*}"
    if [[ -n "$CAPMOX_IMAGE" && "$registry_host" == *:* ]]; then
      docker exec -i "$node_container" sh -c "mkdir -p /etc/containerd/certs.d/${registry_host} && cat > /etc/containerd/certs.d/${registry_host}/hosts.toml" <<EOF
server = "https://${registry_host}"
[host."https://${registry_host}"]
  capabilities = ["pull", "resolve"]
  skip_verify = true
EOF
    fi

    kubectl --kubeconfig "$KIND_KUBECONFIG" wait --for=condition=Ready nodes --all --timeout=180s
    ;;
  delete)
    if kind_exists; then
      log "deleting kind cluster $BOOTSTRAP_CLUSTER_NAME"
      "$KIND_BIN" delete cluster --name "$BOOTSTRAP_CLUSTER_NAME"
    else
      log "kind cluster $BOOTSTRAP_CLUSTER_NAME does not exist"
    fi
    rm -f "$KIND_KUBECONFIG"

    # kind can leave its default Docker network behind after the cluster is
    # deleted; remove it when no containers are attached.
    kind_network="${KIND_DOCKER_NETWORK:-kind}"
    if command -v docker >/dev/null 2>&1 && docker network inspect "$kind_network" >/dev/null 2>&1; then
      attached="$(docker network inspect "$kind_network" --format '{{len .Containers}}' 2>/dev/null || echo 1)"
      if [[ "$attached" == "0" ]]; then
        log "removing leftover Docker network $kind_network"
        docker network rm "$kind_network" >/dev/null 2>&1 || warn "could not remove Docker network $kind_network"
      else
        warn "Docker network $kind_network still has $attached container(s); leaving it"
      fi
    fi
    ;;
  kubeconfig)
    [[ -f "$KIND_KUBECONFIG" ]] || die "missing $KIND_KUBECONFIG; run kind.sh create first"
    printf '%s\n' "$KIND_KUBECONFIG"
    ;;
  *)
    die "usage: $0 create|delete|kubeconfig"
    ;;
esac
