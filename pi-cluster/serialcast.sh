#!/usr/bin/env bash
set -euo pipefail

# Examples:
#   ./serialcast.sh sensors
#   ./serialcast.sh cat /sys/class/thermal/thermal_zone0/temp
#   ./serialcast.sh sudo vcgencmd get_throttled   # requires raspi-utils
#   ./serialcast.sh df -h
#   ./serialcast.sh sudo /usr/local/bin/myupdate.sh

if [ "$#" -eq 0 ]; then
    echo "Error: No command specified." >&2
    echo "Usage: $0 <command>" >&2
    echo "Example: $0 free -h" >&2
    echo "Example: $0 sudo /usr/local/bin/myupdate.sh" >&2
    exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=_inventory.sh
source "${SCRIPT_DIR}/_inventory.sh"

print_script_banner "$0" "$@"

load_inventory
warn_if_no_ssh_agent

REMOTE_COMMAND="$*"
TTY_OPTS=()
if [ -t 0 ]; then
    TTY_OPTS=(-t)
fi

failures=0
for i in "${!NODE_NAMES[@]}"; do
    node_name="${NODE_NAMES[$i]}"
    node_host="${NODE_HOSTS[$i]}"
    node_user="${NODE_USERS[$i]}"

    echo "========================================================================"
    date
    echo " >>> EXECUTING ON: ${node_name} (${node_user}@${node_host}) <<<"
    echo " Command: ${REMOTE_COMMAND}"
    echo "========================================================================"
    echo ""

    rc=0
    log_cmd ssh "${node_user}@${node_host}" "$REMOTE_COMMAND"
    ssh ${TTY_OPTS[@]+"${TTY_OPTS[@]}"} \
        ${SSH_KEY_OPTS[@]+"${SSH_KEY_OPTS[@]}"} \
        "${node_user}@${node_host}" "$REMOTE_COMMAND" || rc=$?

    if [ "$rc" -ne 0 ]; then
        echo "[ERR] ${node_name} exited with status ${rc}" >&2
        failures=$((failures + 1))
    fi
    echo ""
done

echo "========================================================================"
date
echo "Serial broadcast complete. Failures: ${failures}/${#NODE_NAMES[@]}"
echo "========================================================================"
echo ""

if [ "$failures" -gt 0 ]; then
    exit 1
fi
