#!/usr/bin/env bash
# Shared inventory helper sourced by pi-cluster/*.sh scripts.
# Reads [all:vars] (ansible_user, ansible_ssh_private_key_file) and [pis]
# (including optional per-host ansible_host= / ansible_user=) from ../hosts.ini.
# Optionally parses [k3s_master], [k3s_workers], and [k3s_infra] via load_k3s_groups.

if [ -z "${SCRIPT_DIR:-}" ]; then
    SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
fi

INVENTORY="${INVENTORY:-${SCRIPT_DIR}/../hosts.ini}"
ANSIBLE_CFG="${SCRIPT_DIR}/../ansible.cfg"

DEFAULT_USER="ubuntu"
SSH_KEY=""
SSH_KEY_OPTS=()
NODE_NAMES=()
NODE_HOSTS=()
NODE_USERS=()

MASTER_NAME=""
MASTER_HOST=""
MASTER_USER=""
INFRA_NAMES=()
INFRA_HOSTS=()
INFRA_USERS=()
COMPUTE_NAMES=()
COMPUTE_HOSTS=()
COMPUTE_USERS=()
WORKER_NAMES=()
WORKER_HOSTS=()
WORKER_USERS=()

load_inventory() {
    if [ ! -f "$INVENTORY" ]; then
        echo "Error: hosts.ini not found at ${INVENTORY}" >&2
        exit 1
    fi

    DEFAULT_USER="ubuntu"
    SSH_KEY=""
    SSH_KEY_OPTS=()
    NODE_NAMES=()
    NODE_HOSTS=()
    NODE_USERS=()

    local kind f1 f2 f3
    while IFS=$'\t' read -r kind f1 f2 f3; do
        if [ "$kind" = "VAR" ]; then
            DEFAULT_USER="${f1:-ubuntu}"
            SSH_KEY="${f2:-}"
        elif [ "$kind" = "NODE" ]; then
            NODE_NAMES+=("$f1")
            NODE_HOSTS+=("$f2")
            NODE_USERS+=("$f3")
        fi
    done < <(awk '
        function trim(s) {
            sub(/^[[:space:]]+/, "", s)
            sub(/[[:space:]]+$/, "", s)
            return s
        }
        function unquote(s) {
            if ((s ~ /^".*"$/) || (s ~ /^'\''.*'\''$/)) {
                return substr(s, 2, length(s) - 2)
            }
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
            if (section == "all:vars") {
                pos = index(line, "=")
                if (pos > 0) {
                    k = trim(substr(line, 1, pos - 1))
                    v = unquote(trim(substr(line, pos + 1)))
                    if (k == "ansible_user") default_user = v
                    else if (k == "ansible_ssh_private_key_file") ssh_key = v
                }
            } else if (section == "pis") {
                n = split(line, toks, /[[:space:]]+/)
                name = toks[1]
                host = name
                user = ""
                for (i = 2; i <= n; i++) {
                    pos = index(toks[i], "=")
                    if (pos > 0) {
                        k = substr(toks[i], 1, pos - 1)
                        v = unquote(substr(toks[i], pos + 1))
                        if (k == "ansible_host") host = v
                        else if (k == "ansible_user") user = v
                    }
                }
                nodes[++node_count] = name "\t" host "\t" user
            }
        }
        END {
            if (default_user == "") default_user = "ubuntu"
            print "VAR\t" default_user "\t" ssh_key
            for (i = 1; i <= node_count; i++) {
                split(nodes[i], parts, "\t")
                u = (parts[3] != "" ? parts[3] : default_user)
                print "NODE\t" parts[1] "\t" parts[2] "\t" u
            }
        }
    ' "$INVENTORY")

    if [ "${#NODE_NAMES[@]}" -eq 0 ]; then
        echo "Error: No nodes found under the [pis] section in ${INVENTORY}" >&2
        exit 1
    fi

    if [[ "$SSH_KEY" == "~/"* ]]; then
        SSH_KEY="${HOME}/${SSH_KEY#\~/}"
    fi

    if [ -n "$SSH_KEY" ]; then
        SSH_KEY_OPTS=(-i "$SSH_KEY")
    fi
}

load_k3s_groups() {
    load_inventory

    MASTER_NAME=""
    MASTER_HOST=""
    MASTER_USER=""
    INFRA_NAMES=()
    INFRA_HOSTS=()
    INFRA_USERS=()
    COMPUTE_NAMES=()
    COMPUTE_HOSTS=()
    COMPUTE_USERS=()
    WORKER_NAMES=()
    WORKER_HOSTS=()
    WORKER_USERS=()

    local master_count=0
    local kind f1 f2 f3
    while IFS=$'\t' read -r kind f1 f2 f3; do
        case "$kind" in
            MASTER)
                master_count=$((master_count + 1))
                MASTER_NAME="$f1"
                MASTER_HOST="$f2"
                MASTER_USER="$f3"
                ;;
            COMPUTE)
                COMPUTE_NAMES+=("$f1")
                COMPUTE_HOSTS+=("$f2")
                COMPUTE_USERS+=("$f3")
                ;;
            INFRA)
                INFRA_NAMES+=("$f1")
                INFRA_HOSTS+=("$f2")
                INFRA_USERS+=("$f3")
                ;;
        esac
    done < <(awk '
        function trim(s) {
            sub(/^[[:space:]]+/, "", s)
            sub(/[[:space:]]+$/, "", s)
            return s
        }
        function unquote(s) {
            if ((s ~ /^".*"$/) || (s ~ /^'\''.*'\''$/)) {
                return substr(s, 2, length(s) - 2)
            }
            return s
        }
        function record_overrides(line,    n, toks, name, i, pos, k, v) {
            n = split(line, toks, /[[:space:]]+/)
            name = toks[1]
            for (i = 2; i <= n; i++) {
                pos = index(toks[i], "=")
                if (pos > 0) {
                    k = substr(toks[i], 1, pos - 1)
                    v = unquote(substr(toks[i], pos + 1))
                    if (k == "ansible_host") host_map[name] = v
                    else if (k == "ansible_user") user_map[name] = v
                }
            }
            return name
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
            if (section == "all:vars") {
                pos = index(line, "=")
                if (pos > 0) {
                    k = trim(substr(line, 1, pos - 1))
                    v = unquote(trim(substr(line, pos + 1)))
                    if (k == "ansible_user") default_user = v
                }
            } else if (section == "pis") {
                record_overrides(line)
            } else if (section == "k3s_master") {
                name = record_overrides(line)
                if (!(name in seen_master)) {
                    seen_master[name] = 1
                    masters[++master_cnt] = name
                }
            } else if (section == "k3s_workers") {
                name = record_overrides(line)
                if (!(name in seen_worker)) {
                    seen_worker[name] = 1
                    workers[++worker_cnt] = name
                }
            } else if (section == "k3s_infra") {
                name = record_overrides(line)
                if (!(name in seen_infra)) {
                    seen_infra[name] = 1
                    infras[++infra_cnt] = name
                }
            }
        }
        END {
            if (default_user == "") default_user = "ubuntu"
            for (i = 1; i <= master_cnt; i++) {
                name = masters[i]
                h = (name in host_map ? host_map[name] : name)
                u = (name in user_map ? user_map[name] : default_user)
                print "MASTER\t" name "\t" h "\t" u
            }
            for (i = 1; i <= worker_cnt; i++) {
                name = workers[i]
                if (name in seen_infra) continue
                h = (name in host_map ? host_map[name] : name)
                u = (name in user_map ? user_map[name] : default_user)
                print "COMPUTE\t" name "\t" h "\t" u
            }
            for (i = 1; i <= infra_cnt; i++) {
                name = infras[i]
                h = (name in host_map ? host_map[name] : name)
                u = (name in user_map ? user_map[name] : default_user)
                print "INFRA\t" name "\t" h "\t" u
            }
        }
    ' "$INVENTORY")

    if [ "$master_count" -ne 1 ]; then
        echo "Error: Expected exactly 1 node under [k3s_master] in ${INVENTORY} (found ${master_count})." >&2
        exit 1
    fi

    # Build WORKER_* arrays: compute workers first, then infra workers last.
    # Reject [k3s_master] appearing in [k3s_workers]/[k3s_infra] (incompatible with disable-agent: true).
    local idx
    for idx in "${!COMPUTE_NAMES[@]}"; do
        if [ "${COMPUTE_NAMES[$idx]}" = "$MASTER_NAME" ]; then
            echo "Error: Master node '${MASTER_NAME}' must not also appear under [k3s_workers] in ${INVENTORY}." >&2
            exit 1
        fi
        WORKER_NAMES+=("${COMPUTE_NAMES[$idx]}")
        WORKER_HOSTS+=("${COMPUTE_HOSTS[$idx]}")
        WORKER_USERS+=("${COMPUTE_USERS[$idx]}")
    done
    for idx in "${!INFRA_NAMES[@]}"; do
        if [ "${INFRA_NAMES[$idx]}" = "$MASTER_NAME" ]; then
            echo "Error: Master node '${MASTER_NAME}' must not also appear under [k3s_infra] in ${INVENTORY}." >&2
            exit 1
        fi
        WORKER_NAMES+=("${INFRA_NAMES[$idx]}")
        WORKER_HOSTS+=("${INFRA_HOSTS[$idx]}")
        WORKER_USERS+=("${INFRA_USERS[$idx]}")
    done
}

export_ansible_config() {
    if [ -z "${ANSIBLE_CONFIG:-}" ] && [ -f "$ANSIBLE_CFG" ]; then
        export ANSIBLE_CONFIG="$ANSIBLE_CFG"
    fi
}

warn_if_no_ssh_agent() {
    if ! ssh-add -l >/dev/null 2>&1; then
        local key_hint="${SSH_KEY:-~/.ssh/id_ed25519}"
        echo "Warning: No unlocked keys found in your ssh-agent." >&2
        echo "You may want to run: ssh-add ${key_hint}" >&2
        echo "------------------------------------------------" >&2
    fi
}

_format_cmd_args() {
    local out="" arg q
    for arg in "$@"; do
        if [[ -z "$arg" ]]; then
            q="''"
        elif [[ "$arg" =~ ^[A-Za-z0-9._/:=@+-]+$ ]]; then
            q="$arg"
        elif [[ "$arg" != *"'"* ]]; then
            q="'${arg}'"
        else
            printf -v q '%q' "$arg"
        fi
        out="${out:+${out} }${q}"
    done
    printf '%s' "$out"
}

print_script_banner() {
    if [ "${PI_CLUSTER_NO_BANNER:-0}" = "1" ]; then
        return 0
    fi
    local cmd_str
    cmd_str="$(_format_cmd_args "$@")"
    echo "========================================================================"
    echo ">>> ${cmd_str}  [$(date '+%Y-%m-%d %H:%M:%S')]"
    echo "========================================================================"
}

log_cmd() {
    if [ "$#" -eq 1 ]; then
        echo ">> $1"
    else
        local cmd_str
        cmd_str="$(_format_cmd_args "$@")"
        echo ">> ${cmd_str}"
    fi
}

run_cmd() {
    log_cmd "$@"
    "$@"
}
