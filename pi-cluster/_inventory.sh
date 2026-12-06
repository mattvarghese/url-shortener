#!/usr/bin/env bash
# Shared inventory helper sourced by pi-cluster/*.sh scripts.
# Reads [all:vars] (ansible_user, ansible_ssh_private_key_file) and [pis]
# (including optional per-host ansible_host= / ansible_user=) from ../hosts.ini.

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
