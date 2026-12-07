#!/usr/bin/env bash
set -euo pipefail

if [ "$#" -lt 2 ]; then
    echo "Usage: $0 [scp options...] <remote_path> <local_target_prefix>" >&2
    echo "  Pull wildcard: $0 -r '/var/log/app/*' ./collected/logs" >&2
    echo "  Pull file:     $0 /etc/os-release ./collected/os-release" >&2
    exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=_inventory.sh
source "${SCRIPT_DIR}/_inventory.sh"

print_script_banner "$0" "$@"

load_inventory
warn_if_no_ssh_agent

DEST="${!#}"
DEST="${DEST%/}"
if [ -z "$DEST" ]; then
    echo "Error: local_target_prefix cannot be '/' or empty." >&2
    exit 1
fi

OPTS=("${@:1:$#-2}")
REMOTE_SRC="${@:$#-1:1}"
failures=0

for i in "${!NODE_NAMES[@]}"; do
    node_name="${NODE_NAMES[$i]}"
    node_host="${NODE_HOSTS[$i]}"
    node_user="${NODE_USERS[$i]}"
    node_dir="${DEST}-${node_name}"

    mkdir -p "$node_dir"
    echo "=== ${node_name} (${node_user}@${node_host}) -> ${node_dir} ==="

    # Quote the remote path so remote globs like /path/dir/* expand on the Pi, not locally
    if run_cmd scp ${SSH_KEY_OPTS[@]+"${SSH_KEY_OPTS[@]}"} \
        ${OPTS[@]+"${OPTS[@]}"} \
        "${node_user}@${node_host}:${REMOTE_SRC}" "${node_dir}/"; then
        echo "[OK] ${node_name} -> ${node_dir}/"
    else
        echo "[ERR] ${node_name} -> ${node_dir}/" >&2
        failures=$((failures + 1))
    fi
done

echo "----------------------------------------"
echo "Download finished with ${failures} failure(s)."

if [ "$failures" -gt 0 ]; then
    exit 1
fi
