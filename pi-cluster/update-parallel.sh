#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=_inventory.sh
source "${SCRIPT_DIR}/_inventory.sh"

print_script_banner "$0" "$@"

load_inventory
warn_if_no_ssh_agent

LOG_DIR="$(mktemp -d /tmp/pi-update-XXXXXXXX)"
REMOTE_SCRIPT="/usr/local/bin/myupdate.sh"

echo "Starting parallel updates across ${#NODE_NAMES[@]} node(s) from ${INVENTORY}. Logs: ${LOG_DIR}"
log_cmd "ssh (parallel across ${#NODE_NAMES[@]} nodes): sudo env DEBIAN_FRONTEND=noninteractive ${REMOTE_SCRIPT}"
echo "------------------------------------------------------------------------"

pids=()

for i in "${!NODE_NAMES[@]}"; do
    node_name="${NODE_NAMES[$i]}"
    node_host="${NODE_HOSTS[$i]}"
    node_user="${NODE_USERS[$i]}"
    log_file="${LOG_DIR}/${node_name}.log"

    (
        set +e
        # -n + BatchMode=yes prevent background ssh from contending over /dev/tty
        ssh -n -o BatchMode=yes -o ConnectTimeout=15 \
            ${SSH_KEY_OPTS[@]+"${SSH_KEY_OPTS[@]}"} \
            "${node_user}@${node_host}" \
            "sudo env DEBIAN_FRONTEND=noninteractive ${REMOTE_SCRIPT}" \
            2>&1 | sed -u "s/^/[${node_name}] /" | tee "$log_file"
        exit "${PIPESTATUS[0]}"
    ) &
    pids+=($!)
done

failures=0
for i in "${!pids[@]}"; do
    pid="${pids[$i]}"
    node_name="${NODE_NAMES[$i]}"
    if wait "$pid"; then
        echo "[DONE] ${node_name} succeeded (log: ${LOG_DIR}/${node_name}.log)"
    else
        echo "[FAIL] ${node_name} exited with an error (log: ${LOG_DIR}/${node_name}.log)" >&2
        failures=$((failures + 1))
    fi
done

echo "------------------------------------------------------------------------"
echo "Parallel update finished. Failures: ${failures}/${#NODE_NAMES[@]}"

if [ "$failures" -gt 0 ]; then
    exit 1
fi
