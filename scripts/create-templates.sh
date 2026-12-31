#!/usr/bin/env bash
set -Eeuo pipefail
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "$script_dir/lib.sh"
action="$(basename "${BASH_SOURCE[0]}" .sh)"
dispatch "$action" "$@"
