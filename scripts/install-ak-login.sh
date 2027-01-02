#!/usr/bin/env bash
# Log the local Artifact Keeper CLI ("ak") in to the lab Artifact Keeper as its admin user
# (AK_ADMIN_USER, default admin, with AK_ADMIN_PASSWORD), the counterpart of install-glab-login.sh.
#
#   install-ak-login.sh              add the lab instance to ak and log in (re-running logs in again)
#   install-ak-login.sh --uninstall  log out and remove the lab instance from ak
#   install-ak-login.sh --manual     print how to undo it by hand
#
# Only the lab instance is touched; other instances in ak's config are never changed, and the
# script refuses any host outside the lab domain. If ak is not installed it says so and exits.
# ak cannot store a CA path, so the step-ca root is copied next to ak's config and ak needs
# AK_CA_CERT (or --ca-cert) pointing at it; the script prints the export line.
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
AK_HOST="${AK_HOST:-artifacts.${LAB_DOMAIN}}"
AK_ADMIN_USER="${AK_ADMIN_USER:-admin}"
AK_ADMIN_PASSWORD="${AK_ADMIN_PASSWORD:-LabArtifactKeeper2026!}"
NGINX_IP="${OFFICE_INGRESS_IP:?set OFFICE_INGRESS_IP in config/network.env}"
STEPCA_URL="${STEPCA_URL:?set STEPCA_URL in config/network.env}"
AK_URL="https://${AK_HOST}"
AK_INSTANCE_NAME="${AK_INSTANCE_NAME:-$AK_HOST}"

# SAFETY: lab host only, never production.
if [[ "$AK_HOST" != *".${LAB_DOMAIN}" || "$AK_HOST" == *keepit.com* ]]; then
  printf 'error: refusing to touch ak for %s: not a host under .%s\n' "$AK_HOST" "$LAB_DOMAIN" >&2
  exit 1
fi

CLUSTER_DIR="$root_dir/cluster"
ROOT_CERT="$CLUSTER_DIR/rendered/step-ca-roots.pem"
AK_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/artifact-keeper"
AK_CA="$AK_DIR/${AK_HOST}-ca.pem"

log() { printf '==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

manual_uninstall() {
  cat <<EOM
Manual removal of the lab login (only the ${AK_INSTANCE_NAME} instance; never touch other instances)

  ak auth logout ${AK_INSTANCE_NAME}
  ak instance remove ${AK_INSTANCE_NAME}
  rm -f ${AK_CA}
  unset AK_CA_CERT            # if you exported it in your shell profile
  ak instance list            # other instances are unchanged

ak's config file: $(command -v ak >/dev/null 2>&1 && ak config path 2>/dev/null || echo "$AK_DIR/config.toml")

Or simply:  make ak-logout
EOM
}

UNINSTALL=0
case "${1:-}" in
  "") ;;
  --uninstall) UNINSTALL=1 ;;
  --manual|--help|-h) manual_uninstall; exit 0 ;;
  *) die "unknown argument: $1 (use --uninstall or --manual)" ;;
esac

if ! command -v ak >/dev/null 2>&1; then
  echo "ak is not installed; nothing to do (see docs/artifact-keeper.md, \"Artifact Keeper CLI\")"
  exit 0
fi

if ((UNINSTALL)); then
  log "removing $AK_INSTANCE_NAME from ak"
  ak --no-input auth logout "$AK_INSTANCE_NAME" >/dev/null 2>&1 || true
  ak --no-input instance remove "$AK_INSTANCE_NAME" --yes >/dev/null 2>&1 || true
  rm -f "$AK_CA"
  if ak instance list 2>/dev/null | grep -qF "$AK_HOST"; then
    echo "warning: $AK_HOST is still configured in ak; remove it by hand:" >&2
    echo "         ./scripts/install-ak-login.sh --manual" >&2
    exit 1
  fi
  echo "ak no longer has the lab instance $AK_HOST; other instances were not touched."
  exit 0
fi

getent hosts "$AK_HOST" >/dev/null 2>&1 ||
  echo "warning: $AK_HOST does not resolve on this machine; add '$NGINX_IP $AK_HOST' to /etc/hosts for ak to work" >&2

mkdir -p "$AK_DIR" "$(dirname "$ROOT_CERT")"
[[ -s "$ROOT_CERT" ]] || curl -sk --max-time 10 "${STEPCA_URL}/roots.pem" -o "$ROOT_CERT"
[[ -s "$ROOT_CERT" ]] || die "missing step-ca root certificate"
install -m 0644 "$ROOT_CERT" "$AK_CA"

code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 15 --cacert "$AK_CA" \
  --resolve "${AK_HOST}:443:${NGINX_IP}" "${AK_URL}/health" 2>/dev/null || true)"
[[ "$code" == 200 ]] ||
  die "Artifact Keeper is not answering at ${AK_URL}/health (HTTP ${code:-none}); run 'make artifact-keeper' first"

log "logging ak in to $AK_URL as $AK_ADMIN_USER"
printf '%s\n' "$AK_ADMIN_PASSWORD" |
  AK_CA_CERT="$AK_CA" ak --no-input auth login "$AK_URL" --username "$AK_ADMIN_USER" --password-stdin ||
  die "ak login failed (check AK_ADMIN_USER / AK_ADMIN_PASSWORD; first start may require a password change, see: AK_CA_CERT=$AK_CA ak auth setup-status)"

cat <<EOM

ak is logged in to ${AK_URL} as ${AK_ADMIN_USER}.

  Config:   $(ak config path 2>/dev/null || echo "$AK_DIR/config.toml") (only the ${AK_INSTANCE_NAME} instance was added)
  CA:       ${AK_CA}
  Use:      export AK_CA_CERT=${AK_CA}     # step-ca root; ak cannot store it, so set it in your shell
            ak auth whoami
            ak repo list
  Remove:   make ak-logout   (manual steps: ./scripts/install-ak-login.sh --manual)
EOM
