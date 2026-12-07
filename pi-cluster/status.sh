#!/usr/bin/env bash
set -euo pipefail

usage() {
    echo "Usage: $0 [-b|--brief] [-h|--help]"
    echo "Display live OS health, system/hardening state, installed component versions,"
    echo "and (when K3s is running) live Kubernetes, Traefik, and metrics-server status"
    echo "across every node in hosts.ini [pis]."
    echo ""
    echo "Options:"
    echo "  -b, --brief   Show only node health, hardening state, and installed versions"
    echo "                (skip live kubectl / Traefik / metrics-server checks)"
    echo "  -h, --help    Show this help message"
    echo ""
    echo "Requires no sudo and no extra packages on the Pis."
}

ORIG_ARGS=("$@")
BRIEF=0

while [ "$#" -gt 0 ]; do
    case "$1" in
        -b|--brief)
            BRIEF=1
            shift
            ;;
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

print_script_banner "$0" ${ORIG_ARGS[@]+"${ORIG_ARGS[@]}"}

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
swappiness="$(cat /proc/sys/vm/swappiness 2>/dev/null || echo N/A)"
page_cluster="$(cat /proc/sys/vm/page-cluster 2>/dev/null || echo N/A)"
swap_devs="$(swapon --show --noheadings 2>/dev/null | wc -l | tr -d '\'' '\'' || echo 0)"
docker="$(systemctl is-active -q docker 2>/dev/null && echo active || echo inactive)"
gpu_mem16="$(grep -qE '\''^[[:space:]]*gpu_mem=16([[:space:]]|$)'\'' /boot/firmware/config.txt 2>/dev/null && echo yes || echo no)"
journald_cap="$(test -f /etc/systemd/journald.conf.d/k3s-pi.conf && echo yes || echo no)"
printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n" \
    "$k3s" "$load" "$ram" "$swap" "$temp" "$disk" "$k3s_ver" \
    "$swappiness" "$page_cluster" "$swap_devs" "$docker" "$gpu_mem16" "$journald_cap"
'

format_tsv_table() {
    awk -F'\t' '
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
}

log_cmd "ssh (parallel across ${#NODE_NAMES[@]} nodes): probe OS, K3s, and system tuning metrics"

pids=()
for i in "${!NODE_NAMES[@]}"; do
    node_name="${NODE_NAMES[$i]}"
    node_host="${NODE_HOSTS[$i]}"
    node_user="${NODE_USERS[$i]}"
    out_file="${TMP_DIR}/${i}.out"
    sys_file="${TMP_DIR}/${i}.sys"
    ver_file="${TMP_DIR}/${i}.ver"

    (
        set +e
        row="$(ssh -n -o BatchMode=yes -o ConnectTimeout=5 \
            ${SSH_KEY_OPTS[@]+"${SSH_KEY_OPTS[@]}"} \
            "${node_user}@${node_host}" "$REMOTE_PROBE" 2>/dev/null)"
        rc=$?
        row="${row##*$'\n'}"
        if [ "$rc" -eq 0 ] && [ -n "$row" ]; then
            IFS=$'\t' read -r f_k3s f_load f_ram f_swap f_temp f_disk f_k3s_ver \
                f_swappiness f_page_cluster f_swap_devs f_docker f_gpu16 f_jcap <<< "$row"
            # Keep node health table strictly 7 columns; store system & version metadata separately
            printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
                "$node_name" "$f_k3s" "$f_load" "$f_ram" "$f_swap" "$f_temp" "$f_disk" > "$out_file"
            printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
                "$node_name" "${f_docker:--}" "${f_swappiness:--}" "${f_page_cluster:--}" \
                "${f_swap_devs:--}" "${f_gpu16:--}" "${f_jcap:--}" > "$sys_file"
            printf '%s\t%s\t%s\n' "$node_name" "$f_k3s" "${f_k3s_ver:--}" > "$ver_file"
            exit 0
        else
            printf '%s\tUNREACHABLE\t-\t-\t-\t-\t-\n' "$node_name" > "$out_file"
            printf '%s\tUNREACHABLE\t-\t-\t-\t-\t-\n' "$node_name" > "$sys_file"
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
} | format_tsv_table

reachable=$(( ${#NODE_NAMES[@]} - failures ))
echo ""
if [ "$failures" -eq 0 ]; then
    echo "Nodes: ${reachable}/${#NODE_NAMES[@]} reachable"
else
    echo "Nodes: ${reachable}/${#NODE_NAMES[@]} reachable (${failures} unreachable)" >&2
fi

echo ""
echo "System & Hardening State:"
{
    printf 'NODE\tDOCKER\tSWAPPINESS\tPAGE-CLUST\tSWAP_DEVS\tGPU_MEM16\tJOURNALD_CAP\n'
    for i in "${!NODE_NAMES[@]}"; do
        cat "${TMP_DIR}/${i}.sys"
    done
} | format_tsv_table

# Populated by print_installed_versions for reuse by print_k3s_ecosystem_status
K3S_SERVER_ACTIVE=0
KCTL_BIN=""
KCTL_ARGS=()
CLUSTER_API_OK=0
TRAEFIK_INSTALLED=0
METRICS_SERVER_INSTALLED=0

# ---------------------------------------------------------------------------
# Compact Installed Versions Summary (zero sudo, zero python3, bounded <=5s)
# ---------------------------------------------------------------------------
print_installed_versions() {
    local srv_ver="" srv_cnt=0 agt_cnt=0
    local k3s_nodes=() k3s_vers=()
    local i vf n role ver
    for i in "${!NODE_NAMES[@]}"; do
        vf="${TMP_DIR}/${i}.ver"
        [ -f "$vf" ] || continue
        IFS=$'\t' read -r n role ver < "$vf"
        if [[ "$role" == server:* ]]; then
            srv_cnt=$((srv_cnt + 1))
            [ "$role" = "server:active" ] && K3S_SERVER_ACTIVE=1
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

    local kctl_ver="not installed"
    KCTL_BIN="$(command -v kubectl || true)"
    if [ -n "$KCTL_BIN" ]; then
        kctl_ver="$("$KCTL_BIN" version --client -o json 2>/dev/null \
            | sed -n 's/.*"gitVersion"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' \
            | awk 'NR==1 {print}' || true)"
        kctl_ver="${kctl_ver:-unknown}"
    fi

    if [ "$K3S_SERVER_ACTIVE" -eq 1 ] && [ -n "$KCTL_BIN" ]; then
        local have_cfg=1
        if [ -n "${KUBECONFIG:-}" ]; then
            # Honor KUBECONFIG natively (supports colon-separated paths)
            :
        elif [ -r "${HOME}/.kube/config" ]; then
            :
        elif [ -r "${SCRIPT_DIR}/../k3s/k3s.yaml" ]; then
            KCTL_ARGS=(--kubeconfig "${SCRIPT_DIR}/../k3s/k3s.yaml")
        else
            have_cfg=0
        fi

        if [ "$have_cfg" -eq 0 ]; then
            echo "  Cluster add-ons: unavailable (no kubeconfig found)"
        else
            local deps_out=""
            local timeout_prefix=()
            command -v timeout >/dev/null 2>&1 && timeout_prefix=(timeout 5)
            if deps_out="$(${timeout_prefix[@]+"${timeout_prefix[@]}"} "$KCTL_BIN" ${KCTL_ARGS[@]+"${KCTL_ARGS[@]}"} \
                get deployment -A --request-timeout=3s \
                -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.name}={.spec.template.spec.containers[0].image}{"\n"}{end}' \
                2>/dev/null)"; then
                CLUSTER_API_OK=1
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
                        traefik/traefik)
                            traefik_ver="$tag"
                            TRAEFIK_INSTALLED=1
                            ;;
                        kube-system/metrics-server)
                            ms_ver="$tag"
                            METRICS_SERVER_INSTALLED=1
                            ;;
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
    elif [ "$K3S_SERVER_ACTIVE" -eq 1 ]; then
        echo "  Cluster add-ons: unavailable (kubectl not installed)"
    fi

    echo "  kubectl (local): ${kctl_ver}"
}

# Read [k3s_infra] node names from hosts.ini without failing if section is absent
list_infra_nodes() {
    awk '
        function trim(s) {
            sub(/^[[:space:]]+/, "", s)
            sub(/[[:space:]]+$/, "", s)
            return s
        }
        {
            sub(/\r$/, "")
            sub(/[[:space:]]*[#;].*$/, "")
            line = trim($0)
            if (line == "") next
            if (line ~ /^\[.*\]$/) {
                section = trim(substr(line, 2, length(line) - 2))
                next
            }
            if (section == "k3s_infra") {
                split(line, toks, /[[:space:]]+/)
                if (toks[1] != "") print toks[1]
            }
        }
    ' "$INVENTORY"
}

run_kctl_logged() {
    local timeout_prefix=()
    command -v timeout >/dev/null 2>&1 && timeout_prefix=(timeout 8)
    log_cmd kubectl ${KCTL_ARGS[@]+"${KCTL_ARGS[@]}"} "$@"
    ${timeout_prefix[@]+"${timeout_prefix[@]}"} "$KCTL_BIN" ${KCTL_ARGS[@]+"${KCTL_ARGS[@]}"} \
        "$@" --request-timeout=5s
}

# ---------------------------------------------------------------------------
# Live Kubernetes, Traefik, and metrics-server Status (when K3s API is up)
# ---------------------------------------------------------------------------
print_k3s_ecosystem_status() {
    if [ "$BRIEF" -eq 1 ] || [ "$K3S_SERVER_ACTIVE" -ne 1 ] || [ "$CLUSTER_API_OK" -ne 1 ]; then
        return 0
    fi

    echo ""
    echo "--- K3s Cluster Status ---"
    run_kctl_logged get nodes -o wide || echo "[WARN] kubectl get nodes failed"
    echo ""
    run_kctl_logged get pods -A -o wide || echo "[WARN] kubectl get pods failed"

    if [ "$TRAEFIK_INSTALLED" -eq 1 ]; then
        echo ""
        echo "--- Traefik Status ---"
        run_kctl_logged get ingressclass || echo "[WARN] kubectl get ingressclass failed"

        local infra_name i infra_host infra_user ping_out http_code tls_out
        while IFS= read -r infra_name; do
            [ -n "$infra_name" ] || continue
            infra_host="$infra_name"
            infra_user="$DEFAULT_USER"
            for i in "${!NODE_NAMES[@]}"; do
                if [ "${NODE_NAMES[$i]}" = "$infra_name" ]; then
                    infra_host="${NODE_HOSTS[$i]}"
                    infra_user="${NODE_USERS[$i]}"
                    break
                fi
            done

            echo ""
            log_cmd ssh "${infra_user}@${infra_host}" 'curl -fsS -i --max-time 5 http://127.0.0.1:8080/ping'
            if ping_out="$(ssh -n -o BatchMode=yes -o ConnectTimeout=5 \
                ${SSH_KEY_OPTS[@]+"${SSH_KEY_OPTS[@]}"} \
                "${infra_user}@${infra_host}" \
                'curl -fsS -i --max-time 5 http://127.0.0.1:8080/ping' 2>/dev/null)"; then
                printf '%s\n' "$ping_out" | awk '{sub(/\r$/, ""); if (NR==1 || /^[[:space:]]*OK[[:space:]]*$/) print}'
            else
                echo "[WARN] Traefik /ping probe failed on ${infra_name}"
            fi

            if command -v curl >/dev/null 2>&1; then
                log_cmd curl -sS -o /dev/null -w 'HTTP %{http_code}\n' --max-time 5 "http://${infra_host}/"
                if http_code="$(curl -sS -o /dev/null -w 'HTTP %{http_code}' --max-time 5 "http://${infra_host}/" 2>/dev/null)"; then
                    echo "${http_code}"
                else
                    echo "[WARN] Traefik HTTP :80 probe failed on ${infra_host}"
                fi

                log_cmd "curl -skv --max-time 5 https://${infra_host}/ 2>&1 | grep -E 'subject:|< HTTP/'"
                if tls_out="$(curl -skv --max-time 5 "https://${infra_host}/" 2>&1 | grep -E 'subject:|< HTTP/')"; then
                    printf '%s\n' "$tls_out"
                else
                    echo "[WARN] Traefik HTTPS :443 probe failed on ${infra_host}"
                fi
            fi
        done < <(list_infra_nodes)
    fi

    if [ "$METRICS_SERVER_INSTALLED" -eq 1 ]; then
        echo ""
        echo "--- metrics-server Status ---"
        run_kctl_logged get apiservice v1beta1.metrics.k8s.io || echo "[WARN] kubectl get apiservice failed"
        echo ""
        run_kctl_logged top nodes || echo "[WARN] kubectl top nodes not ready yet (metrics-server may still be warming up)"
        echo ""
        run_kctl_logged top pods -A || echo "[WARN] kubectl top pods not ready yet (metrics-server may still be warming up)"
    fi
}

print_installed_versions
print_k3s_ecosystem_status

if [ "$failures" -gt 0 ]; then
    exit 1
fi
