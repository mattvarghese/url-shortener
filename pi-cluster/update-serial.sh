#!/usr/bin/env bash
set -euo pipefail

# Runs /usr/local/bin/myupdate.sh serially over SSH with live streaming output.
# Prefer ./update-parallel.sh for routine cluster updates — it runs all nodes in parallel (much faster) with per-node logs.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=_inventory.sh
source "${SCRIPT_DIR}/_inventory.sh"

print_script_banner "$0" "$@"

load_inventory
warn_if_no_ssh_agent

REMOTE_SCRIPT="/usr/local/bin/myupdate.sh"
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
    echo " >>> MAINTENANCE CYCLE: ${node_name} (${node_user}@${node_host}) <<<"
    echo "========================================================================"

    rc=0
    log_cmd ssh "${node_user}@${node_host}" "sudo env DEBIAN_FRONTEND=noninteractive ${REMOTE_SCRIPT}"
    ssh ${TTY_OPTS[@]+"${TTY_OPTS[@]}"} \
        ${SSH_KEY_OPTS[@]+"${SSH_KEY_OPTS[@]}"} \
        "${node_user}@${node_host}" \
        "sudo env DEBIAN_FRONTEND=noninteractive ${REMOTE_SCRIPT}" || rc=$?

    if [ "$rc" -eq 0 ]; then
        echo "[DONE] ${node_name} succeeded"
    else
        echo "[FAIL] ${node_name} exited with status ${rc}" >&2
        failures=$((failures + 1))
    fi
    echo ""
done

echo "------------------------------------------------------------------------"
echo "Serial update finished. Failures: ${failures}/${#NODE_NAMES[@]}"

if [ "$failures" -gt 0 ]; then
    exit 1
fi
