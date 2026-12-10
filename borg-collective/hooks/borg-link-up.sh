#!/usr/bin/env bash
# Built by scripts/build-plugin.sh — self-contained, no external source deps.
command -v borg >/dev/null 2>&1 || exit 0

# borg-link-up.sh — Claude Code / Cortex Code Stop hook
# "Link up" to the collective: flush state from the session when it ends.
#
# Repository sessions:
# - State update (state.json): status=idle, claude_session_id
# - Warns about uncommitted changes (nothing stored: the next session asks git)
# - Cleans up per-repository skill overlays symlinked during link-down
# - Nudges on exit if no checkpoint was recorded this session ("run /borg-link-up next time")
#
# Orchestrator sessions (CWD == $BORG_ORCHESTRATOR_ROOT):
# - No registry writes, no uncommitted-changes scans, no per-repository nudges. Early exit.
#
# Does NOT generate LLM debriefs. Checkpoints are user-authored via /borg-link-up
# (the skill). Registered as a Stop hook in settings.json for both Claude Code and CoCo.

set -euo pipefail

# Ensure pipx user bins and common system paths are available when this hook runs in
# Claude Code's stripped PATH environment. Order mirrors a healthy interactive zsh PATH
# so brew binaries shadow system equivalents (e.g. brew jq before /usr/bin/jq).
PATH="${HOME}/.local/bin:/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/usr/bin:/bin${PATH:+:$PATH}"
export PATH

BORG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/borg"
BORG_REGISTRY="$BORG_DIR/registry.json"

INPUT=$(cat /dev/stdin 2>/dev/null || true)
SESSION_ID=$(printf '%s' "$INPUT" | jq -r '.session_id // ""' 2>/dev/null || true)
CWD=$(printf '%s' "$INPUT" | jq -r '.cwd // ""' 2>/dev/null || true)

[[ -z "$CWD" ]] && exit 0

# ── Inlined helpers (borg-hooks.sh + reaper.sh) — no external source deps ────
#!/usr/bin/env bash
# lib/borg-hooks.sh — shared helpers for borg hook scripts (bash)

# Sync source file to destination using mtime comparison (copy strategy, no symlinks).
# Removes a stale symlink at dst before comparing. No-ops when dst is already current.
# Usage: _borg_sync_file <src> <dst>
# Returns: 0 always (errors suppressed — hook-safe).
_borg_sync_file() {
    local src="$1" dst="$2"
    [[ -f "$src" ]] || return 0
    [[ -L "$dst" ]] && rm -f "$dst"
    if [[ ! -f "$dst" ]] || [[ "$src" -nt "$dst" ]]; then
        cp "$src" "$dst" 2>/dev/null || true
    fi
}

# Resolve repository name by walking up from CWD looking for a .borg-project marker.
# drone up writes this file so container sessions (where CWD is /development/...)
# can be mapped back to the correct registry key.
# Falls back to basename of the directory, which works for host sessions.
_borg_find_repository() {
    local dir="$1"
    while [[ "$dir" != "/" && -n "$dir" ]]; do
        if [[ -f "$dir/.borg-project" ]]; then
            cat "$dir/.borg-project"
            return 0
        fi
        dir="${dir%/*}"
    done
    basename "$1"
}

# Append per-environment extension CLAUDE.md to ~/.claude/CLAUDE.md.
# Idempotent: strips and re-appends the extension block on each call so
# borg-link-down.sh can call it after every CLAUDE.md re-sync without duplicating.
_borg_apply_claude_extensions() {
    local dst="$HOME/.claude/CLAUDE.md"
    local ext_claude="${XDG_CONFIG_HOME:-$HOME/.config}/borg/extensions/CLAUDE.md"
    local marker="<!-- borg-extensions -->"

    [[ -f "$ext_claude" && -f "$dst" ]] || return 0

    # Strip any existing extension block (marker to EOF)
    if grep -q "$marker" "$dst" 2>/dev/null; then
        local tmp="$dst.ext.$$"
        awk -v m="$marker" '$0 == m {exit} {print}' "$dst" > "$tmp" && mv "$tmp" "$dst"
    fi

    # Append fresh extension block
    { printf '\n%s\n' "$marker"; cat "$ext_claude"; } >> "$dst"
}

# True when the current process is inside a container. Matches bash-guard's detection
# (Docker marker plus podman/buildah's /run/.containerenv) so all hooks classify origin
# consistently across runtimes.
_borg_is_container() {
    [[ -f /.dockerenv || -f /run/.containerenv ]]
}

# Fire a macOS user notification. Uses osascript, which posts via Apple-signed
# System Events and renders reliably on macOS 26. Replaced terminal-notifier 2.0.0,
# which was ad-hoc signed and silently dropped by Notification Center.
# Click-to-focus is not available here — tmux bell + `Ctrl+Space >` covers switching.
# Usage: _borg_osa_notify <title> <subtitle> <message>
_borg_osa_notify() {
    local title="$1" subtitle="$2" message="$3"
    # Escape backslash first, then double quote, for AppleScript string literal context.
    title="${title//\\/\\\\}";       title="${title//\"/\\\"}"
    subtitle="${subtitle//\\/\\\\}"; subtitle="${subtitle//\"/\\\"}"
    message="${message//\\/\\\\}";   message="${message//\"/\\\"}"
    local script="display notification \"$message\" with title \"$title\""
    [[ -n "$subtitle" ]] && script+=" subtitle \"$subtitle\""
    script+=" sound name \"Glass\""
    osascript -e "$script" 2>/dev/null || true
}

# Strip raw ASCII control characters that break jq parsing.
# Tab (0x09), LF (0x0A), CR (0x0D) are kept; jq escapes them in string values.
# Use as a pipe filter: `... | _borg_strip_ctl` or wrap a value: `_borg_strip_ctl <<<"$x"`
_borg_strip_ctl() {
    tr -d '\000-\010\013\014\016-\037'
}

# Classify the session by its working directory.
# Returns the literal string "orchestrator" when $1 exactly matches
# $BORG_ORCHESTRATOR_ROOT (default $HOME/dev), "project" otherwise. Exact
# match only — descendant directories of the workspace root are repository
# sessions. The literal "project" is a persisted value (bin/borg-resume writes it
# as the session registry's `mode` field), so it keeps its name. Trailing slashes
# on both sides are trimmed before comparison.
# Side-effect free; safe to call from any hook.
# Usage: _borg_session_mode <cwd>
_borg_session_mode() {
    local cwd="$1"
    local root="${BORG_ORCHESTRATOR_ROOT:-$HOME/dev}"
    # Trim any trailing slashes so "/Users/noah/dev/" matches "/Users/noah/dev"
    while [[ "$cwd" == */ && "$cwd" != "/" ]]; do cwd="${cwd%/}"; done
    while [[ "$root" == */ && "$root" != "/" ]]; do root="${root%/}"; done
    if [[ "$cwd" == "$root" ]]; then
        printf 'orchestrator\n'
    else
        printf 'project\n'
    fi
}

# ─── Per-repository state helpers ────────────────────────────────────────────
# Volatile session state (status, last_activity, claude_session_id,
# has_uncommitted_changes, waiting_reason, notify_origin) lives in
# <repository_dir>/.borg/state.json. This keeps the shared registry as a pure
# discovery index — only stable identity fields (path, source, tmux_window,
# summary, pinned, archived) remain there.

# Machine-local operational state root: ${XDG_STATE_HOME:-$HOME/.local/state}/borg (blank == unset).
# Siblings: lib/state-root.zsh and borg_core/paths.py::state_root -- keep all three identical.
_borg_state_root() {
    printf '%s/borg\n' "${XDG_STATE_HOME:-$HOME/.local/state}"
}

# First 12 hex of sha256 over stdin (shasum on macOS, sha256sum elsewhere).
_borg_sha12() {
    { shasum -a 256 2>/dev/null || sha256sum; } | cut -c1-12
}

# Key naming one repository DIRECTORY's machine-local state: <repo12>-<path12>, or local-<path12> outside a git
# repo. path12 = sha256 of the PHYSICAL directory path (pwd -P, no trailing slash); repo12 = sha256 of
# `git rev-parse --path-format=absolute --git-common-dir`. Per directory (worktrees of one repo can be in
# different statuses at once), namespaced by repo. Siblings, byte-identical: borg_core/paths.py::
# repository_state_key and the other shell copy. Rationale lives in the Python docstring.
# Usage: _borg_repository_state_key <dir> [repo]
# The optional 2nd arg (even empty) is the registry entry's `repo` field: it replaces the git fork, and
# empty means outside git (path-only key). Omit it to fork git. Python sibling: repository_state_key(dir, repo).
_borg_repository_state_key() {
    local _d="${1:?_borg_repository_state_key: dir required}" _phys _repo _tail="" _base _anc
    while [ "${#_d}" -gt 1 ] && [ "${_d%/}" != "$_d" ]; do _d="${_d%/}"; done
    # A missing directory still resolves like Python's realpath: physicalise the deepest existing ancestor.
    _anc="$_d"
    while [ -n "$_anc" ] && [ ! -d "$_anc" ]; do
        _base="${_anc##*/}"
        _tail="/$_base$_tail"
        case "$_anc" in
            */*) _anc="${_anc%/*}" ;;
            *) _anc="." ;;
        esac
    done
    _phys="$(cd "${_anc:-/}" 2>/dev/null && pwd -P)" || _phys="$_d"
    [ "$_phys" = "/" ] && _phys=""
    _phys="$_phys$_tail"
    [ -n "$_phys" ] || _phys="/"
    if [ "${2+set}" = set ]; then
        _repo="$2"
    else
        _repo="$(git -C "$_phys" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" || _repo=""
    fi
    if [ -n "$_repo" ]; then
        printf '%s-%s\n' "$(printf '%s' "$_repo" | _borg_sha12)" "$(printf '%s' "$_phys" | _borg_sha12)"
    else
        printf 'local-%s\n' "$(printf '%s' "$_phys" | _borg_sha12)"
    fi
}

# <state root>/projects/<key>/state.json for a repository directory. Creates nothing.
# Usage: _borg_repository_state_file <dir> [repo]    (repo: see _borg_repository_state_key)
_borg_repository_state_file() {
    printf '%s/projects/%s/state.json\n' "$(_borg_state_root)" "$(_borg_repository_state_key "${1:?_borg_repository_state_file: dir required}" ${2+"$2"})"
}

# Resolve an operational file for READING: the state root's copy if it exists, else the old
# config-dir location ($BORG_DIR, else ${XDG_CONFIG_HOME:-$HOME/.config}/borg). Expand phase of the
# config -> state-root move: readers accept both before any writer moves. Neither existing prints
# the OLD path, so callers' absent handling is unchanged. Reader-only; writers must not call this.
# Usage: _borg_operational_file <name>     (name may contain a subdir, e.g. recon/last-run)
_borg_operational_file() {
    local _new
    _new="$(_borg_state_root)/${1:?_borg_operational_file: name required}"
    if [ -e "$_new" ]; then
        printf '%s\n' "$_new"
    else
        printf '%s/%s\n' "${BORG_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/borg}" "$1"
    fi
}

# Log retention: cap an append-only log at BORG_LOG_CAP_BYTES, keeping ONE previous generation.
# Cap = 1 MiB: roughly 8,000 memory-hits rows or 2,000 agents.jsonl rows -- months of history at
# today's write rates, so a history reader loses nothing it uses, while the worst case per log is
# 2 MiB (file + .1). One generation, not N: the fewest moving parts that still bounds disk.
# Siblings: borg_core/retention.py::rotate_log (Python). Same contract: size >= cap rotates.
# Call it IMMEDIATELY BEFORE the append, so the live file exists again as soon as the write lands
# (tail -n 1 readers such as usage-samples.jsonl never see a missing file after a write).
# Usage: _borg_rotate_log <file> [cap_bytes]
# Returns: 0 always; silent on every path (fail-open -- a hook's stdout is JSON).
# Race: two concurrent writers may both rotate, costing at most the older generation.
_borg_rotate_log() {
    local _f="${1:-}" _cap="${2:-${BORG_LOG_CAP_BYTES:-1048576}}" _size
    { [ -n "$_f" ] && [ -f "$_f" ] && [ ! -L "$_f" ]; } 2>/dev/null || return 0
    case "$_cap" in ''|*[!0-9]*) _cap=1048576 ;; esac
    _size="$(wc -c < "$_f" 2>/dev/null | tr -d ' ')" || return 0
    case "$_size" in ''|*[!0-9]*) return 0 ;; esac
    [ "$_size" -ge "$_cap" ] 2>/dev/null || return 0
    { mv -f "$_f" "$_f.1"; } 2>/dev/null || true
    return 0
}

# Canonical path to a repository's state file.
# Usage: _borg_state_file <repository_dir>
_borg_state_file() {
    printf '%s/.borg/state.json\n' "${1:?_borg_state_file: dir required}"
}

# The state.json to READ for a repository: the per-repository state-root copy if it exists, else the legacy
# <dir>/.borg/state.json (also the answer when neither exists, so absent-handling is unchanged). Expand phase of
# AC5: readers accept both before any writer moves. READER-ONLY -- writers use
# _borg_repository_state_file. Optional 2nd arg is the registry entry's `repo` field (fast path, no git fork; see
# _borg_repository_state_key). Usage: _borg_state_read_path <repository_dir> [repo]
_borg_state_read_path() {
    local _new
    _new="$(_borg_repository_state_file "$@")"
    if [ -f "$_new" ]; then
        printf '%s\n' "$_new"
    else
        _borg_state_file "$1"
    fi
}

# Read state.json; emit '{}' when the file does not exist yet. Reads new-then-legacy; writes go to
# the new path.
# Usage: _borg_state_read <repository_dir> [repo]
_borg_state_read() {
    local sf
    sf=$(_borg_state_read_path "$@")
    if [[ -f "$sf" ]]; then
        cat "$sf"
    else
        printf '{}\n'
    fi
}

# Return the canonical repository directory for state.json. Prefers the registry's
# registered path for the repository (so host-path state.json is used even from a
# container session). Falls back to CWD when the registry path is absent or the
# directory doesn't exist on disk.
# Reads $BORG_REGISTRY from the calling hook's environment.
# Usage: PROJ_DIR=$(_borg_resolve_proj_dir "$REPOSITORY" "$CWD")
_borg_resolve_proj_dir() {
    local repository="$1" cwd="$2" rp
    if [[ -f "$BORG_REGISTRY" ]]; then
        rp=$(jq -r --arg p "$repository" '.repositories[$p].path // ""' "$BORG_REGISTRY" 2>/dev/null || true)
        [[ -n "$rp" && "$rp" != "null" && -d "$rp" ]] && { printf '%s\n' "$rp"; return; }
    fi
    printf '%s\n' "$cwd"
}

# Set the global _REPO to the registry `repo` of <repository> when its entry is registered AT <proj_dir>
# (possibly empty: no repo recorded == the path-only key); leave _REPO UNSET otherwise. Callers expand
# `${_REPO+"$_REPO"}` into the state helpers, so a registered repository is keyed exactly as every registry-driven
# reader keys it (borg-link-down's overlay, registry.zsh, borg_core.link) and an unregistered CWD forks git.
# A writer keying differently from the readers would leave a stale shadow. Reads $BORG_REGISTRY.
# Usage: _borg_proj_repo <repository> <proj_dir>
_borg_proj_repo() {
    local _r
    unset _REPO
    [[ -f "${BORG_REGISTRY:-}" ]] || return 0
    _r=$(jq -r --arg p "$1" --arg d "$2" \
        '.repositories[$p] | select((.path // "") == $d) | "R" + (.repo // "" | if type == "string" then . else "" end)' \
        "$BORG_REGISTRY" 2>/dev/null) || return 0
    [[ -n "$_r" ]] && _REPO="${_r#R}"
    return 0
}

# Atomic write to the per-repository state-root path (AC5 step c: the legacy <dir>/.borg/state.json is never
# written) -- strip control chars, reject empty result, tmp+mv. Optional 3rd arg: registry `repo` (see
# _borg_repository_state_key); omit it to fork git.
# Usage: _borg_state_write <repository_dir> <json> [repo]
_borg_state_write() {
    local dir="$1" json="$2"
    local sf
    sf=$(_borg_repository_state_file "$dir" ${3+"$3"})
    mkdir -p "${sf%/*}"
    local tmp="${sf}.tmp.$$"
    printf '%s' "$json" | tr -d '\000-\010\013\014\016-\037' > "$tmp"
    [[ -s "$tmp" ]] || { rm -f "$tmp"; return 1; }
    mv "$tmp" "$sf"
}

# Reaper predicate: sourced from lib/reaper.sh (single home shared with registry.zsh).
#
# This file is sourced by BOTH bash hooks and the zsh binaries bin/borg-notifyd and
# bin/borg-cortex-watch. zsh has no BASH_SOURCE, so a bare "${BASH_SOURCE[0]}" expanded to
# nothing there, sourced "/reaper.sh", and killed both agents with exit 127 on every fire --
# while `launchctl list` reported them registered. zsh sets $0 to the sourced file's path, and
# bash sets BASH_SOURCE[0], so the ":-" default covers both (verified under `set -u` in each).

# Snapshot of live tmux window names (one per line). Empty when tmux is down.
# Honors BORG_TMUX_SESSION (default "borg"), matching lib/tmux.zsh.
_borg_live_windows() {
    local session="${BORG_TMUX_SESSION:-borg}"
    command -v tmux >/dev/null 2>&1 || return 0
    tmux has-session -t "$session" 2>/dev/null || return 0
    tmux list-windows -t "$session" -F '#W' 2>/dev/null || true
}

# ── Inlined: reaper.sh ──────────────────────────────────────────────────────
#!/usr/bin/env sh
# shellcheck shell=bash  # lint as bash: both bash (hooks) and zsh source this file
# lib/reaper.sh — shared reaper predicate for borg hooks and the zsh CLI.
#
# Sourceable from both bash (hooks) and zsh (lib/registry.zsh). Provides:
#   BORG_REAP_STALE_HOURS — staleness threshold in hours (default 12)
#   _borg_should_reap <status> <last_activity_iso> <has_live_window: 1|0>
#   _borg_worktree_is_stale <repo_path> <worktree_path>
#   _borg_reap_worktrees <repo_path>   (BORG_REAP_DRY_RUN=1: print, remove nothing; BORG_REAP_GH=1: allow gh)

BORG_REAP_STALE_HOURS="${BORG_REAP_STALE_HOURS:-12}"

# ── Session staleness predicate ───────────────────────────────────────────────

# Predicate: should this repository's active/waiting status be reaped to idle?
# Args: <status> <last_activity_iso> <has_live_window: 1|0>
# Returns 0 (reap) when status is active/waiting AND no live window AND
# last_activity is missing or older than BORG_REAP_STALE_HOURS. Returns 1 (keep).
_borg_should_reap() {
    local st="$1" last="$2" live="${3:-0}"
    if [ "$st" != "active" ] && [ "$st" != "waiting" ]; then
        return 1
    fi
    if [ "$live" = "1" ]; then
        return 1
    fi
    local threshold="${BORG_REAP_STALE_HOURS:-12}"
    if [ -z "$last" ] || [ "$last" = "null" ]; then
        return 0
    fi
    local epoch_ts epoch_now age_h
    epoch_ts=$(date -j -u -f "%Y-%m-%dT%H:%M:%SZ" "$last" +%s 2>/dev/null \
        || TZ=UTC date -d "$last" +%s 2>/dev/null) || return 0
    epoch_now=$(date +%s)
    age_h=$(( (epoch_now - epoch_ts) / 3600 ))
    [ "$age_h" -ge "$threshold" ]
}

# ── Nanoprobe worktree reaper ─────────────────────────────────────────────────
#
# Borg-managed worktrees live at:
#   ${XDG_STATE_HOME:-$HOME/.local/state}/borg/worktrees/<repo-basename>/<slug>
#
# A worktree is considered stale when its branch has been merged into the repo's
# default branch OR when its last activity (tip commit / index mtime) is older than
# BORG_REAP_STALE_HOURS and it has no unpushed commits. Only worktrees under the borg state dir are ever
# touched — non-borg worktrees are completely ignored.

# DERIVED, NEVER HARDCODED. This default shipped as a literal `/Users/noah/...` on 2026-06-10
# (6501294) and was wrong on the machine it shipped from -- $HOME is /Users/<user> -- so
# `_borg_reap_worktrees` hit its `[ -d "$wt_base" ] || return 0` guard on every repo and the
# hourly LaunchAgent was a no-op for ~3.5 months while 15 real worktrees accumulated under the
# correct path. Nothing in borg.zsh, install.sh or any hook sets this variable: the only
# assignments in the tree are in tests, which is precisely why the suite stayed green. Same class
# as the BORG_REGISTRY and XDG_CONFIG_HOME entries in docs/agents/learned.md and hooks/CLAUDE.md -- a test that
# supplies the value the production path is supposed to derive proves nothing about production.
#
# The expression is byte-identical to the one install.sh uses for its usage-watch paths and to
# cmd_doctor's `state_dir` in borg.zsh, so the reaper cannot read a directory `borg doctor` does not
# report on. NAMED, NOT PINNED: `docs/plans/directives/2026-08-31-retire-the-line-pin.md` retires
# `file:NNN` from prose repo-wide, and this comment earned the lesson the hard way -- the first
# draft pinned two line numbers, and review found the same pin resolving to 2496 on this branch and
# 2482 on another, both correct for where they were read. Grep the expression instead.
BORG_WORKTREE_STATE_DIR="${BORG_WORKTREE_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/borg/worktrees}"

# The ref a branch is judged against: refs/remotes/origin/<default> when it resolves (the local default
# branch can lag origin by many commits), else the local default branch. Prints the ref name.
# Args: <repo_path>
_borg_default_ref() {
    local repo="$1" db
    db=$(git -C "$repo" symbolic-ref refs/remotes/origin/HEAD 2>/dev/null | sed 's|refs/remotes/origin/||')
    if [ -z "$db" ]; then
        db=$(git -C "$repo" rev-parse --abbrev-ref HEAD 2>/dev/null) || db="main"
    fi
    if git -C "$repo" rev-parse --verify -q "refs/remotes/origin/${db}^{commit}" >/dev/null 2>&1; then
        printf 'refs/remotes/origin/%s\n' "$db"
    else
        printf '%s\n' "$db"
    fi
}

# THE "is merged" predicate, shared by the stale check and the reason string so they cannot disagree.
# Args: <repo_path> <branch>
# Returns 0 and prints "ancestor" or "squash" when the branch is merged; returns 1 (prints nothing) otherwise.
#   1. ancestor: the branch tip is reachable from the default ref (merge commits, fast-forwards).
#   2. squash: `git merge-tree --write-tree <default> <branch>` yields exactly the default ref's tree, i.e. the
#      branch adds nothing. This repo squash-merges every PR, so (1) never fires for it. A conflict or a
#      different tree means NOT merged (the safe direction); an old git without --write-tree falls through.
#   3. gh (only when BORG_REAP_GH=1, never from hooks): a merged PR exists for the branch. Any failure = no.
# A branch whose tip equals the default tip is a fresh branch with no work, never "merged"; nor is one whose only
# reflog entry is its creation (a fresh branch the default branch has since moved past).
# Args: <repo_path> <ref> [detached: 1 = <ref> is a commit SHA, so a branch-name lookup (gh --head) is meaningless]
_borg_branch_merged() {
    local repo="$1" branch="$2" detached="${3:-}" dref br_sha d_sha d_tree m_tree
    dref=$(_borg_default_ref "$repo")
    br_sha=$(git -C "$repo" rev-parse "$branch" 2>/dev/null) || return 1
    d_sha=$(git -C "$repo" rev-parse "$dref" 2>/dev/null) || return 1
    [ -n "$br_sha" ] && [ -n "$d_sha" ] && [ "$br_sha" != "$d_sha" ] || return 1

    # A branch that never got a commit of its own is not merged work, however far the default branch has moved on:
    # its tip is an ancestor of (and its tree adds nothing to) the default ref, so the checks below would read it as
    # merged and reap a worktree an agent is about to use (#598 item 15). Its reflog is the one record of that: a
    # single "branch: Created from" entry. A missing or expired reflog falls through to the checks below.
    local reflog
    reflog=$(git -C "$repo" reflog show --format=%gs "refs/heads/$branch" 2>/dev/null) || reflog=""
    case "$reflog" in
        "branch: Created from "*)
            [ "$(printf '%s\n' "$reflog" | wc -l | tr -d ' ')" = "1" ] && return 1 ;;
    esac

    if git -C "$repo" merge-base --is-ancestor "$branch" "$dref" 2>/dev/null; then
        printf 'ancestor\n'
        return 0
    fi

    d_tree=$(git -C "$repo" rev-parse "${dref}^{tree}" 2>/dev/null) || d_tree=""
    m_tree=$(git -C "$repo" merge-tree --write-tree "$dref" "$branch" 2>/dev/null | sed -n 1p) || m_tree=""
    if [ -n "$d_tree" ] && [ "$m_tree" = "$d_tree" ]; then
        printf 'squash\n'
        return 0
    fi

    if [ "${BORG_REAP_GH:-}" = "1" ] && [ "$detached" != "1" ]; then
        local n
        n=$(cd "$repo" 2>/dev/null && gh pr list --state merged --head "$branch" --json number --jq length 2>/dev/null) \
            || n=""
        case "$n" in ''|*[!0-9]*) ;; *) if [ "$n" -ge 1 ]; then printf 'squash\n'; return 0; fi;; esac
    fi
    return 1
}

# What a worktree is judged by: its branch name, or its OWN commit SHA when HEAD is detached. For a detached
# worktree `rev-parse --abbrev-ref HEAD` prints the literal string HEAD, which `_borg_branch_merged` would resolve
# in the MAIN checkout (issue 570: a lagging main made every detached worktree look merged). Sets the globals
# _BORG_WT_REF and _BORG_WT_DETACHED (1|0) instead of printing, so callers keep both without a subshell.
# Args: <worktree_path>. Returns 1 when HEAD cannot be resolved.
_borg_wt_ref() {
    _BORG_WT_DETACHED=0
    if git -C "$1" symbolic-ref -q HEAD >/dev/null 2>&1; then
        _BORG_WT_REF=$(git -C "$1" rev-parse --abbrev-ref HEAD 2>/dev/null) || return 1
    else
        _BORG_WT_REF=$(git -C "$1" rev-parse HEAD 2>/dev/null) || return 1
        _BORG_WT_DETACHED=1
    fi
}

# Predicate: is this worktree stale?
# Args: <repo_path> <worktree_path>
# Returns 0 (stale) when the branch has been merged into the default branch (i.e.
# the branch has unique commits AND all of them are now reachable from the default
# branch), OR when its last activity (the newer of the branch-tip commit time and the per-worktree
# index mtime) is older than BORG_REAP_STALE_HOURS and the branch has no unpushed commits.
# Returns 1 (keep) for fresh or unmerged worktrees.
_borg_worktree_is_stale() {
    local repo="$1" wt="$2"
    [ -d "$wt" ] || return 0

    local wt_branch
    _borg_wt_ref "$wt" || return 1
    wt_branch="$_BORG_WT_REF"

    if _borg_branch_merged "$repo" "$wt_branch" "$_BORG_WT_DETACHED" >/dev/null; then
        return 0
    fi

    local default_branch
    default_branch=$(_borg_default_ref "$repo")

    # Never reap on age while the branch holds work that exists nowhere else: commits not on
    # its upstream, or (no upstream) commits not on the default branch.
    local ahead
    if git -C "$wt" rev-parse --verify -q '@{u}' >/dev/null 2>&1; then
        ahead=$(git -C "$wt" rev-list --count '@{u}..HEAD' 2>/dev/null) || ahead=1
    else
        ahead=$(git -C "$wt" rev-list --count "${default_branch}..HEAD" 2>/dev/null) || ahead=1
    fi
    case "$ahead" in ''|*[!0-9]*) return 1;; esac
    [ "$ahead" -gt 0 ] && return 1

    # Activity = newest of the branch tip's committer time and the per-worktree index mtime.
    # The worktree directory's own mtime is NOT used: it changes only when direct entries are
    # added or removed, so commits and subdirectory edits never touched it.
    local threshold="${BORG_REAP_STALE_HOURS:-12}"
    local ct idx imtime last now age_h
    ct=$(git -C "$wt" log -1 --format=%ct 2>/dev/null)
    case "$ct" in ''|*[!0-9]*) ct=0;; esac
    idx=$(git -C "$wt" rev-parse --git-path index 2>/dev/null)
    case "$idx" in ''|/*) ;; *) idx="$wt/$idx";; esac
    imtime=$(stat -c %Y "$idx" 2>/dev/null || stat -f %m "$idx" 2>/dev/null)
    case "$imtime" in ''|*[!0-9]*) imtime=0;; esac
    last=$ct
    [ "$imtime" -gt "$last" ] && last=$imtime
    [ "$last" -gt 0 ] || return 1
    now=$(date +%s)
    age_h=$(( (now - last) / 3600 ))
    [ "$age_h" -ge "$threshold" ]
}

# Remove stale borg-managed worktrees for a given repo.
# Args: <repo_path>
# Prints one line per removed worktree to stdout: "<worktree_path>\t<reason>"
# Never touches worktrees outside BORG_WORKTREE_STATE_DIR.
# Never removes a worktree with uncommitted changes (git status --porcelain non-empty).
# Safe to call even when the state dir or repo subdir does not exist.
_borg_reap_worktrees() {
    local repo="$1"
    local repo_name
    repo_name="${repo##*/}"
    local wt_base="${BORG_WORKTREE_STATE_DIR}/${repo_name}"

    [ -d "$wt_base" ] || return 0

    # zsh re-declaring an already-set `local` PRINTS `name=value` to stdout, which would corrupt the
    # path<TAB>reason record stream: declare everything once, here, never inside the loop. zsh also
    # treats an unmatched glob as fatal, so enable nullglob there (a no-op elsewhere).
    local wt reason wt_branch kind
    [ -n "${ZSH_VERSION:-}" ] && setopt localoptions nullglob
    for wt in "$wt_base"/*/; do
        wt="${wt%/}"
        [ -d "$wt" ] || continue

        # --no-optional-locks: a plain status may rewrite the index, bumping the very mtime the
        # staleness check reads, so the reaper own probe would count as activity.
        if git -C "$wt" --no-optional-locks status --porcelain 2>/dev/null | grep -q .; then
            continue
        fi

        if _borg_worktree_is_stale "$repo" "$wt"; then
            _borg_wt_ref "$wt" || true
            wt_branch="$_BORG_WT_REF"

            kind=$(_borg_branch_merged "$repo" "$wt_branch" "$_BORG_WT_DETACHED") || kind=""
            case "$kind" in
                ancestor) reason="branch merged";;
                squash) reason="branch merged (squash)";;
                *) reason="stale (>${BORG_REAP_STALE_HOURS:-12}h)";;
            esac

            if [ "${BORG_REAP_DRY_RUN:-}" = "1" ]; then
                printf '%s\t%s\n' "$wt" "$reason"
                continue
            fi
            if git -C "$repo" worktree remove --force "$wt" 2>/dev/null; then
                printf '%s\t%s\n' "$wt" "$reason"
            fi
        fi
    done

    [ "${BORG_REAP_DRY_RUN:-}" = "1" ] && return 0
    git -C "$repo" worktree prune 2>/dev/null || true

    if [ -d "$wt_base" ]; then
        set -- "$wt_base"/*/
        [ -e "$1" ] || rmdir "$wt_base" 2>/dev/null || true
    fi
}

# ── Registry top-level key (contract: only `repositories` is read) ────────────
#
# The registry file's entry map is `repositories`. The retired `projects` key is no longer read anywhere
# (contract step of the expand -> migrate -> contract rename). A file that still has ONLY `projects` must
# never read as an empty registry (a later write would then replace it and lose every entry), so the
# readers that can fail loudly call borg_registry_guard first. The Python side's twin is
# borg_core.paths.require_registry_key; `python3 -m borg_core.registry.cli migrate-key` (run by
# `borg setup`) is the way out. It lives in this file only because this is the one file already sourced by
# the zsh CLI, the bash hooks and (inlined) the plugin build.

# True (0) when <file> (default $BORG_REGISTRY) is a registry that has `projects` and not `repositories`.
# Forks nothing extra unless the file mentions "projects" at all.
borg_registry_legacy_key() {
    local _f="${1:-$BORG_REGISTRY}"
    [ -f "$_f" ] || return 1
    case "$(< "$_f")" in
        *'"projects"'*) jq -e 'type == "object" and has("projects") and (has("repositories") | not)' "$_f" >/dev/null 2>&1 ;;
        *) return 1 ;;
    esac
}

# Print the one-line error and return 1 when <file> still has only the retired key; 0 otherwise.
borg_registry_guard() {
    local _f="${1:-$BORG_REGISTRY}"
    borg_registry_legacy_key "$_f" || return 0
    printf "borg: registry file (%s) still uses the retired 'projects' key, which is no longer read; run \`borg setup\` or \`python3 -m borg_core.registry.cli migrate-key\` to rename it to 'repositories'\n" "$_f" >&2
    return 1
}
# ── End inlined helpers ─────────────────────────────────────────────────────

# Fail open: every write below goes through the lib's state helpers, so without it there is nothing to do.
declare -F _borg_session_mode >/dev/null || exit 0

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
# A missing resolver (a stale install; the plugin build always inlines it) skips only the plan checks: the rest of the
# hook (registry write, memory gate) must still run, so the plan helpers become no-ops.
if ! declare -F _borg_plan_inflight >/dev/null; then
    _borg_plan_inflight() { return 0; }
    _borg_phys_path() { printf '%s' "$1"; }
fi

# Orchestrator-mode sessions touch no per-repository state: no registry writes,
# uncommitted-changes scans, or checkpoint nudges. Checkpoints written via
# /borg-link-up during the session already live at $CWD/.borg/checkpoints/<ts>.md —
# that is the durable record; nothing further to do here.
if [[ "$(_borg_session_mode "$CWD")" == "orchestrator" ]]; then
    exit 0
fi

# A Stop hook that exits 0 has its stderr sent to the debug log only -- never the user, never
# Claude (https://code.claude.com/docs/en/hooks, "Exit code 0"). The user-visible channel is ONE
# JSON object on stdout carrying `systemMessage` (plain text, no ANSI), emitted at the end.
# Warnings accumulate here; nothing else in this script may write to stdout.
#
# Stop fires after EVERY assistant turn, not once at session end, so each distinct warning is
# shown AT MOST ONCE per session_id and again only when its content changes. Seen-keys live in
# <state root>/stop-warnings/<session_id>, one sha12 of (message + fingerprint) per line. Every
# failure path fails OPEN toward visibility: no session_id or an unwritable store -> warn anyway.
WARNINGS=""
_warn() {
    local msg="$1" fp="${2:-}" key sid dir
    if [[ -n "$SESSION_ID" ]]; then
        sid="${SESSION_ID//[^A-Za-z0-9_-]/_}"
        dir="$(_borg_state_root)/stop-warnings"
        key=$(printf '%s\n%s' "$msg" "$fp" | _borg_sha12 2>/dev/null || true)
        if [[ -n "$key" ]]; then
            if grep -qxF "$key" "$dir/$sid" 2>/dev/null; then
                return 0
            fi
            { mkdir -p "$dir" && printf '%s\n' "$key" >> "$dir/$sid"; } 2>/dev/null || true
        fi
    fi
    WARNINGS+="${WARNINGS:+$'\n\n'}$msg"
}

REPOSITORY=$(_borg_find_repository "$CWD")

PROJ_DIR=$(_borg_resolve_proj_dir "$REPOSITORY" "$CWD")

# Check for uncommitted changes (warn via systemMessage; nothing is stored: readers ask git)
UNCOMMITTED=""
if command -v git >/dev/null 2>&1; then
    if git -C "$CWD" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
        UNCOMMITTED=$(git -C "$CWD" status --porcelain 2>/dev/null | grep -v "^??" || true)
    fi
fi

if [[ -n "$UNCOMMITTED" ]]; then
    _warn "▸ WARNING: ${REPOSITORY} has uncommitted changes
  Run /simplify then commit before your next session." "$UNCOMMITTED"
fi

# Clock divergence check: compare the newest checkpoint filename's encoded timestamp
# (<YYYY-MM-DD-HHMM>...) against the checkpoint file's actual mtime. A container/VM
# clock that froze during a laptop sleep/resume (e.g. the Podman VM) shows up as a
# large gap between "when the name says it was written" and "when the filesystem says
# it was written" — a direct, dependency-free divergence signal that needs no separate
# host-time source. >5 minutes of skew is treated as divergence.
CLOCK_DIVERGED=false
CLOCK_DELTA=0
_cdiv_dir="$CWD/.borg/checkpoints"
if [[ -d "$_cdiv_dir" ]]; then
    _cdiv_latest=$(find "$_cdiv_dir" -maxdepth 1 -name "*.md" 2>/dev/null | sort -r | head -1 || true)
    if [[ -n "$_cdiv_latest" && -f "$_cdiv_latest" ]]; then
        _cdiv_base="${_cdiv_latest##*/}"
        _cdiv_ts="${_cdiv_base:0:15}"
        if [[ "$_cdiv_ts" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}-[0-9]{4}$ ]]; then
            _cdiv_name_epoch=$(date -j -f "%Y-%m-%d-%H%M" "$_cdiv_ts" +%s 2>/dev/null \
                || date -d "${_cdiv_ts:0:10} ${_cdiv_ts:11:2}:${_cdiv_ts:13:2}" +%s 2>/dev/null || true)
            # GNU first: GNU `stat -f` prints a filesystem block to STDOUT before exiting 1, so a
            # bsd||gnu chain captures "File: ...\nID: ...\n<epoch>" and the arithmetic below dies
            # with "File: unbound variable" under `set -u`. BSD's `stat -c` fails with empty stdout.
            _cdiv_mtime_epoch=$(stat -c %Y "$_cdiv_latest" 2>/dev/null || stat -f %m "$_cdiv_latest" 2>/dev/null || true)
            if [[ -n "$_cdiv_name_epoch" && -n "$_cdiv_mtime_epoch" ]]; then
                CLOCK_DELTA=$(( _cdiv_mtime_epoch - _cdiv_name_epoch ))
                (( CLOCK_DELTA < 0 )) && CLOCK_DELTA=$(( -CLOCK_DELTA ))
                (( CLOCK_DELTA > 300 )) && CLOCK_DIVERGED=true
            fi
        fi
    fi
fi

# Write status=idle + session fields + clock_divergence to state.json (same atomic tmp+mv write this hook already
# uses for every other field). No last_activity or has_uncommitted_changes: both are derived at read time, and a
# turn end (the usage-watch sweep's included) is not activity.
_borg_proj_repo "$REPOSITORY" "$PROJ_DIR"
_cur_state=$(_borg_state_read "$PROJ_DIR" ${_REPO+"$_REPO"})
_new_state=$(printf '%s' "$_cur_state" | jq \
    --arg sid "$SESSION_ID" \
    --argjson diverged "$CLOCK_DIVERGED" \
    --argjson delta "$CLOCK_DELTA" \
    '.status = "idle" | del(.waiting_reason) |
     .clock_divergence = {detected: $diverged, delta_seconds: $delta} |
     (if $sid != "" then .claude_session_id = $sid else . end)')
_borg_state_write "$PROJ_DIR" "$_new_state" ${_REPO+"$_REPO"} || true

# Per-repository skill overlay cleanup
CLAUDE_SKILLS_DIR="$HOME/.claude/skills"
REPOSITORY_SKILLS_DIR="$CWD/.borg/skills"
if [[ -d "$REPOSITORY_SKILLS_DIR" ]]; then
    for _skill_dir in "$REPOSITORY_SKILLS_DIR"/*/; do
        [[ -d "$_skill_dir" ]] || continue
        _skill_name="${_skill_dir%/}"
        _skill_name="${_skill_name##*/}"
        _target="$CLAUDE_SKILLS_DIR/$_skill_name"
        if [[ -L "$_target" ]]; then
            _link=$(readlink "$_target" 2>/dev/null || true)
            [[ "$_link" == "${_skill_dir%/}" ]] && rm -f "$_target" || true
        fi
    done
fi

# Nudge: if no checkpoint from the last hour, remind to run /borg-link-up
CHECKPOINT_DIR="$CWD/.borg/checkpoints"
if [[ -d "$CHECKPOINT_DIR" ]]; then
    _recent_cp=$(find "$CHECKPOINT_DIR" -maxdepth 1 -name "*.md" -mmin -60 2>/dev/null | head -1 || true)
    if [[ -z "$_recent_cp" ]]; then
        _warn "▸ No checkpoint in the last hour for ${REPOSITORY}
  Run /borg-link-up next session to save state for future resumption.
  Better still, checkpoint before the session goes idle, while its cache is still warm: a checkpoint after a long idle gap pays to reload the whole context."
    fi
fi

# Directive reconciliation nudge: if commits were made this session, check whether any
# open directive's ## Key Files section mentions a path touched by those commits.
# Match against ## Key Files only to avoid false positives from freeform body text.
DIRECTIVES_DIR="$CWD/docs/plans/directives"
if [[ -d "$DIRECTIVES_DIR" ]] && command -v git >/dev/null 2>&1; then
    if git -C "$CWD" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
        # Collect files changed by the most recent commit (if any)
        _changed_files=$(git -C "$CWD" diff --name-only HEAD~1 HEAD 2>/dev/null || true)
        if [[ -n "$_changed_files" ]]; then
            _matched_directives=""
            # The in-flight directive (PROJECT_PLAN.md link target, #538) is the plan, not an open directive.
            # Compared by physical path so absolute, ./docs and /var vs /private/var spellings all match. In a
            # linked worktree with no link of its own the resolver names the branch's copy of the directive.
            _inflight=$(_borg_plan_inflight "$CWD")
            while IFS= read -r -d '' _dfile; do
                [[ -n "$_inflight" && "$(_borg_phys_path "$_dfile")" == "$_inflight" ]] && continue
                _dname="${_dfile##*/}"
                # Extract only the ## Key Files section lines
                _key_files=$(awk '
                    /^## Key Files/ { found=1; next }
                    found && /^## / { exit }
                    found { print }
                ' "$_dfile" 2>/dev/null || true)
                [[ -z "$_key_files" ]] && continue
                # Check if any changed file appears in the Key Files section
                while IFS= read -r _cf; do
                    [[ -z "$_cf" ]] && continue
                    _cf_base="${_cf##*/}"
                    if echo "$_key_files" | grep -qF "$_cf_base" 2>/dev/null; then
                        _matched_directives+="  - ${_dname}"$'\n'
                        break
                    fi
                done <<< "$_changed_files"
            done < <(find "$DIRECTIVES_DIR" -maxdepth 1 -name "*.md" -print0 2>/dev/null | sort -z)
            if [[ -n "$_matched_directives" ]]; then
                _warn "▸ Directive reconciliation? Committed files overlap with:
${_matched_directives}  Review open directives and update checkboxes if this work advances them."
            fi
        fi
    fi
fi

# Emit ONE object. No warnings => no stdout at all (nothing to show, nothing to mis-parse).
if [[ -n "$WARNINGS" ]]; then
    jq -n --arg msg "$WARNINGS" '{systemMessage: $msg}'
fi

exit 0
