#!/usr/bin/env bash
# Install a GitLab Runner and expose its metrics to Prometheus.
#
#   install-gitlab-runner.sh [default|fastlane|airgap] [--uninstall]
#
# No runner runs untagged jobs (RUN_UNTAGGED=false); every job needs the runner's tag.
# "fastlane" is a second runner that only takes jobs tagged "fastlane" and
# only schedules them on the fastlane nodes (see scripts/nodegroup.sh).
# "airgap" is a runner for jobs tagged "airgap" on the existing worker nodes, in its
# own namespace, where NetworkPolicy limits job pods to the lab's GitLab and registry.
set -Eeuo pipefail

FLAVOR=default
UNINSTALL=0
for arg in "$@"; do
  case "$arg" in
    default|fastlane|airgap) FLAVOR="$arg" ;;
    --uninstall) UNINSTALL=1 ;;
    *) printf 'error: unknown argument: %s\n' "$arg" >&2; exit 1 ;;
  esac
done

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

RUNNER_NAMESPACE="${GITLAB_RUNNER_NAMESPACE:-gitlab-runner}"
RUNNER_RELEASE="${GITLAB_RUNNER_RELEASE:-gitlab-runner-default}"
RUNNER_CHART_VERSION="${GITLAB_RUNNER_CHART_VERSION:-0.96.0}"
RUNNER_CONCURRENCY="${GITLAB_RUNNER_CONCURRENCY:-2}"
RUNNER_TOKEN_SECRET="${GITLAB_RUNNER_TOKEN_SECRET:-gitlab-runner-default-token}"
RUNNER_CA_SECRET="${GITLAB_RUNNER_CA_SECRET:-gitlab-runner-ca}"
RUNNER_DESCRIPTION="${GITLAB_RUNNER_DESCRIPTION:-default}"
RUNNER_TAG="${GITLAB_RUNNER_TAG:-default}"
GITLAB_HOST="${GITLAB_HOST:-gitlab.${LAB_DOMAIN:-lab.home.arpa}}"
NGINX_IP="${NGINX_IP:-172.16.173.222}"
STEPCA_URL="${STEPCA_URL:-https://172.16.173.16:9000}"

# node_selector / node_tolerations for a node group, from the same settings
# scripts/nodegroup.sh uses to label and taint the nodes.
node_group_scheduling() { # group
  local g="$1" up="${1^^}" labels_var taints_var labels taints kv t pad='        '
  labels_var="TALOS_${up}_LABELS"
  taints_var="TALOS_${up}_TAINTS"
  labels="${!labels_var:-runner=true $g=true}"
  taints="${!taints_var:-$g=true:NoSchedule}"
  RUNNER_NODE_SELECTOR="[runners.kubernetes.node_selector]"
  for kv in $labels; do
    RUNNER_NODE_SELECTOR+=$'\n'"${pad}  \"${kv%%=*}\" = \"${kv#*=}\""
  done
  RUNNER_NODE_TOLERATIONS="[runners.kubernetes.node_tolerations]"
  for t in $taints; do
    RUNNER_NODE_TOLERATIONS+=$'\n'"${pad}  \"${t%:*}\" = \"${t##*:}\""
  done
  # The runner manager pod itself is pinned to the group's nodes too.
  RUNNER_NODE_LABEL_SELECTOR=""
  RUNNER_MANAGER_SCHEDULING="nodeSelector:"
  for kv in $labels; do
    RUNNER_NODE_LABEL_SELECTOR+="${RUNNER_NODE_LABEL_SELECTOR:+,}${kv}"
    RUNNER_MANAGER_SCHEDULING+=$'\n'"  \"${kv%%=*}\": \"${kv#*=}\""
  done
  RUNNER_MANAGER_SCHEDULING+=$'\n'"tolerations:"
  for t in $taints; do
    local tkv="${t%:*}"
    RUNNER_MANAGER_SCHEDULING+=$'\n'"  - key: \"${tkv%%=*}\""$'\n'"    operator: \"Equal\""$'\n'"    value: \"${tkv#*=}\""$'\n'"    effect: \"${t##*:}\""
  done
  export RUNNER_NODE_SELECTOR RUNNER_NODE_TOLERATIONS RUNNER_MANAGER_SCHEDULING
}

# run_untagged is false for the default runner too, on purpose: we do NOT want
# it to pick up jobs without tags. Jobs must opt in with tags: [<runner tag>],
# so an untagged job stays pending instead of silently running here. Set to
# true only if you really want a catch-all runner (then recreate the runner:
# --uninstall, then install; the setting is applied at registration only).
RUN_UNTAGGED=false
VALUES_TEMPLATE="gitlab-runner-default-values.yaml.tmpl"
if [[ "$FLAVOR" == fastlane ]]; then
  RUNNER_RELEASE="${GITLAB_RUNNER_FASTLANE_RELEASE:-gitlab-runner-fastlane}"
  RUNNER_CONCURRENCY="${GITLAB_RUNNER_FASTLANE_CONCURRENCY:-$RUNNER_CONCURRENCY}"
  RUNNER_TOKEN_SECRET="${GITLAB_RUNNER_FASTLANE_TOKEN_SECRET:-gitlab-runner-fastlane-token}"
  RUNNER_DESCRIPTION="${GITLAB_RUNNER_FASTLANE_DESCRIPTION:-fastlane}"
  RUNNER_TAG="${GITLAB_RUNNER_FASTLANE_TAG:-fastlane}"
  VALUES_TEMPLATE="gitlab-runner-fastlane-values.yaml.tmpl"

  node_group_scheduling fastlane
fi

if [[ "$FLAVOR" == airgap ]]; then
  RUNNER_NAMESPACE="${GITLAB_RUNNER_AIRGAP_NAMESPACE:-gitlab-runner-airgap}"
  RUNNER_RELEASE="${GITLAB_RUNNER_AIRGAP_RELEASE:-gitlab-runner-airgap}"
  RUNNER_CONCURRENCY="${GITLAB_RUNNER_AIRGAP_CONCURRENCY:-$RUNNER_CONCURRENCY}"
  RUNNER_TOKEN_SECRET="${GITLAB_RUNNER_AIRGAP_TOKEN_SECRET:-gitlab-runner-airgap-token}"
  RUNNER_DESCRIPTION="${GITLAB_RUNNER_AIRGAP_DESCRIPTION:-airgap}"
  RUNNER_TAG="${GITLAB_RUNNER_AIRGAP_TAG:-airgap}"
  VALUES_TEMPLATE="gitlab-runner-airgap-values.yaml.tmpl"
  # No dedicated airgap nodes: use existing workers and confine pods with NetworkPolicy.
  RUNNER_NODE_SELECTOR=""
  RUNNER_NODE_TOLERATIONS=""
  RUNNER_MANAGER_SCHEDULING=""
  export RUNNER_NODE_SELECTOR RUNNER_NODE_TOLERATIONS RUNNER_MANAGER_SCHEDULING

  # The lab network (for the Kubernetes API) and optional extra destinations
  # for job pods, e.g. a package mirror.
  LAB_CIDR="${GITLAB_RUNNER_AIRGAP_LAB_CIDR:-${NGINX_IP%.*}.0/24}"
  AIRGAP_EXTRA_EGRESS=""
  for cidr in ${GITLAB_RUNNER_AIRGAP_ALLOW_CIDRS:-}; do
    AIRGAP_EXTRA_EGRESS+="    - to:"$'\n'"        - ipBlock:"$'\n'"            cidr: ${cidr}"$'\n'
  done
  export LAB_CIDR AIRGAP_EXTRA_EGRESS NGINX_IP RUNNER_RELEASE
fi

export GITLAB_HOST RUNNER_NAMESPACE RUNNER_CONCURRENCY
export RUNNER_TOKEN_SECRET RUNNER_CA_SECRET

CLUSTER_DIR="$root_dir/cluster"
KUBECONFIG_FILE="$CLUSTER_DIR/kubeconfig"
RENDERED_DIR="$CLUSTER_DIR/rendered"
VALUES_FILE="$RENDERED_DIR/gitlab-runner-${FLAVOR}-values.yaml"
ROOT_CERT="$RENDERED_DIR/step-ca-roots.pem"

log() { printf '==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

for cmd in helm kubectl curl jq envsubst; do
  command -v "$cmd" >/dev/null 2>&1 || die "required command not found: $cmd"
done

[[ -f "$KUBECONFIG_FILE" ]] || die "missing $KUBECONFIG_FILE; run 'make cluster' first"
export KUBECONFIG="$KUBECONFIG_FILE"

# The fastlane runner needs its dedicated nodes: create them if there are none
# (idempotent), then require at least one Ready. Set
# GITLAB_RUNNER_AUTO_NODES=false to only check and fail instead of creating.
ready_group_nodes() {
  kubectl get nodes -l "$RUNNER_NODE_LABEL_SELECTOR" --no-headers 2>/dev/null |
    awk '$2 == "Ready" {n++} END {print n+0}'
}
if ((!UNINSTALL)) && [[ "$FLAVOR" == fastlane ]]; then
  if (($(ready_group_nodes) == 0)); then
    if [[ "${GITLAB_RUNNER_AUTO_NODES:-true}" == "true" ]]; then
      log "no Ready $FLAVOR nodes (labels: $RUNNER_NODE_LABEL_SELECTOR); creating them"
      "$script_dir/nodegroup.sh" "$FLAVOR" create
    fi
    for _ in $(seq 1 60); do
      (($(ready_group_nodes) > 0)) && break
      sleep 5
    done
    (($(ready_group_nodes) > 0)) ||
      die "no Ready $FLAVOR nodes (labels: $RUNNER_NODE_LABEL_SELECTOR); run 'make $FLAVOR-create' first"
  fi
  log "$FLAVOR nodes: $(kubectl get nodes -l "$RUNNER_NODE_LABEL_SELECTOR" -o name | tr '\n' ' ')"
fi

if ((UNINSTALL)); then
  log "uninstalling $RUNNER_RELEASE"
  if [[ "$FLAVOR" == airgap ]]; then
    kubectl -n "$RUNNER_NAMESPACE" delete networkpolicy/airgap-jobs \
      networkpolicy/airgap-runner-manager --ignore-not-found=true >/dev/null 2>&1 || true
  fi

  # Remove the runner's entry in GitLab too. A runner can delete itself with
  # its own authentication token, so no admin token is needed. This must happen
  # before the token secret is deleted.
  deregistered=0
  runner_token="$(kubectl -n "$RUNNER_NAMESPACE" get secret/"$RUNNER_TOKEN_SECRET" \
    -o jsonpath='{.data.runner-token}' 2>/dev/null | base64 -d 2>/dev/null || true)"
  if [[ -n "$runner_token" ]]; then
    [[ -s "$ROOT_CERT" ]] || curl -sk --max-time 10 "${STEPCA_URL}/roots.pem" -o "$ROOT_CERT" || true
    ca_args=()
    [[ -s "$ROOT_CERT" ]] && ca_args=(--cacert "$ROOT_CERT")
    code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 20 \
      "${ca_args[@]}" \
      --resolve "${GITLAB_HOST}:443:${NGINX_IP}" \
      -X DELETE "https://${GITLAB_HOST}/api/v4/runners" \
      --data-urlencode "token=${runner_token}" 2>/dev/null || true)"
    if [[ "$code" == 204 ]]; then
      deregistered=1
      log "removed runner \"$RUNNER_DESCRIPTION\" from GitLab"
    else
      log "warning: GitLab did not remove the runner (HTTP ${code:-none})"
    fi
  fi

  helm uninstall "$RUNNER_RELEASE" -n "$RUNNER_NAMESPACE" 2>/dev/null || true
  kubectl -n "$RUNNER_NAMESPACE" delete secret/"$RUNNER_TOKEN_SECRET" \
    secret/"$RUNNER_CA_SECRET" --ignore-not-found=true >/dev/null 2>&1 || true
  if ((deregistered)); then
    printf '\nRunner removed, including its entry in GitLab.\n'
  else
    printf '\nRunner removed from the cluster, but its entry may still be listed in GitLab.\nDelete it under Admin -> CI/CD -> Runners.\n'
  fi
  exit 0
fi

kubectl -n gitlab get deployment/gitlab-toolbox >/dev/null 2>&1 ||
  die "GitLab toolbox not found; run 'make gitlab' first"

[[ -s "$ROOT_CERT" ]] || {
  kubectl create namespace "$RUNNER_NAMESPACE" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  curl -sk --max-time 10 "${STEPCA_URL}/roots.pem" -o "$ROOT_CERT"
}
[[ -s "$ROOT_CERT" ]] || die "missing step-ca root certificate"

log "creating namespace and CA secret"
kubectl create namespace "$RUNNER_NAMESPACE" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
kubectl -n "$RUNNER_NAMESPACE" create secret generic "$RUNNER_CA_SECRET" \
  --from-file=ca.crt="$ROOT_CERT" \
  --dry-run=client -o yaml | kubectl apply -f - >/dev/null

registry_token() {
  local pat response
  pat="$(kubectl -n gitlab exec deployment/gitlab-toolbox -c toolbox -- \
    gitlab-rails runner '
      user = User.find_by_username("root")
      token = user.personal_access_tokens.create!(
        name: "runner-setup",
        scopes: ["api"],
        expires_at: 1.day.from_now
      )
      token.set_token(SecureRandom.hex(20))
      token.save!
      puts token.token
    ' 2>/dev/null | grep -E '^[A-Za-z0-9_-]{20,}$' | tail -1)"
  [[ -n "$pat" ]] || die "could not create a GitLab API token"

  response="$(curl -fsS --cacert "$ROOT_CERT" \
    --resolve "${GITLAB_HOST}:443:${NGINX_IP}" \
    -X POST "https://${GITLAB_HOST}/api/v4/user/runners" \
    -H "PRIVATE-TOKEN: ${pat}" \
    --data-urlencode 'runner_type=instance_type' \
    --data-urlencode "description=${RUNNER_DESCRIPTION}" \
    --data-urlencode "tag_list=${RUNNER_TAG}" \
    --data-urlencode "run_untagged=${RUN_UNTAGGED}" \
    --data-urlencode 'locked=false')" ||
    die "GitLab runner registration API failed"

  kubectl -n gitlab exec deployment/gitlab-toolbox -c toolbox -- \
    gitlab-rails runner 'PersonalAccessToken.where(name: "runner-setup").destroy_all' \
    >/dev/null 2>&1 || true

  jq -r '.token // empty' <<<"$response"
}

if kubectl -n "$RUNNER_NAMESPACE" get secret/"$RUNNER_TOKEN_SECRET" >/dev/null 2>&1; then
  log "using existing runner token secret"
else
  log "creating ${FLAVOR} runner in GitLab"
  token="$(registry_token)"
  [[ -n "$token" ]] || die "GitLab did not return a runner token"
  kubectl -n "$RUNNER_NAMESPACE" create secret generic "$RUNNER_TOKEN_SECRET" \
    --from-literal=runner-token="$token" \
    --from-literal=runner-registration-token="" \
    --dry-run=client -o yaml | kubectl apply -f - >/dev/null
fi

mkdir -p "$RENDERED_DIR"

if [[ "$FLAVOR" == airgap ]]; then
  # Policies first, so job pods are never started unrestricted.
  log "applying airgap NetworkPolicies in $RUNNER_NAMESPACE"
  envsubst '${RUNNER_NAMESPACE} ${RUNNER_RELEASE} ${NGINX_IP} ${LAB_CIDR} ${AIRGAP_EXTRA_EGRESS}' \
    < "$root_dir/config/gitlab-runner-airgap-networkpolicy.yaml.tmpl" \
    > "$RENDERED_DIR/gitlab-runner-airgap-networkpolicy.yaml"
  kubectl apply -f "$RENDERED_DIR/gitlab-runner-airgap-networkpolicy.yaml" >/dev/null
fi

envsubst '${GITLAB_HOST} ${RUNNER_CONCURRENCY} ${RUNNER_CA_SECRET} ${RUNNER_TOKEN_SECRET} ${RUNNER_NAMESPACE} ${RUNNER_NODE_SELECTOR} ${RUNNER_NODE_TOLERATIONS} ${RUNNER_MANAGER_SCHEDULING}' \
  < "$root_dir/config/$VALUES_TEMPLATE" > "$VALUES_FILE"

log "installing $RUNNER_RELEASE ($RUNNER_CHART_VERSION)"
helm repo add gitlab https://charts.gitlab.io --force-update >/dev/null
helm repo update gitlab >/dev/null
helm upgrade --install "$RUNNER_RELEASE" gitlab/gitlab-runner \
  --namespace "$RUNNER_NAMESPACE" \
  --version "$RUNNER_CHART_VERSION" \
  --values "$VALUES_FILE" \
  --wait --timeout 10m

log "runner resources"
kubectl -n "$RUNNER_NAMESPACE" get deployment,service,servicemonitor

cat <<EOF

Runner "${FLAVOR}" is installed.

  GitLab runner entry: ${RUNNER_DESCRIPTION}
  Tag:                 ${RUNNER_TAG}
  Metrics:             http://${RUNNER_RELEASE}.${RUNNER_NAMESPACE}.svc.cluster.local:9252/metrics
  ServiceMonitor:      ${RUNNER_RELEASE} (namespace ${RUNNER_NAMESPACE})

Jobs using this runner need:

  tags: [${RUNNER_TAG}]

run_untagged is ${RUN_UNTAGGED} for this runner.

Uninstall with:

  ./scripts/install-gitlab-runner.sh ${FLAVOR} --uninstall
EOF
