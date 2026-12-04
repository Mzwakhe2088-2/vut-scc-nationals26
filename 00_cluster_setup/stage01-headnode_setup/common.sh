#!/bin/bash
# common.sh - shared config and helpers. Sourced by the stage scripts, not run directly.

# ---- Cluster config (edit here only) ----
CLUSTER_NET="10.10.10.0/24"
HEADNODE_IP="10.10.10.100"
COMPUTE_01_IP="10.10.10.101"
COMPUTE_02_IP="10.10.10.102"
HOST_ENTRIES=(
    "${HEADNODE_IP} headnode"
    "${COMPUTE_01_IP} computenode01"
    "${COMPUTE_02_IP} computenode02"
)

# ---- Logging ----
LOG_DIR="/var/log/headnode-setup"
ERROR_LOG="${LOG_DIR}/errors.log"
STAGE="(not started)"

timestamp() { date '+%Y-%m-%d %H:%M:%S'; }

info() { echo "[INFO] $*"; }
ok()   { echo "[ OK ] $*"; }
warn() { echo "[WARN] $*"; }

# fail() goes to stderr, which init_logging sends to the shared error log too
fail() { echo "[FAIL] $(timestamp) ${SCRIPT_NAME:-?} | stage: $STAGE | $*" >&2; }
die()  { fail "$*"; exit 1; }

stage() {
    STAGE="$1"
    echo
    echo "=============================================================="
    echo "STAGE: $STAGE"
    if [[ -n "${2:-}" ]]; then
        echo "WHY:   $2"
    fi
    echo "=============================================================="
}

# run "description" command args...
# Runs a command. On failure, logs the step, the command, the exit code and
# the output to the error log, then stops the script.
run() {
    local desc="$1"; shift
    info "$desc"
    local out rc=0
    out=$("$@" 2>&1) || rc=$?
    if (( rc != 0 )); then
        fail "step failed: $desc"
        fail "command: $*"
        fail "exit code: $rc"
        while IFS= read -r line; do
            fail "output: $line"
        done <<< "$out"
        exit "$rc"
    fi
    if [[ -n "$out" ]]; then
        echo "$out"
    fi
    return 0
}
                                                                                                                                                        
# ensure_line <file> <line>  - adds the line only if it is not already there
ensure_line() {
    local file="$1" line="$2"
    if grep -qxF "$line" "$file" 2>/dev/null; then
        info "already in $file: $line"
    else
        echo "$line" >> "$file"
        ok "added to $file: $line"
    fi
}

# ---- Admin account (the user who ran sudo) ----
set_admin_user() {
    ADMIN_USER="${SUDO_USER:-root}"
    ADMIN_HOME="$(getent passwd "$ADMIN_USER" | cut -d: -f6)"
    ADMIN_GROUP="$(id -gn "$ADMIN_USER")"
    PB_DIR="${ADMIN_HOME}/ansible-playbooks"
    INV="${PB_DIR}/inventory.ini"
    PLAYBOOK="${PB_DIR}/create_cluster_users.yml"
}

on_error() {
    local rc="$1" line="$2" cmd="$3"
    fail "unexpected error (exit $rc) at line $line"
    fail "failed command: $cmd"
}

finish() {
    local rc="$1"
    if (( rc == 0 )); then
        ok "$SCRIPT_NAME completed successfully"
    else
        fail "$SCRIPT_NAME stopped with exit code $rc. Details: $ERROR_LOG"
    fi
}

init_logging() {
    if [[ $EUID -ne 0 ]]; then
        echo "[FAIL] Run with sudo: sudo $0" >&2
        exit 1
    fi
    mkdir -p "$LOG_DIR"
    touch "$ERROR_LOG"
    SCRIPT_NAME="$(basename "$0")"
    # Everything this script writes to stderr goes to the console AND the shared error log
    exec 2> >(tee -a "$ERROR_LOG" >&2)
    set -Eeuo pipefail
    trap 'on_error $? $LINENO "$BASH_COMMAND"' ERR
    trap 'finish $?' EXIT
    set_admin_user
    info "$(timestamp) $SCRIPT_NAME started (admin user: $ADMIN_USER)"
}