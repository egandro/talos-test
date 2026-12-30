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
      "$KIND_BIN" create cluster \
        --name "$BOOTSTRAP_CLUSTER_NAME" \
        --image "$KIND_NODE_IMAGE" \
        --kubeconfig "$KIND_KUBECONFIG" \
        --wait 180s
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
      lab_iface="$(docker exec "$node_container" ip -4 -o addr show |
        awk '$4 ~ /^172\.16\.173\./ {print $2}' | head -n1)"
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
    ;;
  kubeconfig)
    [[ -f "$KIND_KUBECONFIG" ]] || die "missing $KIND_KUBECONFIG; run kind.sh create first"
    printf '%s\n' "$KIND_KUBECONFIG"
    ;;
  *)
    die "usage: $0 create|delete|kubeconfig"
    ;;
esac
