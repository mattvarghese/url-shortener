#!/usr/bin/env bash

# Ensure hosts.ini exists in the parent folder to dynamically grab our hostnames
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INVENTORY="${SCRIPT_DIR}/../hosts.ini"

if [ ! -f "$INVENTORY" ]; then
    echo "Error: hosts.ini not found at ${INVENTORY}"
    exit 1
fi

# Extract hostnames dynamically from the [pis] block in hosts.ini
# This filters out inventory comments, empty lines, and section headers
NODES=$(awk '/^\[pis\]/{flag=1;next}/^\[/{flag=0}flag && NF && !/^#/{print $1}' "$INVENTORY")

if [ -z "$NODES" ]; then
    echo "Error: No nodes found under the [pis] section in hosts.ini"
    exit 1
fi

LOG_DIR="/tmp/pi-update-$(date +%Y%m%d-%H%M%S)"
REMOTE_SCRIPT="/usr/local/bin/myupdate.sh"

mkdir -p "$LOG_DIR"
echo "Starting parallel updates across nodes from ${INVENTORY}. Logs: ${LOG_DIR}"
echo "------------------------------------------------------------------------"

pids=()
nodes_arr=()

for NODE in $NODES; do
    nodes_arr+=("$NODE")
    log_file="${LOG_DIR}/${NODE}.log"

    (
        # -n keeps ssh from reading stdin; DEBIAN_FRONTEND=noninteractive avoids interactive prompts
        ssh -n "ubuntu@${NODE}" "sudo DEBIAN_FRONTEND=noninteractive ${REMOTE_SCRIPT}" \
            2>&1 | sed -u "s/^/[${NODE}] /" | tee "$log_file"
        exit "${PIPESTATUS[0]}"
    ) &
    pids+=($!)
done

failures=0
for idx in "${!pids[@]}"; do
    pid="${pids[$idx]}"
    node="${nodes_arr[$idx]}"
    if wait "$pid"; then
        echo "[DONE] ${node} succeeded (log: ${LOG_DIR}/${node}.log)"
    else
        echo "[FAIL] ${node} exited with an error (log: ${LOG_DIR}/${node}.log)"
        failures=$((failures + 1))
    fi
done

echo "------------------------------------------------------------------------"
echo "Parallel update finished. Failures: ${failures}/${#nodes_arr[@]}"
