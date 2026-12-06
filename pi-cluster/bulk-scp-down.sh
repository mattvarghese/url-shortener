#!/usr/bin/env bash
set -euo pipefail

if [ "$#" -lt 2 ]; then
    echo "Usage: $0 [scp options...] <remote_path> <local_target_prefix>"
    echo "  Pull wildcard: $0 -r '/var/log/app/*' ./collected/logs"
    echo "  Pull file:     $0 /etc/os-release ./collected/os-release"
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
DEST="${DEST%/}"
OPTS=("${@:1:$#-2}")
REMOTE_SRC="${@:$#-1:1}"
failures=0

for NODE in $NODES; do
    node_dir="${DEST}-${NODE}"

    mkdir -p "$node_dir"
    echo "=== ${NODE} -> ${node_dir} ==="

    # Quote the remote path so remote globs like /path/dir/* expand on the Pi, not locally
    if scp "${OPTS[@]}" "ubuntu@${NODE}:${REMOTE_SRC}" "${node_dir}/"; then
        echo "[OK] ${NODE} -> ${node_dir}/"
    else
        echo "[ERR] ${NODE} -> ${node_dir}/"
        failures=$((failures + 1))
    fi
done

echo "----------------------------------------"
echo "Download finished with ${failures} failure(s)."

