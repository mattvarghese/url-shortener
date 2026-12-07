#!/usr/bin/env bash
set -euo pipefail

usage() {
    echo "Usage: $0 [-h|--help]"
    echo "Display live OS, K3s health, and installed component versions across every node in hosts.ini [pis]"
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
k3s_ver="-"
if command -v k3s >/dev/null 2>&1; then
    k3s_ver="$(k3s --version 2>/dev/null | awk '\''NR==1 {print $3}'\'' || true)"
    k3s_ver="${k3s_ver:-"-"}"
fi
printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\n" "$k3s" "$load" "$ram" "$swap" "$temp" "$disk" "$k3s_ver"
'

pids=()
for i in "${!NODE_NAMES[@]}"; do
    node_name="${NODE_NAMES[$i]}"
    node_host="${NODE_HOSTS[$i]}"
    node_user="${NODE_USERS[$i]}"
    out_file="${TMP_DIR}/${i}.out"
    ver_file="${TMP_DIR}/${i}.ver"

    (
        set +e
        row="$(ssh -n -o BatchMode=yes -o ConnectTimeout=5 \
            ${SSH_KEY_OPTS[@]+"${SSH_KEY_OPTS[@]}"} \
            "${node_user}@${node_host}" "$REMOTE_PROBE" 2>/dev/null)"
        rc=$?
        row="${row##*$'\n'}"
        if [ "$rc" -eq 0 ] && [ -n "$row" ]; then
            IFS=$'\t' read -r f_k3s f_load f_ram f_swap f_temp f_disk f_k3s_ver <<< "$row"
            # Keep node table strictly 7 columns; store version metadata separately
            printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
                "$node_name" "$f_k3s" "$f_load" "$f_ram" "$f_swap" "$f_temp" "$f_disk" > "$out_file"
            printf '%s\t%s\t%s\n' "$node_name" "$f_k3s" "${f_k3s_ver:--}" > "$ver_file"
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

# ---------------------------------------------------------------------------
# Compact Installed Versions Summary (zero sudo, zero python3, bounded <=5s)
# ---------------------------------------------------------------------------
print_installed_versions() {
    local srv_ver="" srv_cnt=0 agt_cnt=0 server_active=0
    local k3s_nodes=() k3s_vers=()
    local i vf n role ver
    for i in "${!NODE_NAMES[@]}"; do
        vf="${TMP_DIR}/${i}.ver"
        [ -f "$vf" ] || continue
        IFS=$'\t' read -r n role ver < "$vf"
        if [[ "$role" == server:* ]]; then
            srv_cnt=$((srv_cnt + 1))
            [ "$role" = "server:active" ] && server_active=1
            [ -n "$ver" ] && [ "$ver" != "-" ] && srv_ver="$ver"
            if [ -n "$ver" ] && [ "$ver" != "-" ]; then
                k3s_nodes+=("$n")
                k3s_vers+=("$ver")
            fi
        elif [[ "$role" == agent:* ]]; then
            agt_cnt=$((agt_cnt + 1))
            if [ -n "$ver" ] && [ "$ver" != "-" ]; then
                k3s_nodes+=("$n")
                k3s_vers+=("$ver")
            fi
        fi
    done

    echo ""
    echo "Installed Versions:"
    if [ "${#k3s_vers[@]}" -eq 0 ]; then
        echo "  K3s:             not installed"
    else
        local ref_ver="${srv_ver:-${k3s_vers[0]}}"
        local skewed=()
        for i in "${!k3s_vers[@]}"; do
            if [ "${k3s_vers[$i]}" != "$ref_ver" ]; then
                skewed+=("${k3s_nodes[$i]}=${k3s_vers[$i]}")
            fi
        done
        if [ "${#skewed[@]}" -eq 0 ]; then
            echo "  K3s:             ${ref_ver} (${srv_cnt} server, ${agt_cnt} agent(s))"
        else
            echo "  K3s:             ${ref_ver} (${srv_cnt} server, ${agt_cnt} agent(s); SKEW: ${skewed[*]})"
        fi
    fi

    local kctl_bin="" kctl_ver="not installed"
    kctl_bin="$(command -v kubectl || true)"
    if [ -n "$kctl_bin" ]; then
        kctl_ver="$("$kctl_bin" version --client -o json 2>/dev/null \
            | sed -n 's/.*"gitVersion"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' \
            | awk 'NR==1 {print}' || true)"
        kctl_ver="${kctl_ver:-unknown}"
    fi

    if [ "$server_active" -eq 1 ] && [ -n "$kctl_bin" ]; then
        local kctl_args=()
        local have_cfg=1
        if [ -n "${KUBECONFIG:-}" ]; then
            # Honor KUBECONFIG natively (supports colon-separated paths)
            :
        elif [ -r "${HOME}/.kube/config" ]; then
            :
        elif [ -r "${SCRIPT_DIR}/../k3s/k3s.yaml" ]; then
            kctl_args=(--kubeconfig "${SCRIPT_DIR}/../k3s/k3s.yaml")
        else
            have_cfg=0
        fi

        if [ "$have_cfg" -eq 0 ]; then
            echo "  Cluster add-ons: unavailable (no kubeconfig found)"
        else
            local deps_out=""
            local timeout_prefix=()
            command -v timeout >/dev/null 2>&1 && timeout_prefix=(timeout 5)
            if deps_out="$(${timeout_prefix[@]+"${timeout_prefix[@]}"} "$kctl_bin" ${kctl_args[@]+"${kctl_args[@]}"} \
                get deployment -A --request-timeout=3s \
                -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.name}={.spec.template.spec.containers[0].image}{"\n"}{end}' \
                2>/dev/null)"; then
                local traefik_ver="not installed" ms_ver="not installed"
                local coredns_ver="" localpath_ver=""
                local line dep img tag
                while IFS= read -r line; do
                    [ -n "$line" ] || continue
                    dep="${line%%=*}"
                    img="${line#*=}"
                    img="${img%%@*}"
                    if [[ "${img##*/}" == *:* ]]; then
                        tag="${img##*:}"
                    else
                        tag="${img:+latest}"
                    fi
                    case "$dep" in
                        traefik/traefik) traefik_ver="$tag" ;;
                        kube-system/metrics-server) ms_ver="$tag" ;;
                        kube-system/coredns) coredns_ver="$tag" ;;
                        kube-system/local-path-provisioner) localpath_ver="$tag" ;;
                    esac
                done <<< "$deps_out"
                echo "  Traefik:         ${traefik_ver}"
                echo "  metrics-server:  ${ms_ver}"
                local bundled_str=""
                [ -n "$coredns_ver" ] && bundled_str="coredns=${coredns_ver}"
                [ -n "$localpath_ver" ] && bundled_str="${bundled_str:+${bundled_str}, }local-path=${localpath_ver}"
                [ -n "$bundled_str" ] && echo "  Bundled add-ons: ${bundled_str}"
            else
                echo "  Cluster add-ons: unavailable (cluster API unreachable)"
            fi
        fi
    elif [ "$server_active" -eq 1 ]; then
        echo "  Cluster add-ons: unavailable (kubectl not installed)"
    fi

    echo "  kubectl:         ${kctl_ver}"
}

reachable=$(( ${#NODE_NAMES[@]} - failures ))
echo ""
if [ "$failures" -eq 0 ]; then
    echo "Nodes: ${reachable}/${#NODE_NAMES[@]} reachable"
else
    echo "Nodes: ${reachable}/${#NODE_NAMES[@]} reachable (${failures} unreachable)" >&2
fi

print_installed_versions

if [ "$failures" -gt 0 ]; then
    exit 1
fi
