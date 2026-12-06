#!/usr/bin/env bash
set -euo pipefail

if [ "$#" -lt 2 ]; then
    echo "Usage: $0 [scp options...] <local_source...> <remote_dest>"
    echo "  Upload file: $0 myupdate.sh /tmp/myupdate.sh"
    echo "  Upload dir:  $0 -r ./config /home/ubuntu/config"
    exit 1
fi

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

DEST="${!#}"
ARGS=("${@:1:$#-1}")
failures=0

for NODE in $NODES; do
    echo "=== ${NODE} ==="
    if scp "${ARGS[@]}" "ubuntu@${NODE}:${DEST}"; then
        echo "[OK] ${NODE}:${DEST}"
    else
        echo "[ERR] ${NODE}:${DEST}"
        failures=$((failures + 1))
    fi
done

echo "----------------------------------------"
echo "Upload finished with ${failures} failure(s)."

