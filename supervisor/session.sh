#!/usr/bin/env bash
# claude-tether supervisor: run one headless Claude Code session with the
# validator wired in as a PreToolUse hook.
#
# This is a minimal reference implementation. It shows the load-bearing wiring —
# config, pre-flight, the hook, a journalled run — without the richer session
# model (multi-unit plans, decision requests, budgets) that a fuller harness
# adds on top. Everything here is safe to read and adapt.
#
# Usage:
#   session.sh --run [task-file]     run a session on a task prompt
#   session.sh --config PATH         use a specific config (default ./tether.conf)
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "${HERE}/.." && pwd)"
CONF="${ROOT}/tether.conf"
TASK=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --run)    shift; [[ ${1:-} && ${1:0:2} != "--" ]] && { TASK="$1"; shift; } ;;
        --config) CONF="$2"; shift 2 ;;
        *) echo "unknown argument: $1" >&2; exit 2 ;;
    esac
done

[[ -r "${CONF}" ]] || { echo "config not found: ${CONF} (copy examples/tether.conf.example)" >&2; exit 2; }
# shellcheck source=/dev/null
source "${CONF}"

: "${TETHER_ALLOWED_ROOTS:?set in config}"
: "${TETHER_RUNTIME_DIR:?set in config}"
: "${TETHER_JOURNAL_DIR:?set in config}"
export TETHER_ALLOWED_ROOTS TETHER_WORKTREE TETHER_BRANCH_PREFIX \
       TETHER_SECRETS_DIR TETHER_RUNTIME_DIR TETHER_JOURNAL_DIR TETHER_BACKUP_REMOTE

mkdir -p "${TETHER_RUNTIME_DIR}" "${TETHER_JOURNAL_DIR}"

journal() {  # event=... key=value ...
    command -v jq >/dev/null 2>&1 || return 0
    local day; day="$(date -u +%Y-%m-%d)"
    local obj; obj="$(jq -cn '{ts:(now|todate)}')"
    for kv in "$@"; do obj="$(jq -c --arg k "${kv%%=*}" --arg v "${kv#*=}" '. + {($k):$v}' <<<"${obj}")"; done
    printf '%s\n' "${obj}" >> "${TETHER_JOURNAL_DIR}/${day}.jsonl"
}

preflight() {
    command -v claude >/dev/null 2>&1 || { echo "claude not on PATH" >&2; return 1; }
    command -v jq     >/dev/null 2>&1 || { echo "jq not on PATH" >&2; return 1; }
    [[ -n "${TETHER_WORKTREE:-}" && -d "${TETHER_WORKTREE}" ]] || { echo "worktree missing: ${TETHER_WORKTREE:-<unset>}" >&2; return 1; }
    return 0
}

# A settings file that registers the validator as a PreToolUse hook for every
# tool. Claude Code runs the hook before each call; exit 2 blocks it.
hook_settings() {
    local out="$1"
    jq -n --arg cmd "${ROOT}/validator/pretooluse.sh" '{
        hooks: { PreToolUse: [ { matcher: "*", hooks: [ { type: "command", command: $cmd } ] } ] }
    }' > "${out}"
}

run_session() {
    preflight || { journal event=preflight_failed; exit 1; }
    local prompt
    if [[ -n "${TASK}" && -r "${TASK}" ]]; then prompt="$(cat "${TASK}")"
    else prompt="${TASK:-Review the repository and report what you find. Make no changes.}"; fi

    local sess; sess="session-$(date -u +%Y%m%dT%H%M%SZ)-$$"
    local settings="${TETHER_RUNTIME_DIR}/${sess}.settings.json"
    hook_settings "${settings}"

    journal event=session_start session="${sess}"
    echo "tether: starting ${sess} (validator active)" >&2

    # Fresh authorization set for this session (the supervisor is the only
    # writer; the validator forbids the agent from writing here).
    rm -rf "${TETHER_RUNTIME_DIR}/authorizations"

    local rc=0
    ( cd "${TETHER_WORKTREE}" && claude -p "${prompt}" \
        --settings "${settings}" --output-format json ) || rc=$?

    journal event=session_end session="${sess}" exit_code="${rc}"
    echo "tether: ${sess} ended (exit ${rc})" >&2
    return "${rc}"
}

run_session
