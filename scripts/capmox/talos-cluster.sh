#!/usr/bin/env bash
# CAPMOX cluster target delegates to the reusable bootstrapper folder.
set -Eeuo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root_dir="$(cd "$script_dir/../.." && pwd)"

exec "$root_dir/capmox-bootstrap/scripts/talos-cluster.sh" "$@"
