#!/usr/bin/env bash
set -euo pipefail

# Exit immediately if no arguments are provided
if [ "$#" -eq 0 ]; then
    echo "Usage: $0 <command>" >&2
    echo "Example: $0 free -h" >&2
    echo "Example: $0 \"df -h | grep sda\"" >&2
    exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=_inventory.sh
source "${SCRIPT_DIR}/_inventory.sh"

print_script_banner "$0" "$@"

load_inventory
export_ansible_config
warn_if_no_ssh_agent

# Run the command and prepend a clean separator line before every host block
log_cmd ansible pis -i "$INVENTORY" -m shell -a "$*"
ansible pis -i "$INVENTORY" -m shell -a "$*" | sed "s/^\([^ ]* | .*\)$/\n========================================================================\n\1/"
