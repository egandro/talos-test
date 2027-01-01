#!/usr/bin/env bash
# Download pinned kind and clusterctl binaries into capmox-bootstrap/.tools/bin.
set -Eeuo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
. "$script_dir/common.sh"

require_cmd curl
require_cmd sha256sum

case "$(uname -m)" in
  x86_64|amd64) arch=amd64 ;;
  aarch64|arm64) arch=arm64 ;;
  *) die "unsupported architecture: $(uname -m)" ;;
esac

mkdir -p "$BIN_DIR" "$TOOLS_DIR"
chmod 755 "$TOOLS_DIR" "$BIN_DIR"

install_kind() {
  local marker="$TOOLS_DIR/kind.version" tmp base url sha_url expected actual
  if [[ -x "$KIND_BIN" && -f "$marker" && "$(cat "$marker")" == "$KIND_VERSION" ]]; then
    log "kind $KIND_VERSION already installed"
    return 0
  fi
  base="https://kind.sigs.k8s.io/dl/${KIND_VERSION}/kind-linux-${arch}"
  url="$base"
  sha_url="${base}.sha256sum"
  tmp="$(mktemp "$TOOLS_DIR/kind.XXXXXX")"
  log "downloading kind $KIND_VERSION"
  curl -fsSL "$url" -o "$tmp"
  expected="$(curl -fsSL "$sha_url" | awk '{print $1}')"
  [[ -n "$expected" ]] || die "could not fetch kind checksum from $sha_url"
  actual="$(sha256sum "$tmp" | awk '{print $1}')"
  [[ "$actual" == "$expected" ]] || die "kind checksum mismatch (got $actual, expected $expected)"
  chmod 755 "$tmp"
  mv -f "$tmp" "$KIND_BIN"
  printf '%s\n' "$KIND_VERSION" > "$marker"
}

install_clusterctl() {
  local marker="$TOOLS_DIR/clusterctl.version" tmp url
  if [[ -x "$CLUSTERCTL_BIN" && -f "$marker" && "$(cat "$marker")" == "$CLUSTERCTL_VERSION" ]]; then
    log "clusterctl $CLUSTERCTL_VERSION already installed"
    return 0
  fi
  url="https://github.com/kubernetes-sigs/cluster-api/releases/download/${CLUSTERCTL_VERSION}/clusterctl-linux-${arch}"
  tmp="$(mktemp "$TOOLS_DIR/clusterctl.XXXXXX")"
  log "downloading clusterctl $CLUSTERCTL_VERSION"
  curl -fsSL "$url" -o "$tmp"
  chmod 755 "$tmp"
  mv -f "$tmp" "$CLUSTERCTL_BIN"
  printf '%s\n' "$CLUSTERCTL_VERSION" > "$marker"
}

install_kind
install_clusterctl
log "tools ready in $BIN_DIR"
