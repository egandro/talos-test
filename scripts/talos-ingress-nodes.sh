#!/usr/bin/env bash
set -Eeuo pipefail
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "$script_dir/lib.sh"
exec "$ROOT_DIR/capmox-bootstrap/scripts/talos-ingress-nodes.sh" "$@"
