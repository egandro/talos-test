#!/usr/bin/env bash
# Run by hand AFTER 'make all' (it is not part of it). Creates the GitLab
# container registry, then the read-only pull credentials, then makes the Talos
# nodes (containerd) trust and authenticate to it:
#   1. enable the registry in the GitLab release (install-gitlab.sh)
#   2. create the service account / pull secrets (install-gitlab-registry-auth.sh)
#   3. patch every node with the step-ca root CA and the credentials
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

GITLAB_REGISTRY_SERVER="${GITLAB_REGISTRY_SERVER:-registry.${LAB_DOMAIN:-lab.home.arpa}}"
GITLAB_REGISTRY_TOKEN_SECRET="${GITLAB_REGISTRY_TOKEN_SECRET:-gitlab-registry-service-account}"
GITLAB_REGISTRY_TOKEN_NAMESPACE="${GITLAB_REGISTRY_TOKEN_NAMESPACE:-gitlab}"
STEPCA_URL="${STEPCA_URL:?set STEPCA_URL in config/network.env}"

CLUSTER_DIR="$root_dir/cluster"
export KUBECONFIG="$CLUSTER_DIR/kubeconfig"
export TALOSCONFIG="$CLUSTER_DIR/talosconfig"
ROOT_CERT="$CLUSTER_DIR/rendered/step-ca-roots.pem"

log() { printf '==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

for cmd in kubectl talosctl curl jq base64; do
  command -v "$cmd" >/dev/null 2>&1 || die "required command not found: $cmd"
done
[[ -f "$KUBECONFIG" && -f "$TALOSCONFIG" ]] || die "missing cluster files; run 'make talos-cluster' first"

kubectl -n gitlab get deployment/gitlab-webservice-default >/dev/null 2>&1 ||
  die "GitLab is not installed; run 'make all' first"

log "step 1/3: creating the GitLab container registry"
GITLAB_REGISTRY_ENABLED=true "$script_dir/install-gitlab.sh"

log "step 2/3: creating registry pull credentials"
"$script_dir/install-gitlab-registry-auth.sh"

log "step 3/3: configuring the nodes"

username="$(kubectl -n "$GITLAB_REGISTRY_TOKEN_NAMESPACE" get secret/"$GITLAB_REGISTRY_TOKEN_SECRET" -o jsonpath='{.data.username}' | base64 -d)"
token="$(kubectl -n "$GITLAB_REGISTRY_TOKEN_NAMESPACE" get secret/"$GITLAB_REGISTRY_TOKEN_SECRET" -o jsonpath='{.data.token}' | base64 -d)"
[[ -n "$username" && -n "$token" ]] || die "service-account secret is empty"

mkdir -p "$CLUSTER_DIR/rendered"
[[ -s "$ROOT_CERT" ]] || curl -sk --max-time 10 "${STEPCA_URL}/roots.pem" -o "$ROOT_CERT"
[[ -s "$ROOT_CERT" ]] || die "missing step-ca root certificate"
ca_b64="$(base64 -w0 <"$ROOT_CERT")"

# The token is written to a private temp file, never to the repo.
patch_file="$(mktemp)"
trap 'rm -f "$patch_file"' EXIT
chmod 600 "$patch_file"
cat >"$patch_file" <<YAML
machine:
  registries:
    config:
      ${GITLAB_REGISTRY_SERVER}:
        tls:
          ca: ${ca_b64}
        auth:
          username: ${username}
          password: ${token}
YAML

# The nodes cannot resolve the lab names through their own DNS; the hosts entries are set when the
# cluster is created (see lab-hosts-common.sh). Only check them here, never patch.
# shellcheck disable=SC1091
. "$script_dir/lab-hosts-common.sh"
lab_hosts_check || true

mapfile -t ips < <(kubectl get nodes -o json | jq -r '.items[].status.addresses[] | select(.type=="InternalIP") | .address')
((${#ips[@]} > 0)) || die "no nodes found"

for ip in "${ips[@]}"; do
  log "configuring $GITLAB_REGISTRY_SERVER on $ip"
  talosctl -e "$ip" -n "$ip" patch machineconfig --patch @"$patch_file" --mode no-reboot >/dev/null
done

echo
echo "Nodes can now pull from ${GITLAB_REGISTRY_SERVER} (CA trusted, read-only credentials)."
