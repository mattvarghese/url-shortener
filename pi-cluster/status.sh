#!/usr/bin/env bash
set -euo pipefail

usage() {
    echo "Usage: $0 [-h|--help]"
    echo "Display live OS & K3s health across every node in hosts.ini [pis]"
    echo "(including agentless control-plane nodes excluded from 'kubectl top nodes')."
    echo "Requires no sudo and no extra packages on the Pis."
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "Error: Unknown argument '$1'" >&2
            usage >&2
            exit 1
            ;;
    esac
done

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=_inventory.sh
source "${SCRIPT_DIR}/_inventory.sh"

load_inventory
warn_if_no_ssh_agent

TMP_DIR="$(mktemp -d /tmp/pi-status-XXXXXXXX)"
trap 'rm -rf "$TMP_DIR"' EXIT

# Single read-only probe per node: zero sudo, zero extra packages
REMOTE_PROBE='
k3s="none"
if [ "$(systemctl show -p LoadState --value k3s.service 2>/dev/null || true)" = "loaded" ]; then
    st="$(systemctl is-active k3s.service 2>/dev/null || true)"
    k3s="server:${st:-unknown}"
elif [ "$(systemctl show -p LoadState --value k3s-agent.service 2>/dev/null || true)" = "loaded" ]; then
    st="$(systemctl is-active k3s-agent.service 2>/dev/null || true)"
    k3s="agent:${st:-unknown}"
fi
load="$(awk '\''{print $1}'\'' /proc/loadavg 2>/dev/null || echo N/A)"
ram="$(free -m 2>/dev/null | awk '\''/^Mem:/ {printf "%d/%dM(%dM)", $3, $2, $7}'\'' || echo N/A)"
swap="$(free -m 2>/dev/null | awk '\''/^Swap:/ {if ($2 > 0) printf "%d/%dM", $3, $2; else print "-"}'\'' || echo -)"
if [ -b /dev/zram0 ] && command -v zramctl >/dev/null 2>&1; then
    zr="$(zramctl --noheadings --output DATA,COMPR /dev/zram0 2>/dev/null | awk '\''{if (NF>=2) printf "zram:%s->%s", $1, $2}'\'' || true)"
    if [ -n "$zr" ]; then
        swap="$zr"
    fi
fi
if [ -r /sys/class/thermal/thermal_zone0/temp ]; then
    temp="$(awk '\''{printf "%.1fC", $1/1000}'\'' /sys/class/thermal/thermal_zone0/temp)"
else
    temp="N/A"
fi
disk="$(df --output=pcent / 2>/dev/null | awk '\''NR==2 {gsub(/[[:space:]]/, ""); print}'\'' || true)"
disk="${disk:-N/A}"
printf "%s\t%s\t%s\t%s\t%s\t%s\n" "$k3s" "$load" "$ram" "$swap" "$temp" "$disk"
'

pids=()
for i in "${!NODE_NAMES[@]}"; do
    node_name="${NODE_NAMES[$i]}"
    node_host="${NODE_HOSTS[$i]}"
    node_user="${NODE_USERS[$i]}"
    out_file="${TMP_DIR}/${i}.out"

    (
        set +e
        row="$(ssh -n -o BatchMode=yes -o ConnectTimeout=5 \
            ${SSH_KEY_OPTS[@]+"${SSH_KEY_OPTS[@]}"} \
            "${node_user}@${node_host}" "$REMOTE_PROBE" 2>/dev/null)"
        rc=$?
        row="${row##*$'\n'}"
        if [ "$rc" -eq 0 ] && [ -n "$row" ]; then
            printf '%s\t%s\n' "$node_name" "$row" > "$out_file"
            exit 0
        else
            printf '%s\tUNREACHABLE\t-\t-\t-\t-\t-\n' "$node_name" > "$out_file"
            exit 1
        fi
    ) &
    pids+=($!)
done

failures=0
for pid in "${pids[@]}"; do
    if ! wait "$pid"; then
        failures=$((failures + 1))
    fi
done

{
    printf 'NODE\tK3S\tLOAD\tRAM(USED/TOT/AVAIL)\tSWAP/ZRAM\tTEMP\tDISK/\n'
    for i in "${!NODE_NAMES[@]}"; do
        cat "${TMP_DIR}/${i}.out"
    done
} | awk -F'\t' '
{
    rows[NR] = $0
    for (c = 1; c <= NF; c++) {
        if (length($c) > w[c]) w[c] = length($c)
    }
    if (NF > maxc) maxc = NF
}
END {
    for (r = 1; r <= NR; r++) {
        n = split(rows[r], f, "\t")
        for (c = 1; c <= maxc; c++) {
            val = (c <= n ? f[c] : "")
            if (c < maxc) printf "%-*s  ", w[c], val
            else printf "%s\n", val
        }
        if (r == 1) {
            for (c = 1; c <= maxc; c++) {
                sep = ""
                for (k = 1; k <= w[c]; k++) sep = sep "-"
                if (c < maxc) printf "%s  ", sep
                else printf "%s\n", sep
            }
        }
    }
}
'

reachable=$(( ${#NODE_NAMES[@]} - failures ))
echo ""
if [ "$failures" -eq 0 ]; then
    echo "Nodes: ${reachable}/${#NODE_NAMES[@]} reachable"
else
    echo "Nodes: ${reachable}/${#NODE_NAMES[@]} reachable (${failures} unreachable)" >&2
    exit 1
fi
