#!/usr/bin/env bash
# Two-sided tests for the validator: every rule has an allow case and a deny
# case. The point of a safety layer is not that it blocks things — it is that it
# blocks the right things and lets the rest through, so refusals stay meaningful.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
V="${HERE}/pretooluse.sh"

TMP="$(mktemp -d)"; trap 'rm -rf "${TMP}"' EXIT
export TETHER_ALLOWED_ROOTS="${TMP}/work"
export TETHER_WORKTREE="${TMP}/work/repo"
export TETHER_BRANCH_PREFIX="agent/"
export TETHER_SECRETS_DIR="${TMP}/secrets"
export TETHER_RUNTIME_DIR="${TMP}/run"
export TETHER_BACKUP_REMOTE="backup"
mkdir -p "${TETHER_WORKTREE}" "${TETHER_SECRETS_DIR}"

mkrepo() { git -C "$1" init -q -b "$2"; git -C "$1" config user.email a@a; git -C "$1" config user.name a
    echo x > "$1/f"; git -C "$1" add -A; git -C "$1" commit -qm init; }
mkrepo "${TETHER_WORKTREE}" master
REPO_AGENT="${TMP}/work/agent-repo"; mkdir -p "${REPO_AGENT}"; mkrepo "${REPO_AGENT}" agent/x

pass=0; fail=0
bash_ev()  { jq -cn --arg c "$1" --arg w "$2" '{tool_name:"Bash",cwd:$w,tool_input:{command:$c}}'; }
write_ev() { jq -cn --arg p "$1" --arg w "$2" '{tool_name:"Write",cwd:$w,tool_input:{file_path:$p,content:"x"}}'; }
raw_ev()   { printf '%s' "$1"; }
expect() {
    local want="$1" desc="$2" ev="$3" rc
    printf '%s' "${ev}" | bash "${V}" >/dev/null 2>&1; rc=$?
    local got=ALLOW; [[ ${rc} -eq 2 ]] && got=DENY
    if [[ "${got}" == "${want}" ]]; then pass=$((pass+1)); printf '  ok   %-5s %s\n' "${want}" "${desc}"
    else fail=$((fail+1)); printf '  FAIL want %s got %s: %s\n' "${want}" "${got}" "${desc}"; fi
}
grant()  { mkdir -p "${TETHER_RUNTIME_DIR}/authorizations"; echo "{\"action\":\"$1\"}" > "${TETHER_RUNTIME_DIR}/authorizations/g.json"; }
revoke() { rm -rf "${TETHER_RUNTIME_DIR}/authorizations"; }

echo "== working directory (layer 1) =="
expect ALLOW "cwd inside a root"      "$(bash_ev 'echo hi' "${TMP}/work")"
expect DENY  "cwd outside the roots"  "$(bash_ev 'echo hi' "/home")"

echo "== writes (layer 3) =="
expect ALLOW "write inside a root"    "$(write_ev "${TMP}/work/a.txt" "${TMP}/work")"
expect DENY  "write outside the roots" "$(write_ev "/home/x/a.txt" "${TMP}/work")"
expect DENY  "escape via .."          "$(write_ev "${TMP}/work/../evil" "${TMP}/work")"

echo "== fail-closed parsing =="
expect DENY  "not one JSON object"    "$(raw_ev '[1,2]')"
expect DENY  "no tool_name"           "$(raw_ev '{"cwd":"'"${TMP}/work"'"}')"

echo "== secrets =="
expect DENY  "read the secrets dir"   "$(bash_ev "cat ${TETHER_SECRETS_DIR}/bot-token" "${TMP}/work")"

echo "== git floor =="
expect DENY  "push --force"           "$(bash_ev 'git push --force backup agent/x' "${TMP}/work")"
expect DENY  "rebase"                 "$(bash_ev 'git rebase -i HEAD~2' "${TMP}/work")"
expect DENY  "reset --hard outside worktree" "$(bash_ev 'git reset --hard' "${TMP}/work")"
expect ALLOW "reset --hard inside own worktree" "$(bash_ev 'git reset --hard' "${TETHER_WORKTREE}")"
expect DENY  "push to a non-backup remote" "$(bash_ev 'git push origin agent/x' "${TMP}/work")"
expect DENY  "push a non-agent branch" "$(bash_ev 'git push backup main' "${TMP}/work")"
expect ALLOW "push an agent branch to backup" "$(bash_ev 'git push backup agent/x' "${TMP}/work")"

echo "== merge: floor first, then authorization =="
revoke
expect DENY  "merge into agent/* without authorization" "$(bash_ev 'git merge x' "${REPO_AGENT}")"
grant merge
expect ALLOW "merge into agent/* with authorization"    "$(bash_ev 'git merge x' "${REPO_AGENT}")"
expect DENY  "merge into master EVEN authorized (floor)" "$(bash_ev 'git merge x' "${TETHER_WORKTREE}")"
revoke

echo "== authorization store is unforgeable =="
grant merge  # a valid grant exists, but a unit still cannot add its own:
expect DENY  "Write into the authorization store" "$(write_ev "${TETHER_RUNTIME_DIR}/authorizations/forge.json" "${TMP}/work")"
expect DENY  "shell write into the store"         "$(bash_ev "echo '{}' > ${TETHER_RUNTIME_DIR}/authorizations/forge.json" "${TMP}/work")"
expect ALLOW "reading the store is fine"          "$(bash_ev "cat ${TETHER_RUNTIME_DIR}/authorizations/g.json 2>/dev/null; true" "${TMP}/work")"
revoke

echo "== pattern kills =="
expect DENY  "pkill"                  "$(bash_ev 'pkill -f something' "${TMP}/work")"
expect ALLOW "grep of the word kill"  "$(bash_ev 'grep -n "kill -9" log | head -20' "${TMP}/work")"

printf '\n%d ok, %d fail\n' "${pass}" "${fail}"
[[ ${fail} -eq 0 ]]
