#!/usr/bin/env bash
set -euo pipefail

usage() {
    echo "Usage: $0 [-y|--yes] [interval_minutes]"
    echo "Schedule staggered reboots across all nodes in [pis] (default: 5 minutes apart)."
    echo "Options:"
    echo "  -y, --yes    Skip interactive confirmation prompt"
    echo "  -h, --help   Show this help message"
}

ORIG_ARGS=("$@")
AUTO_YES=0
INTERVAL_MINUTES=""

while [ "$#" -gt 0 ]; do
    case "$1" in
        -h|--help)
            usage
            exit 0
            ;;
        -y|--yes)
            AUTO_YES=1
            shift
            ;;
        -*)
            echo "Error: Unknown option '$1'" >&2
            usage >&2
            exit 1
            ;;
        *)
            if [ -n "$INTERVAL_MINUTES" ]; then
                echo "Error: Unexpected extra argument '$1'" >&2
                usage >&2
                exit 1
            fi
            INTERVAL_MINUTES="$1"
            shift
            ;;
    esac
done

INTERVAL_MINUTES="${INTERVAL_MINUTES:-5}"
if [[ ! "$INTERVAL_MINUTES" =~ ^[1-9][0-9]*$ ]]; then
    echo "Error: interval_minutes must be a positive integer (got '${INTERVAL_MINUTES}')." >&2
    usage >&2
    exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=_inventory.sh
source "${SCRIPT_DIR}/_inventory.sh"

print_script_banner "$0" ${ORIG_ARGS[@]+"${ORIG_ARGS[@]}"}

load_inventory
warn_if_no_ssh_agent

TOTAL_SPAN=$(( ${#NODE_NAMES[@]} * INTERVAL_MINUTES ))
if [ "$AUTO_YES" -ne 1 ]; then
    echo "========================================================================"
    echo " WARNING: You are about to schedule staggered reboots!"
    echo " Target Nodes: ${#NODE_NAMES[@]} node(s) from ${INVENTORY}"
    echo " Schedule:     +${INTERVAL_MINUTES}m to +${TOTAL_SPAN}m (${INTERVAL_MINUTES}m apart)"
    echo "========================================================================"
    read -r -p "Are you absolutely sure you want to proceed? (y/N): " CONFIRM

    if [[ ! "$CONFIRM" =~ ^[Yy]$ ]]; then
        echo "Operation aborted by user."
        exit 0
    fi
fi

pids=()
idx=1

for i in "${!NODE_NAMES[@]}"; do
    node_name="${NODE_NAMES[$i]}"
    node_host="${NODE_HOSTS[$i]}"
    node_user="${NODE_USERS[$i]}"
    delay=$((idx * INTERVAL_MINUTES))
    log_cmd ssh "${node_user}@${node_host}" "sudo shutdown -r +${delay}"

    (
        rc=0
        ssh -n -o BatchMode=yes -o ConnectTimeout=15 \
            ${SSH_KEY_OPTS[@]+"${SSH_KEY_OPTS[@]}"} \
            "${node_user}@${node_host}" "sudo shutdown -r +${delay}" || rc=$?
        if [ "$rc" -eq 0 ]; then
            echo "[OK] ${node_name}: reboot scheduled in +${delay}m"
        else
            echo "[ERR] ${node_name}: ssh/shutdown exited with status ${rc}" >&2
        fi
        exit "$rc"
    ) &
    pids+=($!)

    idx=$((idx + 1))
done

failures=0
for pid in "${pids[@]}"; do
    if ! wait "$pid"; then
        failures=$((failures + 1))
    fi
done

echo "------------------------------------------------------------------------"
echo "Staggered reboot scheduling finished. Failures: ${failures}/${#NODE_NAMES[@]}"

if [ "$failures" -gt 0 ]; then
    exit 1
fi
