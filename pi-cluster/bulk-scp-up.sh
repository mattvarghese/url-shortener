#!/usr/bin/env bash
set -euo pipefail

if [ "$#" -lt 2 ]; then
    echo "Usage: $0 [scp options...] <local_source...> <remote_dest>" >&2
    echo "  Upload file: $0 myupdate.sh /tmp/myupdate.sh" >&2
    echo "  Upload dir:  $0 -r ./config /home/ubuntu/config" >&2
    exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=_inventory.sh
source "${SCRIPT_DIR}/_inventory.sh"

print_script_banner "$0" "$@"

load_inventory
warn_if_no_ssh_agent

DEST="${!#}"
ARGS=("${@:1:$#-1}")
failures=0

for i in "${!NODE_NAMES[@]}"; do
    node_name="${NODE_NAMES[$i]}"
    node_host="${NODE_HOSTS[$i]}"
    node_user="${NODE_USERS[$i]}"

    echo "=== ${node_name} (${node_user}@${node_host}) ==="
    if run_cmd scp ${SSH_KEY_OPTS[@]+"${SSH_KEY_OPTS[@]}"} "${ARGS[@]}" "${node_user}@${node_host}:${DEST}"; then
        echo "[OK] ${node_name}:${DEST}"
    else
        echo "[ERR] ${node_name}:${DEST}" >&2
        failures=$((failures + 1))
    fi
done

echo "----------------------------------------"
echo "Upload finished with ${failures} failure(s)."

if [ "$failures" -gt 0 ]; then
    exit 1
fi
