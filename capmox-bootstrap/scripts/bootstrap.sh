#!/usr/bin/env bash
# Create the temporary kind bootstrap cluster and install the providers into it.
set -Eeuo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
. "$script_dir/common.sh"

"$script_dir/install-tools.sh"
"$script_dir/write-config.sh"
"$script_dir/kind.sh" create
"$script_dir/providers.sh" kind

log "bootstrap management cluster is ready"
log "next: $script_dir/talos-cluster.sh"
