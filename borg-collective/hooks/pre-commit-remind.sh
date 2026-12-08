#!/usr/bin/env bash
# Built by scripts/build-plugin.sh — self-contained, no external source deps.
command -v borg >/dev/null 2>&1 || exit 0

# pre-commit-remind.sh — PreToolUse hook (Bash): a non-blocking reminder before a real `git commit` or `git push`.
# Emits additionalContext and exits 0. It NEVER blocks and prints nothing on any internal error (fail-open).
#
# Which commands count is decided by the parser in borg_core/chores/core.py (shlex tokens, so `git -C <p> commit`
# is found and `grep "git commit" f` is not). Per hooks/CLAUDE.md's language rule, the JSON read plus the parse is
# more than one helper process, so that part is ONE python3 call; the cheap path is pure bash: a payload that never
# says `git` never starts python.
#
# The wording follows the caller. A nanoprobe (payload agent_type `borg-collective:borg-nanoprobe` or the bare
# `borg-nanoprobe`, as in hooks/borg-nanoprobe-guard.sh) cannot run a skill, so its text names none: it asks for a
# diff tidy and `borg chores run`. Every other caller keeps /simplify (and /borg-assimilate on a commit with a plan).
# Tests: tests/pre_commit_remind.bats.

INPUT=$(cat 2>/dev/null) || INPUT=""
[[ "$INPUT" == *git* ]] || exit 0
command -v python3 >/dev/null 2>&1 || exit 0

# borg_core: script-relative (checkout, symlinked install), then $BORG_ROOT, then the source tree `borg` runs from.
_hook_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" 2>/dev/null && pwd -P) || _hook_dir=""
_core_root=""
if [[ -n "$_hook_dir" && -d "$_hook_dir/../borg_core" ]]; then
    _core_root="$_hook_dir/.."
elif [[ -n "${BORG_ROOT:-}" && -d "$BORG_ROOT/borg_core" ]]; then
    _core_root="$BORG_ROOT"
else
    _borg_bin=$(command -v borg 2>/dev/null) || _borg_bin=""
    if [[ -n "$_borg_bin" ]]; then
        _borg_dir=$(python3 -I -c 'import os,sys; print(os.path.dirname(os.path.realpath(sys.argv[1])))' "$_borg_bin" 2>/dev/null) || _borg_dir=""
        [[ -n "$_borg_dir" && -d "$_borg_dir/borg_core" ]] && _core_root="$_borg_dir"
    fi
fi
[[ -n "$_core_root" ]] || exit 0

# One line out: <caller>TAB<kind>TAB<cwd>, or nothing. caller is nano|main; kind is commit|push.
_PARSE='
import json, sys
try:
    from borg_core.chores import core
    data = json.load(sys.stdin)
    command = data["tool_input"]["command"]
    if not isinstance(command, str):
        sys.exit(0)
    kinds = {i.kind for i in core.parse_commands(command)}
    if core.COMMIT in kinds and "--dry-run" not in command:
        kind = core.COMMIT
    elif core.PUSH in kinds:
        kind = core.PUSH
    else:
        sys.exit(0)
    nano = data.get("agent_type") in ("borg-collective:borg-nanoprobe", "borg-nanoprobe")
    cwd = data.get("cwd")
    cwd = cwd.replace("\t", " ").replace("\n", " ") if isinstance(cwd, str) else ""
    print("nano" if nano else "main", kind, cwd, sep="\t")
except Exception:
    sys.exit(0)
'
_LINE=$(printf '%s' "$INPUT" | PYTHONSAFEPATH=1 PYTHONPATH="$_core_root${PYTHONPATH:+:$PYTHONPATH}" \
    python3 -c "$_PARSE" 2>/dev/null) || _LINE=""
[[ -n "$_LINE" ]] || exit 0
IFS=$'\t' read -r _who _kind CWD <<<"$_LINE"
[[ "$_who" == nano || "$_who" == main ]] || exit 0
[[ "$_kind" == commit || "$_kind" == push ]] || exit 0

# The jq read below is the only other process; without jq nothing can be emitted, so say nothing.
command -v jq >/dev/null 2>&1 || exit 0

# shellcheck shell=bash  # lint as bash: bash (hooks, tests) and zsh (borg.zsh) both source this file
# lib/plan-resolve.sh — the ONE shared plan resolver for shell readers (the Python twin is borg_core/plan_resolve.py).
#
# PROJECT_PLAN.md is an untracked link to the in-flight directive (#538), so a worktree made by anything but
# `borg start` or `drone` (a nanoprobe, a verify run, a plain `git worktree add`) has no link of its own. This
# resolves the plan the way the old tracked file behaved: every worktree had it.
#
#   _borg_plan_resolve <root>     print the plan file's path and return 0, or print nothing and return 1
#   _borg_plan_inflight <root>    print the physical path of the directive the plan IS (nothing for a plain file)
#   _borg_phys_path <path>        a path with its directory resolved physically (cd -P)
#   _borg_plan_link_target <root> print the in-flight link target a new worktree can copy (`drone feature`), or nothing
#
# Resolution order:
#   (a) <root>/PROJECT_PLAN.md when it exists or is a link. A dangling link is returned as is, so the caller's
#       own dangling-link handling (`-e` on the result, or naming the target) is unchanged.
#   (b) In a LINKED worktree (its .git is a file; read from .git and commondir, never by forking git): the main
#       worktree's PROJECT_PLAN.md link target,
#       when it is a relative path under docs/plans/ and the same path exists in THIS worktree. Directives are
#       tracked, so the branch has its own copy, as the old tracked file did.
#   (c) Otherwise no plan.
# In every case a link into docs/plans/assimilated/ is a finished plan, which is no plan.
#
# Written for bash 3.2 and zsh alike: no arrays, no [[ ]], and no variable named `path` (zsh ties it to $PATH).

# A path with its directory resolved physically, so an absolute link, ./docs/..., and /var vs /private/var spellings of
# the same file compare equal. A missing directory leaves the path as given.
_borg_phys_path() {
    local p="$1" d
    case "$p" in
        */*) ;;
        *)
            printf '%s' "$p"
            return 0
            ;;
    esac
    d="${p%/*}"
    [ -n "$d" ] || d=/
    if d=$(cd -P "$d" 2>/dev/null && pwd -P) && [ -n "$d" ]; then
        printf '%s/%s' "${d%/}" "${p##*/}"
    else
        printf '%s' "$p"
    fi
}

# `$1` without leading and trailing whitespace (spaces and tabs), like Python's str.strip() in the twin.
_borg_plan_trim() {
    local v="$1"
    while :; do
        case "$v" in
            " "* | "	"*) v="${v#?}" ;;
            *) break ;;
        esac
    done
    while :; do
        case "$v" in
            *" " | *"	") v="${v%?}" ;;
            *) break ;;
        esac
    done
    printf '%s' "$v"
}

# True (0) when `$1` is a link target that names a finished plan.
_borg_plan_is_finished() {
    case "$1" in
        *docs/plans/assimilated/*) return 0 ;;
    esac
    return 1
}

# `$1`, a link target read from some checkout's PROJECT_PLAN.md, as the relative path another worktree of the same
# repository can use: prints it and returns 0, or prints nothing and returns 1. Only a relative path under
# docs/plans/ that does not climb out with `..` and is not a finished plan qualifies; a leading `./` is dropped. The
# Python twin is `copyable_target`, which returns the same path or "".
_borg_plan_copy_target() {
    local copied="${1#./}"
    case "$copied" in
        "" | /* | *..*) return 1 ;;
        docs/plans/*) ;;
        *) return 1 ;;
    esac
    _borg_plan_is_finished "$copied" && return 1
    printf '%s' "$copied"
}

# The main worktree's PROJECT_PLAN.md target when `$1` is a linked worktree, or nothing.
# READ FROM THE FILES, NEVER BY FORKING GIT (the Python twin does the same, and `borg link --local` pins its fork
# count): a linked worktree's `.git` is a FILE reading `gitdir: <git dir>`, that git dir holds a `commondir` file naming
# the shared `.git`, and the main worktree is that `.git`'s parent. A main checkout's `.git` is a directory.
_borg_plan_main_target() {
    local root="$1" line gdir common main
    [ -f "$root/.git" ] || return 0
    IFS= read -r line < "$root/.git" || [ -n "$line" ] || return 0
    line=$(_borg_plan_trim "$line")
    case "$line" in gitdir:*) ;; *) return 0 ;; esac
    gdir=$(_borg_plan_trim "${line#gitdir:}")
    case "$gdir" in /*) ;; *) gdir="$root/$gdir" ;; esac
    [ -f "$gdir/commondir" ] || return 0
    common=""
    IFS= read -r common < "$gdir/commondir" || [ -n "$common" ] || return 0
    common=$(_borg_plan_trim "$common")
    [ -n "$common" ] || return 0
    case "$common" in /*) ;; *) common="$gdir/$common" ;; esac
    common=$(_borg_phys_path "$common/x")
    common="${common%/x}"
    [ "${common##*/}" = ".git" ] || return 0
    main="${common%/*}"
    [ -L "$main/PROJECT_PLAN.md" ] || return 0
    readlink "$main/PROJECT_PLAN.md" 2>/dev/null || true
}

_borg_plan_resolve() {
    local root="${1%/}" plan target copied
    [ -n "$root" ] || return 1
    plan="$root/PROJECT_PLAN.md"
    if [ -L "$plan" ] || [ -e "$plan" ]; then
        if [ -L "$plan" ] && [ -e "$plan" ]; then
            target=$(readlink "$plan" 2>/dev/null || true)
            _borg_plan_is_finished "$target" && return 1
        fi
        printf '%s\n' "$plan"
        return 0
    fi
    target=$(_borg_plan_main_target "$root")
    copied=$(_borg_plan_copy_target "$target") || return 1
    [ -f "$root/$copied" ] || return 1
    printf '%s\n' "$root/$copied"
}

# The in-flight link of the checkout at `$1` in the form a NEW worktree can copy (`drone feature`), or nothing: the
# checkout's own PROJECT_PLAN.md is a link, the resolver calls it in-flight (not a finished plan, not a dangling link)
# and its target passes `_borg_plan_copy_target`. The one place the copyable-target checks live.
_borg_plan_link_target() {
    local root="${1%/}" target
    [ -L "$root/PROJECT_PLAN.md" ] || return 0
    [ -n "$(_borg_plan_inflight "$root")" ] || return 0
    target=$(readlink "$root/PROJECT_PLAN.md" 2>/dev/null || true)
    _borg_plan_copy_target "$target" || true
}

_borg_plan_inflight() {
    local root="${1%/}" plan target
    plan=$(_borg_plan_resolve "$root") || return 0
    if [ -L "$plan" ]; then
        target=$(readlink "$plan" 2>/dev/null || true)
        [ -n "$target" ] || return 0
        case "$target" in /*) ;; *) target="$root/$target" ;; esac
        _borg_phys_path "$target"
    elif [ "$plan" != "$root/PROJECT_PLAN.md" ]; then
        _borg_phys_path "$plan"
    fi
}

if [[ "$_who" == nano ]]; then
    MSG="CHORES REMINDER: after your last edit and before you ${_kind}, re-read your whole branch diff and tidy it, then run \`borg chores run\` and fix the stale mentions it lists. Skip this for a docs-only change or a \"fix findings only\" brief."
elif [[ "$_kind" == push ]]; then
    MSG="WORKFLOW REMINDER: About to push. Have you run /simplify on the changed code this session? If yes, proceed. If not, run /simplify first — it catches reuse and quality issues before they land on the remote."
else
    MSG="WORKFLOW REMINDER: About to commit. Have you run /simplify on the changed code this session? If yes, proceed. If not, run /simplify first — it catches reuse and quality issues before they land in git history."
    # The plan, as the shared resolver sees it: a linked worktree without its own link still has the branch's
    # copy of the in-flight directive, and a finished (assimilated) link is no plan. Without the lib, the root file.
    _plan_file="$CWD/PROJECT_PLAN.md"
    if declare -F _borg_plan_resolve >/dev/null; then
        _plan_file=""
        [[ -n "$CWD" ]] && { _plan_file=$(_borg_plan_resolve "$CWD") || _plan_file=""; }
    fi
    if [[ -n "$CWD" && -n "$_plan_file" && -f "$_plan_file" ]]; then
        MSG="$MSG Also: have you run /borg-assimilate to verify acceptance criteria are met?"
    fi
fi

jq -n --arg msg "$MSG" '{
    "hookSpecificOutput": {
        "hookEventName": "PreToolUse",
        "additionalContext": $msg
    }
}' 2>/dev/null
exit 0
