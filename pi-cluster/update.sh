#!/usr/bin/env bash

# ./broadcast.sh sudo myupdate.sh

# Above option will work, but won't stream output realtime
# So instead we do the below.
# This loses parallelism, but gives us streaming output.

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

for NODE in $NODES; do
    echo "========================================================================"
    echo " >>> MAINTENANCE CYCLE: $NODE <<<"
    echo "========================================================================"

    ssh -t "ubuntu@${NODE}" "sudo myupdate.sh"
    echo ""
done
