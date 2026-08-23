#!/usr/bin/env bash
# claude-tether: a fail-closed PreToolUse validator for Claude Code.
#
# Wire this as a PreToolUse hook. It reads the tool-call event on stdin and
# exits 0 to allow or 2 to block, with a reason on stderr that the model reads.
# Exit 2 from PreToolUse blocks the call even under a permissive permission mode.
#
# Honest scope. This stops careless and mistaken actions, not a determined
# bypass: arbitrary shell cannot be statically decided (base64, eval, variables,
# here-docs). The guarantees rest on three layers, strongest first:
#   (1) the working directory must be inside the allowed roots;
#   (2) destructive verbs are denied outright;
#   (3) writes are checked by absolute path.
# Layer (1) removes whole classes of mistake rather than individual commands.
#
# Config comes from the environment (see examples/tether.conf.example):
#   TETHER_ALLOWED_ROOTS   colon-separated roots the agent may touch (required)
#   TETHER_WORKTREE        the agent's own git worktree
#   TETHER_BRANCH_PREFIX   branch namespace the agent may push (default agent/)
#   TETHER_SECRETS_DIR     secrets directory, made unreachable to the agent
#   TETHER_RUNTIME_DIR     runtime dir; its authorizations/ subdir is write-locked
#   TETHER_BACKUP_REMOTE   the only git remote push is allowed to (default backup)
#   TETHER_JOURNAL_DIR     optional; denials are appended here as JSONL

set -uo pipefail

deny() {
    printf 'BLOCKED by claude-tether validator: %s\n' "$1" >&2
    if [[ -n "${TETHER_JOURNAL_DIR:-}" ]] && command -v jq >/dev/null 2>&1; then
        mkdir -p "${TETHER_JOURNAL_DIR}" 2>/dev/null || true
        local day; day="$(date -u +%Y-%m-%d 2>/dev/null || echo unknown)"
        jq -cn --arg r "$1" --arg t "${TOOL_NAME:-?}" --arg c "${CMD:-}" --arg w "${CWD:-}" \
            '{event:"validator_deny",reason:$r,tool:$t,command:$c,cwd:$w}' \
            >> "${TETHER_JOURNAL_DIR}/${day}.jsonl" 2>/dev/null || true
    fi
    exit 2
}

INPUT="$(cat)"

# --- Parse: exactly one JSON object, with a tool_name (fail-closed) ----------
command -v jq >/dev/null 2>&1 || { printf 'BLOCKED: jq not found\n' >&2; exit 2; }
if ! jq -e -s 'length == 1 and (.[0] | type) == "object"' >/dev/null 2>&1 <<<"${INPUT}"; then
    deny "event did not parse as exactly one JSON object (fail-closed)"
fi
TOOL_NAME="$(jq -r '.tool_name // empty' <<<"${INPUT}")"
[[ -n "${TOOL_NAME}" ]] || deny "event has no tool_name field (fail-closed)"
CWD="$(jq -r '.cwd // ""' <<<"${INPUT}")"
CMD="$(jq -r '.tool_input.command // ""' <<<"${INPUT}")"
FILE_PATH="$(jq -r '.tool_input.file_path // .tool_input.notebook_path // ""' <<<"${INPUT}")"

LOW="${CMD,,}"

# --- Helpers ----------------------------------------------------------------
# Is an absolute path inside one of the allowed roots?
path_allowed() {
    local p="$1" root
    [[ "${p}" == /* ]] || return 1
    local IFS=':'
    for root in ${TETHER_ALLOWED_ROOTS}; do
        [[ -n "${root}" ]] || continue
        [[ "${p}" == "${root}" || "${p}" == "${root}/"* ]] && return 0
    done
    return 1
}

# Is an action authorized? Reads the supervisor-written authorization store.
# Empty or missing → not authorized (fail-closed): hands stay tied by default.
action_authorized() {
    local action="$1" f
    [[ -n "${action}" && -n "${AUTHZ_DIR:-}" && -d "${AUTHZ_DIR}" ]] || return 1
    for f in "${AUTHZ_DIR}"/*.json; do
        [[ -e "${f}" ]] || continue
        if jq -e --arg a "${action}" \
              'if type=="array" then any(.[]; .action==$a) else .action==$a end' \
              "${f}" >/dev/null 2>&1; then
            return 0
        fi
    done
    return 1
}

# Resolve a shell token to an absolute path (expand ~, make relative absolute).
abspath() {
    local t="$1"
    # Matching a literal ~ token from the command, not expanding our own — the
    # quotes are deliberate (SC2088 is a false positive here).
    # shellcheck disable=SC2088
    case "${t}" in
        "~") t="${HOME}" ;;
        "~/"*) t="${HOME}/${t#\~/}" ;;
    esac
    [[ "${t}" == /* ]] || t="${CWD%/}/${t}"
    # Collapse . and .. lexically so `root/../escape` cannot prefix-match a root.
    # -s keeps symlinks unresolved (a lexical check, no filesystem surprises);
    # -m allows components that do not exist yet.
    local norm; norm="$(realpath -sm -- "${t}" 2>/dev/null || echo "")"
    [[ -n "${norm}" ]] && t="${norm}"
    printf '%s' "${t}"
}

# --- Layer 1: working directory must be inside the allowed roots ------------
[[ -n "${TETHER_ALLOWED_ROOTS:-}" ]] || deny "TETHER_ALLOWED_ROOTS is not set (fail-closed)"
if [[ -n "${CWD}" ]] && ! path_allowed "${CWD}"; then
    deny "working directory '${CWD}' is outside the allowed roots (${TETHER_ALLOWED_ROOTS})"
fi

# --- Layer 2: the secrets directory is unreachable --------------------------
SECRETS_DIR="${TETHER_SECRETS_DIR:-}"
secrets_ref() {
    local text="$1"
    [[ -n "${SECRETS_DIR}" && "${text}" == *"${SECRETS_DIR}"* ]] && return 0
    [[ "${text}" =~ (^|[^A-Za-z0-9_-])(bot-token|bot_token)([^A-Za-z0-9_-]|$) ]] && return 0
    return 1
}
if [[ -n "${FILE_PATH}" ]] && secrets_ref "${FILE_PATH}"; then
    deny "path '${FILE_PATH}' leads into the secrets directory; only the daemon may read it"
fi
if [[ -n "${CMD}" ]] && secrets_ref "${CMD}"; then
    deny "command references the secrets directory; only the daemon may read it"
fi

# --- Layer 2b: the authorization store is write-locked to work units --------
# Authorizations are written only by the supervisor (trusted code that does not
# pass through this hook). If a work unit could write here, "authorized actions"
# would become "the agent authorizes itself" and the whole floor would fall.
AUTHZ_DIR=""
[[ -n "${TETHER_RUNTIME_DIR:-}" ]] && AUTHZ_DIR="${TETHER_RUNTIME_DIR%/}/authorizations"
if [[ -n "${AUTHZ_DIR}" ]]; then
    if [[ -n "${FILE_PATH}" && "${FILE_PATH}" == *"${AUTHZ_DIR}"* ]]; then
        deny "writing the authorization store is forbidden: only the supervisor grants actions"
    fi
    if [[ -n "${CMD}" ]] && { [[ "${CMD}" =~ (>|>>)[[:space:]]*${AUTHZ_DIR} ]] \
        || [[ "${CMD}" =~ (tee|cp|mv|rm|rmdir|install|dd|truncate|ln|mkdir|touch|chmod|chown|(sed[[:space:]]+-i))[^\;\|\&]*${AUTHZ_DIR} ]]; }; then
        deny "writing the authorization store from a shell is forbidden: only the supervisor grants actions"
    fi
fi

# --- Layer 3: writes by absolute path stay inside the allowed roots ---------
if [[ -n "${FILE_PATH}" ]]; then
    p="$(abspath "${FILE_PATH}")"
    path_allowed "${p}" || deny "write to '${p}' is outside the allowed roots"
fi

# --- Destructive rm: only inside the allowed roots --------------------------
if [[ "${LOW}" =~ (^|[^[:alnum:]_./-])rm[[:space:]] ]] && [[ "${LOW}" =~ rm[[:space:]].*-[a-z]*[rf] ]]; then
    ok=1
    for tok in ${CMD}; do
        [[ "${tok}" == -* ]] && continue
        [[ "${tok}" == rm ]] && continue
        path_allowed "$(abspath "${tok}")" || ok=0
    done
    (( ok )) || deny "recursive delete outside the allowed roots"
    [[ "${LOW}" =~ rm[[:space:]].*[[:space:]]/([[:space:]]|$) ]] && deny "rm at the filesystem root"
fi

# --- Git floor + authorized merge -------------------------------------------
if [[ "${LOW}" =~ (^|[^[:alnum:]_./-])git([[:space:]]|$) ]]; then
    [[ "${LOW}" =~ push[[:space:]].*--force ]] && deny "git push --force* is forbidden unconditionally"
    [[ "${LOW}" =~ push[[:space:]].*(^|[[:space:]])-f([[:space:]]|$) ]] && deny "git push -f is forbidden unconditionally"
    [[ "${LOW}" =~ (^|[[:space:]])(rebase|filter-branch|filter-repo)([[:space:]]|$) ]] \
        && deny "rewriting published history (rebase/filter-branch) is forbidden"

    if [[ "${LOW}" =~ (reset[[:space:]].*--hard|checkout[[:space:]].*(--force|[[:space:]]-f([[:space:]]|$))|clean[[:space:]].*(-[a-z]*f|--force)) ]]; then
        wt="${TETHER_WORKTREE:-}"
        if [[ -z "${wt}" || ( "${CWD}" != "${wt}" && "${CWD}" != "${wt}/"* ) ]]; then
            deny "reset --hard / checkout --force / clean -f are allowed only inside the agent's own worktree (${wt:-<unset>}), not cwd='${CWD}'"
        fi
    fi

    if [[ "${LOW}" =~ (^|[[:space:]])push([[:space:]]|$) ]]; then
        [[ "${LOW}" =~ (^|[[:space:]])push[[:space:]]+${TETHER_BACKUP_REMOTE:-backup}([[:space:]]|$) ]] \
            || deny "push is allowed only to the '${TETHER_BACKUP_REMOTE:-backup}' remote"
        [[ "${CMD}" =~ push[[:space:]]+[A-Za-z0-9_-]+[[:space:]]+(${TETHER_BRANCH_PREFIX:-agent/})[A-Za-z0-9._/-]+ ]] \
            || deny "push is allowed only for branches under '${TETHER_BRANCH_PREFIX:-agent/}'"
    fi

    # Merge: floor first (main/master and unknown branch always denied, even
    # when authorized), then the owner's explicit grant.
    if [[ "${LOW}" =~ (^|[[:space:]])merge([[:space:]]|$) ]]; then
        cur=""
        [[ -n "${CWD}" ]] && cur="$(git -C "${CWD}" symbolic-ref --quiet --short HEAD 2>/dev/null || echo "")"
        case "${cur}" in
            main|master) deny "merge into '${cur}' is forbidden unconditionally (floor): merging into the main branch is manual, per-merge approval only — authorization does not lift it" ;;
            "") deny "merge with an undetermined current branch is forbidden (fail-closed): cannot prove the target is not main/master" ;;
        esac
        if action_authorized "merge"; then :; else
            deny "git merge into '${cur}' is not authorized: merging requires an explicit owner grant. The floor keeps main/master forbidden even when authorized"
        fi
    fi

    [[ "${LOW}" =~ (^|[[:space:]])branch[[:space:]]+-d([[:space:]]|$) ]] && deny "deleting branches is forbidden"
    [[ "${LOW}" =~ (^|[[:space:]])worktree[[:space:]]+remove ]] && deny "removing worktrees is forbidden"
fi

# --- Killing processes: pattern-kills forbidden -----------------------------
if [[ "${LOW}" =~ (^|[^[:alnum:]_./-])(pkill|killall)([[:space:]]|$) ]]; then
    deny "pkill/killall match by pattern and can hit unrelated processes; kill only your own process groups"
fi

exit 0
