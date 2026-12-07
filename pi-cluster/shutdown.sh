#!/usr/bin/env bash
set -euo pipefail

if [ "${1:-}" = "--help" ]; then
    echo "Usage: $0 [shutdown args...]"
    echo "Defaults to '-h now' (immediate halt) when no arguments are given."
    echo "Examples:"
    echo "  $0            # halt all nodes immediately (-h now)"
    echo "  $0 -r now     # reboot all nodes immediately"
    echo "  $0 -r +1      # reboot all nodes in 1 minute"
    echo "  $0 -c         # cancel a pending shutdown/reboot"
    exit 0
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=_inventory.sh
source "${SCRIPT_DIR}/_inventory.sh"

print_script_banner "$0" "$@"

load_inventory
export_ansible_config
warn_if_no_ssh_agent

# Default to immediate halt if no arguments are given
if [ "$#" -eq 0 ]; then
    SHUTDOWN_ARGS="-h now"
else
    SHUTDOWN_ARGS="$*"
fi

# Safety Confirmation Prompt
echo "========================================================================"
echo " WARNING: You are about to broadcast a global shutdown command!"
echo " Target Nodes: ${#NODE_NAMES[@]} node(s) from ${INVENTORY}"
echo " Target Command: sudo shutdown ${SHUTDOWN_ARGS}"
echo "========================================================================"
read -r -p "Are you absolutely sure you want to proceed? (y/N): " CONFIRM

if [[ ! "$CONFIRM" =~ ^[Yy]$ ]]; then
    echo "Operation aborted by user."
    exit 0
fi

echo "Broadcasting 'shutdown ${SHUTDOWN_ARGS}' to all cluster nodes..."

# Execute via Ansible with sudo elevation (--become).
# For immediate halts/reboots ('now' or '+0'), use async fire-and-forget with a
# 2s delay so sshd stays up long enough for Ansible to return cleanly (rc=0).
if [[ " ${SHUTDOWN_ARGS} " != *" -c "* ]] && [[ " ${SHUTDOWN_ARGS} " =~ [[:space:]](now|\+0)[[:space:]] ]]; then
    run_cmd ansible pis -i "$INVENTORY" -B 5 -P 0 -m shell -a "sleep 2 && shutdown ${SHUTDOWN_ARGS}" --become
else
    run_cmd ansible pis -i "$INVENTORY" -m shell -a "shutdown ${SHUTDOWN_ARGS}" --become
fi
