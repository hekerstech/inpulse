#!/usr/bin/env bash
# Lab connection helper — reads all config from .env, provides lab_ssh /
# lab_ssh_raw / lab_ssh_check plus small accessors for machine metadata.
#
# Nothing about the lab is hardcoded here: machine names, hosts, credentials,
# transport, and ports all come from the .env file. See .env.example.
#
# Usage:
#   source "${INPULSE_HOME}/skills/lab-ssh.sh"
#   lab_ssh attacker "hostname -I"
#   lab_ssh victim   "Get-Date"        # auto-wrapped in powershell
#   lab_ssh inference "python3 --version"
#   lab_ssh_raw victim "cmd /c dir"    # no powershell wrapping

set -o pipefail

# =============================================================================
# LOCATE .env
# =============================================================================
# Order of precedence:
#   1. $LAB_ENV_FILE          — explicit override
#   2. $INPULSE_HOME/.env     — repo root from the environment
#   3. <dir of this script>/../.env  — repo root inferred from the script path

_LAB_SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if [ -z "${LAB_ENV_FILE:-}" ]; then
    if [ -n "${INPULSE_HOME:-}" ] && [ -f "${INPULSE_HOME}/.env" ]; then
        LAB_ENV_FILE="${INPULSE_HOME}/.env"
    else
        LAB_ENV_FILE="${_LAB_SELF_DIR}/../.env"
    fi
fi

if [ ! -f "$LAB_ENV_FILE" ]; then
    echo "[lab-ssh] ERROR: .env not found: $LAB_ENV_FILE" >&2
    echo "[lab-ssh] Copy .env.example to .env and fill it in." >&2
    return 1 2>/dev/null || exit 1
fi

# Repo root — every skill uses this instead of an absolute path. Inferred from
# where .env actually lives; an explicit INPULSE_HOME in .env or the
# environment wins, provided it points at a real directory.
if [ -z "${INPULSE_HOME:-}" ] || [ ! -d "${INPULSE_HOME:-}" ]; then
    INPULSE_HOME=$(grep -m1 '^INPULSE_HOME=' "$LAB_ENV_FILE" 2>/dev/null \
                   | cut -d'=' -f2- | tr -d '"'"'"'"')
fi
if [ -z "$INPULSE_HOME" ] || [ ! -d "$INPULSE_HOME" ]; then
    INPULSE_HOME=$(cd "$(dirname "$LAB_ENV_FILE")" && pwd)
fi
export INPULSE_HOME

# =============================================================================
# GENERIC .env ACCESSOR
# =============================================================================
# lab_env <KEY> [default] — print the value of a KEY="value" line from .env.
# Use this for every non-machine setting (PUBLISH_REPO, SHODAN_API_KEY, …)
# rather than hardcoding it in a skill.

lab_env() {
    local key="$1" default="${2:-}" val
    val=$(grep -m1 "^${key}=" "$LAB_ENV_FILE" 2>/dev/null | cut -d'=' -f2- \
          | sed -e 's/^"//' -e 's/"$//' -e "s/^'//" -e "s/'$//")
    # Expand ${INPULSE_HOME} / $INPULSE_HOME references inside the value.
    val="${val//\$\{INPULSE_HOME\}/$INPULSE_HOME}"
    val="${val//\$INPULSE_HOME/$INPULSE_HOME}"
    [ -n "$val" ] && echo "$val" || echo "$default"
}

# =============================================================================
# TRANSPORT SETTINGS
# =============================================================================

LAB_TRANSPORT="${LAB_TRANSPORT:-$(lab_env LAB_TRANSPORT ssh)}"
LAB_SSH_PORT="${LAB_SSH_PORT:-$(lab_env LAB_SSH_PORT)}"
LAB_SSH_KEY="${LAB_SSH_KEY:-$(lab_env LAB_SSH_KEY)}"
LAB_SSH_OPTS="${LAB_SSH_OPTS:-$(lab_env LAB_SSH_OPTS '-o StrictHostKeyChecking=accept-new -o ConnectTimeout=10')}"

# =============================================================================
# PARSE MACHINE ENTRIES
# =============================================================================
# .env lines:  LAB_MACHINE_<KEY>="user:pass|host|os|shell|role"
# KEY uses _ for hyphens (my_box → my-box). An empty password means key auth.

declare -A _LAB_USERS _LAB_PASSES _LAB_IPS _LAB_OS _LAB_SHELLS _LAB_ROLES
declare -a LAB_MACHINE_NAMES=()

while IFS='=' read -r key val; do
    key="${key#LAB_MACHINE_}"
    val="${val#\"}"
    val="${val%\"}"

    # Convert key back to machine name: underscores → hyphens
    name="${key//_/-}"

    creds="${val%%|*}"; rest="${val#*|}"
    ip="${rest%%|*}";   rest="${rest#*|}"
    os="${rest%%|*}";   rest="${rest#*|}"
    shell="${rest%%|*}"; role="${rest#*|}"

    _LAB_USERS[$name]="${creds%%:*}"
    _LAB_PASSES[$name]="${creds#*:}"
    _LAB_IPS[$name]="$ip"
    _LAB_OS[$name]="$os"
    _LAB_SHELLS[$name]="$shell"
    _LAB_ROLES[$name]="$role"
    LAB_MACHINE_NAMES+=("$name")

    # Export <UPPER_NAME>_IP and <UPPER_NAME>_USER so skills can reference a
    # machine's host and login inside command strings without hardcoding them.
    prefix="${name^^}"
    prefix="${prefix//-/_}"
    if [ "$ip" != "-" ] && [ -n "$ip" ]; then
        export "${prefix}_IP"="$ip"
    fi
    export "${prefix}_USER"="${_LAB_USERS[$name]}"
done < <(grep '^LAB_MACHINE_' "$LAB_ENV_FILE")

# =============================================================================
# PARSE ALIASES   LAB_ALIAS_<name>="<target>"
# =============================================================================

declare -A _LAB_ALIASES

while IFS='=' read -r key val; do
    key="${key#LAB_ALIAS_}"
    val="${val#\"}"
    val="${val%\"}"
    name="${key//_/-}"
    _LAB_ALIASES[$name]="$val"
done < <(grep '^LAB_ALIAS_' "$LAB_ENV_FILE" 2>/dev/null)

_lab_resolve_alias() {
    local machine="$1"
    if [ -n "${_LAB_ALIASES[$machine]+x}" ]; then
        echo "${_LAB_ALIASES[$machine]}"
    else
        echo "$machine"
    fi
}

# =============================================================================
# INTERNAL: transport
# =============================================================================
# Only "ssh" ships with this repo. To add another transport (WinRM, an agent,
# a jump host, a cloud connector), implement it as another branch here — every
# skill goes through this one function.

_lab_ssh_exec() {
    local machine="$1" user="$2" pass="$3"
    shift 3
    local cmd="$*"

    if [ "$LAB_TRANSPORT" != "ssh" ]; then
        echo "[lab-ssh] ERROR: unsupported LAB_TRANSPORT '$LAB_TRANSPORT'" >&2
        echo "[lab-ssh] Implement it in _lab_ssh_exec() in this file." >&2
        return 1
    fi

    # Prefer the machine's configured host; fall back to the machine name
    # (resolved via ssh_config / /etc/hosts / DNS) when none is registered.
    local host="${_LAB_IPS[$machine]}"
    [ -z "$host" ] || [ "$host" = "-" ] && host="$machine"

    local -a ssh_args=()
    # shellcheck disable=SC2206
    ssh_args+=($LAB_SSH_OPTS)
    [ -n "$LAB_SSH_PORT" ] && ssh_args+=(-p "$LAB_SSH_PORT")
    [ -n "$LAB_SSH_KEY" ]  && ssh_args+=(-i "$LAB_SSH_KEY")

    local rc
    if [ -n "$pass" ] && [ -z "$LAB_SSH_KEY" ]; then
        # Password auth — requires sshpass. The password is passed via the
        # environment (SSHPASS) so it never appears in the process list.
        if ! command -v sshpass >/dev/null 2>&1; then
            echo "[lab-ssh] ERROR: sshpass not installed (needed for password auth)." >&2
            echo "[lab-ssh] Install it, or set LAB_SSH_KEY in .env to use key auth." >&2
            return 1
        fi
        SSHPASS="$pass" sshpass -e ssh "${ssh_args[@]}" "${user}@${host}" "$cmd" < /dev/null
        rc=$?
    else
        # Key / agent auth
        ssh "${ssh_args[@]}" "${user}@${host}" "$cmd" < /dev/null
        rc=$?
    fi
    return $rc
}

# =============================================================================
# PUBLIC API
# =============================================================================

_lab_validate_machine() {
    local machine="$1"
    machine="$(_lab_resolve_alias "$machine")"
    if [ -z "${_LAB_USERS[$machine]+x}" ]; then
        echo "[lab-ssh] ERROR: unknown machine '$machine'" >&2
        echo "[lab-ssh] Available: ${LAB_MACHINE_NAMES[*]}" >&2
        echo "[lab-ssh] Define it as LAB_MACHINE_${machine//-/_} in $LAB_ENV_FILE" >&2
        return 1
    fi
}

# lab_ssh <machine> "<command>"
lab_ssh() {
    local machine="$1" cmd="$2"
    machine="$(_lab_resolve_alias "$machine")"
    _lab_validate_machine "$machine" || return 1

    if [ "${_LAB_SHELLS[$machine]}" = "powershell" ]; then
        _lab_ssh_exec "$machine" "${_LAB_USERS[$machine]}" "${_LAB_PASSES[$machine]}" \
            "powershell -NoProfile -ExecutionPolicy Bypass -Command \"$cmd\""
    else
        _lab_ssh_exec "$machine" "${_LAB_USERS[$machine]}" "${_LAB_PASSES[$machine]}" "$cmd"
    fi
}

# lab_ssh_raw <machine> "<command>"
lab_ssh_raw() {
    local machine="$1" cmd="$2"
    machine="$(_lab_resolve_alias "$machine")"
    _lab_validate_machine "$machine" || return 1
    _lab_ssh_exec "$machine" "${_LAB_USERS[$machine]}" "${_LAB_PASSES[$machine]}" "$cmd"
}

# lab_ssh_check <machine>
lab_ssh_check() {
    local machine="$1"
    machine="$(_lab_resolve_alias "$machine")"
    lab_ssh_raw "$machine" "echo ${machine^^}_OK" 2>/dev/null | grep -q "${machine^^}_OK"
}

# lab_machines — list registered machine names
lab_machines() { echo "${LAB_MACHINE_NAMES[*]}"; }

# lab_machine_ip <machine> — print configured host/IP
lab_machine_ip() {
    local machine="$(_lab_resolve_alias "$1")"
    echo "${_LAB_IPS[$machine]}"
}

# lab_machine_role <machine> — print role description
lab_machine_role() {
    local machine="$(_lab_resolve_alias "$1")"
    echo "${_LAB_ROLES[$machine]}"
}

# lab_machine_os <machine> — print linux|windows
lab_machine_os() {
    local machine="$(_lab_resolve_alias "$1")"
    echo "${_LAB_OS[$machine]}"
}
