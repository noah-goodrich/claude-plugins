#!/usr/bin/env bash
# Built by scripts/build-plugin.sh — self-contained, no external source deps.
command -v borg >/dev/null 2>&1 || exit 0

# borg-plan-promote.sh — PreToolUse hook: auto-promote in-session plan to a directive linked from PROJECT_PLAN.md
#
# Fires on Edit, Write, NotebookEdit tool calls (and Cortex Code CLI's lowercase edit, write).
# When Claude Code exits plan mode (ExitPlanMode) and the user proceeds to implementation, this hook captures the plan
# and writes it to docs/plans/directives/<date>-<slug>.md, linking PROJECT_PLAN.md to it (never tracked, #538), before
# the first file edit — silently, without blocking.
#
# Gates:
#   1. Repository-mode only (not orchestrator).
#   2. Edit target must be inside the repo working tree, and must not itself be a docs/plans/directives/*.md file
#      (that call is /borg-plan creating the directive: one creator wins).
#   3. cwd must be a git repo (used to find repo root).
#   4. No existing PROJECT_PLAN.md (a file or a live link; a dangling link is no plan) at the root, nor the legacy
#      docs/plans/PROJECT_PLAN.md.
#   5. Session JSONL must contain an ExitPlanMode tool call since the most recent
#      non-meta user message (i.e. the current user turn).
#
# Cortex Code CLI branch (PostToolUse on ExitPlanMode): Cortex's transcript is a conversations/<id>.json file, not
# the Claude JSONL gate 5 reads, so the branch below reads the plan from tool_input.plan instead. It applies gates 1,
# 3 and 4, writes the directive and link as above, and also overwrites the team plan file
# .cortex/plans/plan-<task-id>.md the response names (never the plan_<timestamp>.md files Cortex writes itself). The
# Claude path is unchanged.
#
# Always exits 0 — never blocks. On any unexpected failure, logs a debug line to
# ~/.local/state/borg/plan-promote-debug.log and exits 0.
#
# Registered as a PreToolUse hook in ~/.claude/settings.json, and in Cortex's hooks.json as PreToolUse (no-op there,
# Cortex payloads fail gate 5) and as PostToolUse on ExitPlanMode|exit_plan_mode (the Cortex branch).

set -euo pipefail

# BORG_PLAN_PROMOTE_PATH replaces the directories prepended below (a test-only override, like borg.zsh's
# BORG_PATH_PREFIX): a test points it at a dir it controls, so which `borg` the hook finds never depends on the
# machine's Homebrew dirs.
_borg_user_path="${HOME}/.config/dotfiles/zsh/bin:${HOME}/.local/bin"
_borg_sys_path="/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/usr/bin:/bin"
PATH="${BORG_PLAN_PROMOTE_PATH:-${_borg_user_path}:${_borg_sys_path}}${PATH:+:$PATH}"
export PATH

STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/borg"
DEBUG_LOG="$STATE_DIR/plan-promote-debug.log"

_debug() {
    mkdir -p "$STATE_DIR" 2>/dev/null || true
    # Retention: cap the log at 1 MiB, one previous generation (_borg_rotate_log, lib/borg-hooks.sh).
    { type _borg_rotate_log >/dev/null 2>&1 && _borg_rotate_log "$DEBUG_LOG"; } 2>/dev/null || true
    printf '%s [borg-plan-promote] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >> "$DEBUG_LOG" 2>/dev/null || true
}

# True (0) when the file $1 holds the plan text $2: the whole file, or what follows this hook's own two-line header.
_same_plan() {
    local f="$1" want="$2" body
    body=$(cat "$f" 2>/dev/null) || return 1
    [[ "$body" == "$want" ]] && return 0
    body=$(tail -n +3 "$f" 2>/dev/null) || return 1
    [[ "$body" == "$want" ]]
}

# Print the declared `- Plan-slug:` of the plan text (or file) $1 when it is a safe filename stem, else nothing. The
# slug is read by the shared reader (lib/promote-next.sh), the same one borg-assimilate and the manifest use, and a
# trailing .md is stripped once, as `borg start` does, so a declared `foo.md` names the file foo.md, not foo.md.md.
# A slug becomes a filename: anything that could leave docs/plans/directives/ is refused.
_declared_slug() {
    local src="$1" text="${2:-}" tmp slug=""
    declare -F _borg_plan_declared_slug >/dev/null || return 0
    if [[ -n "$text" ]]; then
        tmp=$(mktemp 2>/dev/null) || return 0
        printf '%s\n' "$text" > "$tmp" 2>/dev/null || true
        src="$tmp"
    fi
    slug=$(_borg_plan_declared_slug "$src" 2>/dev/null) || slug=""
    [[ -n "$text" ]] && rm -f "$src"
    slug="${slug%.md}"
    if [[ -n "$slug" && "$slug" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then printf '%s' "$slug"; fi
}

# True (0) when the directive file $1 holds the plan $2 under the stem $3: the slug itself, or one of its -HHMMSS
# variants with any run of collision `x` suffixes (what _promote_plan writes), never another directive whose name merely
# starts with the slug (2026-11-30-auth-rework.md for 2026-11-30-auth).
_is_variant_of() {
    local name="${1##*/}" slug="$2" rest
    name="${name%.md}"
    [[ "$name" == "$slug" ]] && return 0
    [[ "$name" == "${slug}-"* ]] || return 1
    rest="${name#"${slug}"-}"
    [[ "$rest" =~ ^[0-9]{6}x*$ ]]
}

# Promote PLAN_TEXT (argument 2) for the repository at argument 1: write the directive docs/plans/directives/<slug>.md,
# then `borg start <slug>` links PROJECT_PLAN.md to it and excludes the link through the shared info/exclude (#538).
# Argument 3 is the plan's declared slug ("" when it declares none), computed once per hook run by the caller.
# PROJECT_PLAN.md is never tracked, so editing the plan edits the directive, which is what gets merged and archived.
# Sets PLAN_DIRECTIVE to the directive's repository-relative path once one is on disk. Returns 0 when the directive is
# written (or already there) and PROJECT_PLAN.md is linked; 1 when no directive was written (a debug line says why);
# 2 when the directive is on disk but not linked (borg missing from PATH, or `borg start` failed).
_promote_plan() {
    local root="$1" text="$2" slug="$3" rel declared=0
    PLAN_NOTE=""
    # Only a plan that declares no slug gets the dated fallback.
    if [[ -n "$slug" ]]; then
        declared=1
    else
        slug="$(date -u +%Y-%m-%d)-session-plan"
    fi
    rel="docs/plans/directives/${slug}.md"
    # Idempotence: a directive that already holds this exact plan (an earlier promotion whose link step failed, so
    # gate 4 stayed open) is reused, never duplicated: the slug's own file first, then its -HHMMSS variants. So at most
    # one variant exists per approved plan, however many edits follow a failed link.
    local reuse="" f
    for f in "${root}/${rel}" "${root}/docs/plans/directives/${slug}"*.md; do
        [[ -f "$f" ]] || continue
        if _is_variant_of "$f" "$slug" && _same_plan "$f" "$text"; then
            reuse="$f"
            break
        fi
    done
    if [[ -n "$reuse" ]]; then
        rel="docs/plans/directives/${reuse##*/}"
        [[ "$declared" -eq 1 ]] && PLAN_NOTE="${rel} already holds the approved plan; PROJECT_PLAN.md links to it"
        _debug "directive ${rel} holds this plan already; linking it"
    else
        # The approved text is never dropped and an existing file is never overwritten: a declared slug that names a
        # DIFFERENT existing directive (an older plan, or one the agent wrote) keeps that file, and the approved plan is
        # written under a non-colliding name and linked, so the approved plan is the in-flight one.
        if [[ -e "${root}/${rel}" ]]; then
            local taken="$rel"
            rel="docs/plans/directives/${slug}-$(date -u +%H%M%S).md"
            while [[ -e "${root}/${rel}" ]]; do rel="${rel%.md}x.md"; done
            PLAN_NOTE="${taken} already exists with other text and is kept; the approved plan is written to ${rel}"
        fi
        mkdir -p "${root}/docs/plans/directives" 2>/dev/null \
            || { _debug "failed to create ${root}/docs/plans/directives"; return 1; }
        {
            printf '<!-- auto-promoted from session plan by borg-plan-promote.sh at %s -->\n\n' \
                "$(date -u +"%Y-%m-%dT%H:%M:%SZ")"
            printf '%s\n' "$text"
        } > "${root}/${rel}" 2>/dev/null || { _debug "failed to write ${root}/${rel}"; return 1; }
    fi
    # The one link creator is `borg start` (the relative link and the info/exclude line): this hook keeps no copy.
    # Without borg on PATH the directive stays, the plan is not linked, and the hook fails open.
    # Return 2 means "directive on disk, not linked" (PLAN_DIRECTIVE is set); 1 means no directive was written.
    PLAN_DIRECTIVE="$rel"
    if ! command -v borg >/dev/null 2>&1; then
        _debug "borg not on PATH; ${rel} written but PROJECT_PLAN.md not linked"
        return 2
    fi
    local stem="${rel##*/}"
    (cd "$root" && borg start "${stem%.md}") >/dev/null 2>&1 \
        || { _debug "borg start ${stem%.md} failed in ${root}"; return 2; }
    return 0
}

# True (0) when the existing directive file $1 is the approved plan $2's own, so an Edit to it is the skill finishing
# the plan it just Wrote and must not promote a second copy. A plan that declares a slug $3 is recognised by that slug
# (as the file name or the file's own `- Plan-slug:`) or by its text. A plan that declares none is recognised by its
# text ALONE: there is no other signal that a generic title or a session's first Write cannot fake, so if /borg-plan
# wrote different text into its directive (a filled template), that Edit is not recognised and promotion writes and
# links a dated *-session-plan.md copy, a second file beside the skill's. Accepted limit (a duplicate beats linking an
# unrelated directive); the user removes the extra file.
_is_own_directive() {
    local file="$1" text="$2" want="$3" stem="${1##*/}"
    stem="${stem%.md}"
    _same_plan "$file" "$text" && return 0
    [[ -n "$want" ]] || return 1
    [[ "$stem" == "$want" || "$(_declared_slug "$file")" == "$want" ]]
}

# Print $2 (a tool-call path, absolute or relative to $1) as an absolute path with . and .. collapsed and NO symlink
# resolved: the path the caller named. The ~/.claude skip tests it as well as the physical path, because a skill
# symlinked into a repository resolves physically to a repository path and must still skip.
_lexical_path() {
    local cwd="$1" p="$2" rest seg out=""
    case "$p" in /*) ;; *) p="${cwd}/${p}" ;; esac
    rest="$p"
    while [[ -n "$rest" ]]; do
        seg="${rest%%/*}"
        if [[ "$rest" == */* ]]; then rest="${rest#*/}"; else rest=""; fi
        case "$seg" in
            ""|.) ;;
            ..) out="${out%/*}" ;;
            *) out="${out}/${seg}" ;;
        esac
    done
    printf '%s' "${out:-/}"
}

# Print $2 (a tool-call path, absolute or relative to $1) as an absolute path with . and .. collapsed and its existing
# ancestor directory resolved physically (macOS /var -> /private/var), the way the resolver sees the repository.
# The path itself may not exist yet (the call is about to write it), so only the deepest existing directory is resolved.
_abs_path() {
    local out tail="" dir
    out=$(_lexical_path "$1" "$2")
    dir="$out"
    while [[ ! -d "$dir" && "$dir" != / ]]; do
        tail="/${dir##*/}${tail}"
        dir="${dir%/*}"
        [[ -z "$dir" ]] && dir=/
    done
    dir=$(cd "$dir" 2>/dev/null && pwd -P) || { printf '%s' "$out"; return 0; }
    [[ "$dir" == / ]] && dir=""
    printf '%s' "${dir}${tail}"
}

# The ~/.claude and config-dir prefixes, each spelled as given AND resolved physically, so a symlinked HOME skips
# whichever spelling a path arrives in. Computed once per Edit/Write hook run (two subshells, at Gate 2), not once per
# candidate path.
_xdg_dir="" _home_phys="" _xdg_phys=""
_init_global_prefixes() {
    _xdg_dir="${XDG_CONFIG_HOME:-$HOME/.config}"
    _home_phys=$(cd "$HOME" 2>/dev/null && pwd -P) || _home_phys="$HOME"
    _xdg_phys=$(cd "$_xdg_dir" 2>/dev/null && pwd -P) || _xdg_phys="$_xdg_dir"
}

# True (0) when $1 sits under ~/.claude/ or the config dir.
_is_global_config_path() {
    case "$1" in
        "${HOME}/.claude/"*|"${_home_phys}/.claude/"*) return 0 ;;
        "${_xdg_dir}/"*|"${_xdg_phys}/"*) return 0 ;;
    esac
    return 1
}

INPUT=$(cat /dev/stdin 2>/dev/null || true)
[[ -z "$INPUT" ]] && exit 0

command -v jq >/dev/null 2>&1 || exit 0

TOOL_NAME=$(printf '%s' "$INPUT" | jq -r '.tool_name // ""' 2>/dev/null || true)
SESSION_ID=$(printf '%s' "$INPUT" | jq -r '.session_id // ""' 2>/dev/null || true)
CWD=$(printf '%s' "$INPUT" | jq -r '.cwd // ""' 2>/dev/null || true)

[[ -z "$CWD" || -z "$SESSION_ID" ]] && exit 0

# ── Gate 1: repository-mode only ─────────────────────────────────────────────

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

declare -F _borg_session_mode >/dev/null || exit 0

# shellcheck shell=bash  # lint as bash: both bash (tests) and zsh (borg.zsh) source this file
# lib/promote-next.sh — chained auto-promotion candidate-scan and next-slug logic backing
# skills/borg-assimilate Step 4c ("Chained Auto-Promotion").
#
# Reuses Step 0.75's own scan idiom (grep directives/*.md for a `*Parent plan:*` line) run
# after archival instead of before it. Provides:
#   _borg_promote_next_candidates <directives_dir> [root]
#   _borg_promote_next_pointer <shipped_plan_file>
#   _borg_plan_unlink_shipped <root> <slug>                -- the final Step 4b removal, main checkout included
#   _borg_promote_next_decide <directives_dir> [shipped_plan_file] [root]
#   _borg_plan_declared_slug <plan_file>                   -- Step 0.75
#   _borg_child_directives <directives_dir> <slug>         -- Step 0.75

# The physical path of the in-flight directive for the repository root that owns <dir>, or nothing. The ONE
# resolver is lib/plan-resolve.sh (_borg_plan_inflight); this only finds it. The hook inlines plan-resolve.sh
# (build-plugin.sh inlines it); `borg plan next` (borg.zsh) sources both libs, so a skill never does. Not loaded means
# nothing to exclude, which is the pre-#551 behaviour. No installed-copy
# fallback here: this file is inlined into hooks, and a built hook must carry no lib-resolution lines.
# Args: <directives_dir> [root]. The root defaults to the repository root when <dir> ends in docs/plans/directives.
_borg_promote_inflight() {
    local dir="${1%/}" root="${2:-}"
    if [ -z "$root" ]; then
        case "$dir" in
            docs/plans/directives) root="." ;;
            */docs/plans/directives) root="${dir%/docs/plans/directives}" ;;
            *) return 0 ;;
        esac
    fi
    type _borg_plan_inflight >/dev/null 2>&1 || return 0
    _borg_plan_inflight "$root"
}

# List top-level directive candidate slugs in a directory: every `<dir>/*.md` file with no
# line matching `^\*Parent plan:`, except the in-flight directive PROJECT_PLAN.md links to. After archival nothing from
# the shipped plan is left in directives/, so the exclusion only matters when this runs with the link still in flight
# (the directive would be promoted onto itself). Prints one slug (basename, no `.md`) per line. Silent
# no-op (prints nothing) when the directory doesn't exist or has no candidates.
# Args: <directives_dir> [root]
_borg_promote_next_candidates() {
    local dir="$1" f slug inflight
    [ -d "$dir" ] || return 0
    inflight=$(_borg_promote_inflight "$dir" "${2:-}")
    # `find`, not a bare `"$dir"/*.md` glob: under zsh NOMATCH a directory with no .md file is a fatal "no matches
    # found". -H descends when the directory itself is a symlink; hidden files (.x.md, macOS ._x.md) and README.md are
    # not directives.
    find -H "$dir" -maxdepth 1 -name '[!.]*.md' ! -name README.md | LC_ALL=C sort | while IFS= read -r f; do
        [ -f "$f" ] || continue
        grep -q '^\*Parent plan:' "$f" && continue
        [ -n "$inflight" ] && [ "$(_borg_phys_path "$f")" = "$inflight" ] && continue
        slug="${f##*/}"
        slug="${slug%.md}"
        printf '%s\n' "$slug"
    done
}

# Extract the `*Next: <slug>*` pointer from a shipped-plan file, if present.
# Args: <shipped_plan_file>
# Prints the pointed-to slug, or nothing if the file/line is absent.
_borg_promote_next_pointer() {
    local file="$1"
    [ -f "$file" ] || return 0
    grep -m1 '^\*Next: ' "$file" | sed -E 's/^\*Next: ([A-Za-z0-9._-]+)\*.*/\1/'
}

# Remove the PROJECT_PLAN.md link of a shipped plan: the one in <root>, and the one in the MAIN checkout when <root> is
# a linked worktree (found through the git common dir). Assimilate runs in whichever checkout the PR branch is in, and a
# drone worktree's link and the main checkout's link are separate files, so removing only the local one leaves the main
# checkout's link dangling once it pulls the merge. A link is removed ONLY when it names the shipped slug under
# docs/plans/directives/ or docs/plans/assimilated/, so the next plan's link (Step 4c's `borg start`) is never touched.
# Args: <root> <slug>   Prints one `removed <link>` line per link removed. Returns 2 on a missing argument.
_borg_plan_unlink_shipped() {
    local root="${1%/}" slug="${2:-}" common main="" root_phys d link target
    [ -n "$root" ] && [ -n "$slug" ] || return 2
    common=$(git -C "$root" rev-parse --git-common-dir 2>/dev/null) || common=""
    if [ -n "$common" ]; then
        case "$common" in /*) ;; *) common="$root/$common" ;; esac
        main=$(cd -P "$common/.." 2>/dev/null && pwd -P) || main=""
    fi
    root_phys=$(cd -P "$root" 2>/dev/null && pwd -P) || root_phys="$root"
    [ "$main" = "$root_phys" ] && main=""
    for d in "$root" "$main"; do
        [ -n "$d" ] || continue
        link="$d/PROJECT_PLAN.md"
        [ -L "$link" ] || continue
        target=$(readlink "$link" 2>/dev/null || true)
        case "$target" in
            docs/plans/directives/"$slug".md | */docs/plans/directives/"$slug".md | \
                docs/plans/assimilated/"$slug".md | */docs/plans/assimilated/"$slug".md)
                rm -f "$link" && printf 'removed %s\n' "$link"
                ;;
        esac
    done
    return 0
}

# Decide the Step 4c outcome.
# Args: <directives_dir> [shipped_plan_file] [root]
# Prints exactly one line to stdout:
#   AUTO <slug>   — a resolved *Next:* pointer, or exactly one top-level candidate
#   ASK <n>       — two or more candidates and no resolved *Next:* signal (n = candidate count)
#   NOOP          — zero candidates and no resolved *Next:* signal
#
# A `*Next:*` pointer to a nonexistent slug is ignored (falls through to the count branch)
# rather than treated as a resolved signal — it does not crash.
_borg_promote_next_decide() {
    local dir="$1" shipped="${2:-}" root="${3:-}"
    local candidates pointer count inflight

    candidates=$(_borg_promote_next_candidates "$dir" "$root")
    inflight=$(_borg_promote_inflight "$dir" "$root")

    pointer=""
    if [ -n "$shipped" ]; then
        pointer=$(_borg_promote_next_pointer "$shipped")
    fi

    # A pointer at the in-flight directive would promote it onto itself: ignore it like a dangling one.
    if [ -n "$pointer" ] && [ -n "$inflight" ] && [ -f "$dir/$pointer.md" ] &&
        [ "$(_borg_phys_path "$dir/$pointer.md")" = "$inflight" ]; then
        pointer=""
    fi

    if [ -n "$pointer" ] && [ -f "$dir/$pointer.md" ]; then
        printf 'AUTO %s\n' "$pointer"
        return 0
    fi

    count=0
    if [ -n "$candidates" ]; then
        count=$(printf '%s\n' "$candidates" | grep -c .)
    fi

    if [ "$count" -eq 0 ]; then
        printf 'NOOP\n'
    elif [ "$count" -eq 1 ]; then
        printf 'AUTO %s\n' "$candidates"
    else
        printf 'ASK %s\n' "$count"
    fi
}

# ── Step 0.75: un-resolved child directives ──────────────────────────────────────────────────────
#
# WHY THIS IS CODE AND NOT FOUR LINES OF PROMPT. Step 0.75 is the gate that blocks shipping a plan
# while a directive parented to it is still open, and it lived only in skills/borg-assimilate as an
# instruction to COMPUTE the parent-plan slug from the plan's own Objective prose. No computation can
# produce it: the archived filename is a hand-written condensation. Measured 2026-09-15 on this
# repository, the computed form ran 268 characters and the real slug is
# `2026-08-24-one-front-door-link-derived-fact-surface`; the plan title does not yield it either,
# because the real slug drops `borg` and `as-the`. So the gate searched for a string nothing carried,
# found nothing, and was specified to "proceed to Step 1 without comment" -- while NINE directives
# named the plan. A gate that passes by measuring the wrong thing is worse than no gate: it certifies.
#
# The fix is a DECLARED slug: PROJECT_PLAN.md's `- Plan-slug:` annotation (AC5.9 of
# docs/plans/directives/2026-09-12-ac5-lifecycle-skills-author-manifests.md, Ruling 1), written by
# exactly one writer -- `/borg-plan` at `02-output` -- and read by everyone else.

# The plan's DECLARED slug, read from its `- Plan-slug:` annotation. Never derived.
# Args: <plan_file>
# Prints the slug on stdout and returns 0; prints nothing and returns 1 when the annotation is
# absent, empty, or unreadable.
#
# READ, NEVER COMPUTED, and the failure is LOUD. An archived filename is a condensation of an
# objective and there is no function from prose to condensation, so the only correct source is the
# plan declaring its own slug. When it has not, this returns non-zero rather than guessing, because
# the guess is what produced a silently passing gate. Callers must treat rc 1 as "cannot check", not
# as "nothing to find", and must name `- Plan-slug:` in the refusal so the reader knows what to add.
#
# `borg_core.manifest.cli resolve` is specified to read the SAME annotation (AC5.9) and does not
# exist yet. When it lands, the two readers must accept the same forms -- the backtick-wrapped value
# below is the form `/borg-plan` writes, and bare is accepted too. Two readers of one annotation is
# the divergence AC7 exists to end; if they drift, converge them rather than widening either.
_borg_plan_declared_slug() {
    local plan="$1" line
    [ -f "$plan" ] || return 1
    # `|| return 1` is a `set -e` SHIELD, not duplication of the `-n` check below: under `set -e`
    # a command substitution that exits non-zero aborts the whole shell at the assignment, so
    # without it a plan with no annotation kills the caller instead of returning 1.
    # Measured: `bash -c 'set -e; l=$(grep -m1 zzz /dev/null); echo reached'` never reaches.
    line=$(grep -m1 '^- Plan-slug:' "$plan" 2>/dev/null) || return 1
    line="${line#- Plan-slug:}"
    # Trim, then unwrap the backticks `/borg-plan` writes, then trim what they hid.
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    line="${line#\`}"
    line="${line%\`}"
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    [ -n "$line" ] || return 1
    printf '%s\n' "$line"
}

# Directives still parented to <slug>, one path per line.
# Args: <directives_dir> <slug>
# Returns 0 with zero or more lines; returns 2 (and prints nothing) when <slug> is empty.
#
# AN EMPTY SLUG IS rc 2, NOT ZERO MATCHES. Those two outcomes are indistinguishable on stdout and
# mean opposite things -- "this plan has no open children" versus "I could not tell". Conflating them
# is the whole defect above, so the arity check comes first and is not a courtesy.
#
# Only `docs/plans/directives/` is scanned; assimilated/ and severed/ are resolved by definition.
# The match is anchored on the slug alone, never a path, mirroring the convention in
# docs/plans/directives/README.md.
_borg_child_directives() {
    local dir="$1" slug="$2" f
    [ -n "$slug" ] || return 2
    # Load-bearing under ZSH, where the bats suite cannot show it: zsh NOMATCH makes an unmatched
    # `"$dir"/*.md` a FATAL error, so deleting this line turns a missing directory into
    # `no matches found` (and, under `set -e`, an abort) -- while every bash case stays green,
    # because bash leaves the literal and the `-f` test below rejects it. Step 0.75 sources this
    # file from an interactive shell, so the zsh path is real. Pinned by the `zsh` bats case.
    [ -d "$dir" ] || return 0
    # `find`, NOT a bare glob, and NOT one grep per file. Two reasons, both measured.
    #
    # (1) zsh NOMATCH. A `for f in "$dir"/*.md` loop dies with `no matches found` on a directory
    # that EXISTS but holds no `.md` -- the `-d` guard above only covers a MISSING directory, so the
    # empty-but-present case is fatal under `set -e`. borg_core/recon/CLAUDE.md names this idiom: quoted `find`,
    # never bare globs.
    #
    # (2) One grep, not one per file. A per-file loop forks a grep per directive -- 33 processes on
    # this repository today, growing with the backlog, on every /borg-assimilate run.
    #
    # `|| true` because grep exits 1 when nothing matches and `find -exec +` propagates it, while
    # "no children" is a legitimate rc-0 answer rather than an error.
    #
    # (3) `-xF`, NOT a regex, and this one shipped as a defect. The slug was interpolated into a
    # grep REGEX, so a metacharacter in it changed the match: `a.b` also matched `aXb` (a false
    # child), and `a[b` is an INVALID regex, which makes grep fail, drops the file, and returns
    # rc 0 with ZERO children -- "safe to ship" while a child exists. That is the certify-instead-
    # of-gate defect this whole function was written to end, re-entering through the pattern
    # instead of the slug. `-F` makes the slug literal; `-x` anchors both ends, which is stricter
    # than the old leading `^` (that also matched trailing content after the closing `*`).
    # Verified on this repository: the count is unchanged at nine, so `-x` rejects nothing real.
    find -H "$dir" -maxdepth 1 -type f -name '*.md' \
        -exec grep -lxF -e "*Parent plan: ${slug}*" {} + 2>/dev/null || true
    return 0
}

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
declare -F _borg_plan_resolve >/dev/null || exit 0

# True (0) when a plan exists for the worktree at $1: what the shared resolver finds (a live link or file; a link into
# docs/plans/assimilated/ is a finished plan, and a dangling link is no plan, #538), or the legacy docs/plans/ file.
_has_plan() {
    local plan
    plan=$(_borg_plan_resolve "$1" || true)
    [[ ( -n "$plan" && -e "$plan" ) || -f "${1}/docs/plans/PROJECT_PLAN.md" ]]
}

MODE=$(_borg_session_mode "$CWD")
[[ "$MODE" == "orchestrator" ]] && exit 0

# ── Cortex branch: PostToolUse ExitPlanMode carries the plan in tool_input.plan ───────────────────────────────
# Accept both tool-name spellings (Cortex payloads say ExitPlanMode; its own tool is exit_plan_mode).

HOOK_EVENT=$(printf '%s' "$INPUT" | jq -r '.hook_event_name // ""' 2>/dev/null || true)
if [[ "$HOOK_EVENT" == "PostToolUse" ]]; then
    case "$TOOL_NAME" in
        ExitPlanMode|exit_plan_mode) ;;
        *) exit 0 ;;
    esac

    # Promote only when the user accepted: a rejected or "keep planning" exit has different response text.
    _resp=$(printf '%s' "$INPUT" | jq -r '.tool_response | tostring' 2>/dev/null || true)
    case "$_resp" in
        *"Plan mode has ended"*) ;;
        *) exit 0 ;;
    esac

    PLAN_TEXT=$(printf '%s' "$INPUT" | jq -r '.tool_input.plan // ""' 2>/dev/null || true)
    [[ -z "$PLAN_TEXT" ]] && exit 0

    # Gate 3: cwd must be a git repo.
    REPO_ROOT=$(git -C "$CWD" rev-parse --show-toplevel 2>/dev/null || true)
    [[ -z "$REPO_ROOT" ]] && exit 0

    # Gate 4: no existing PROJECT_PLAN.md at the root (a file or a live link: a dangling link is no plan, #538) or at
    # the legacy docs/plans/ spot.
    if _has_plan "$REPO_ROOT"; then
        exit 0
    fi

    # Return 2 (written, not linked) still syncs the team plan below; only a failed directive write skips it.
    _rc=0
    _promote_plan "$REPO_ROOT" "$PLAN_TEXT" "$(_declared_slug "" "$PLAN_TEXT")" || _rc=$?
    [[ "$_rc" -eq 1 ]] && exit 0
    _debug "cortex: promoted plan to $PLAN_DIRECTIVE (rc=$_rc)"

    # Team mode: workers implement from .cortex/plans/plan-<task-id>.md (hyphen), which keeps Cortex's native plan.
    # The response names it after "Plan saved to" in backticks. Only a plan-*.md under <repo>/.cortex/plans/ is
    # touched; the plan_<timestamp>.md files (underscore) are Cortex's own and are left alone.
    # shellcheck disable=SC2016  # backticks and <date> in the text are literal, not expansions
    _team=$(printf '%s' "$_resp" | sed -n 's/.*Plan saved to `\([^`]*\)`.*/\1/p' | head -1)
    _team_dir="${_team%/*}"
    _team_base="${_team##*/}"
    case "$_team_base" in
        plan-*.md)
            case "$_team_dir" in
                *..*) _debug "cortex: team plan path has .., skipped" ;;
                "${REPO_ROOT}/.cortex/plans"|"${CWD}/.cortex/plans")
                    if [[ -d "$_team_dir" ]]; then
                        printf '%s\n' "$PLAN_TEXT" > "$_team" 2>/dev/null \
                            && _debug "cortex: synced team plan $_team_base" \
                            || _debug "cortex: failed to write team plan $_team_base"
                    fi
                    ;;
                *) _debug "cortex: team plan outside .cortex/plans, skipped" ;;
            esac
            ;;
    esac
    exit 0
fi

# ── Gate 2: edit target inside repo working tree ──────────────────────────────

_target_path=""
case "$TOOL_NAME" in
    # Claude Code names its tools Edit/Write; Cortex Code CLI names them in lowercase (edit/write).
    Edit|Write|edit|write)
        _target_path=$(printf '%s' "$INPUT" | jq -r '.tool_input.file_path // ""' 2>/dev/null || true)
        ;;
    NotebookEdit)
        _target_path=$(printf '%s' "$INPUT" | jq -r '.tool_input.notebook_path // ""' 2>/dev/null || true)
        ;;
    *)
        exit 0
        ;;
esac

[[ -z "$_target_path" ]] && exit 0

# Cortex, and Claude's Edit in some cases, send a path relative to the payload cwd: resolve it before any match below.
_raw_target_path="$_target_path"
_lexical_target_path=$(_lexical_path "$CWD" "$_target_path")
_target_path=$(_abs_path "$CWD" "$_target_path")

# Skip edits targeting .claude/ dirs or global config (outside repository). Tested BEFORE the physical resolution
# decides anything: ~/.claude/skills/foo/SKILL.md is a symlink into a repository, so its physical path is a repository
# path. The raw path, the cwd-absolute path and the physical path are each tested.
_init_global_prefixes
for _candidate in "$_raw_target_path" "$_lexical_target_path" "$_target_path"; do
    _is_global_config_path "$_candidate" && exit 0
done

# A call that itself writes a directive (/borg-plan's output step) is the creator: promoting here would make this hook
# create the very file the call is about to Write, so the call would fail and the plan would link the wrong file.
# Only a directive that does not exist yet is a creation: an edit to an existing one is ordinary work.
# An existing directive is ordinary work, unless it is the approved plan's own file (checked once the plan is known).
_target_is_directive=0
case "$_target_path" in
    */docs/plans/directives/*.md)
        [[ -e "$_target_path" ]] || exit 0
        _target_is_directive=1
        ;;
esac

# ── Gate 3: cwd must be a git repo ───────────────────────────────────────────

REPO_ROOT=$(git -C "$CWD" rev-parse --show-toplevel 2>/dev/null || true)
[[ -z "$REPO_ROOT" ]] && exit 0

# Normalize REPO_ROOT through realpath (resolves macOS /var → /private/var symlinks and
# other symlink chains). The CWD directory always exists so realpath can resolve it fully.
# We don't normalize the target path because it may not exist yet (about to be written).
# Instead we check if the target starts with CWD (raw) or REPO_ROOT (raw or resolved).
if command -v realpath >/dev/null 2>&1; then
    REPO_ROOT=$(realpath "$REPO_ROOT" 2>/dev/null || printf '%s' "$REPO_ROOT")
    _norm_cwd=$(realpath "$CWD" 2>/dev/null || printf '%s' "$CWD")
else
    _norm_cwd="$CWD"
fi

# Target must be under the repo root (matched against normalized OR raw CWD prefix to
# handle macOS symlink differences between what the hook input reports vs git's view).
_target_in_repo=0
case "$_target_path" in
    "${REPO_ROOT}/"*|"${REPO_ROOT}") _target_in_repo=1 ;;
    "${_norm_cwd}/"*|"${_norm_cwd}") _target_in_repo=1 ;;
    "${CWD}/"*|"${CWD}") _target_in_repo=1 ;;
esac
[[ "$_target_in_repo" -eq 0 ]] && exit 0

# ── Gate 4: no existing PROJECT_PLAN.md ──────────────────────────────────────

if _has_plan "$REPO_ROOT"; then
    exit 0
fi

# ── Gate 5: find ExitPlanMode since last real user turn in session JSONL ─────

# Construct session JSONL path: encode CWD by replacing all / with -
_encoded_cwd="${CWD//\//-}"
JSONL_PATH="${HOME}/.claude/projects/${_encoded_cwd}/${SESSION_ID}.jsonl"

if [[ ! -f "$JSONL_PATH" ]]; then
    _debug "JSONL not found at $JSONL_PATH — skipping"
    exit 0
fi

# Use python3 (always available on macOS) to parse JSONL safely.
# We scan from the END of the file, working backward:
#   - First ExitPlanMode we encounter is our candidate.
#   - If we hit a non-meta user message before finding ExitPlanMode, stop
#     (plan was from a prior turn — don't re-promote).
#
# The python script is written as a here-string to a temp variable and run via
# python3 -c to avoid bash heredoc-inside-$() parsing issues with || operators.
_py_script='
import sys, json
path = sys.argv[1]
try:
    fh = open(path)
    lines = fh.readlines()
    fh.close()
except Exception:
    sys.exit(0)
plan = None
for line in reversed(lines):
    line = line.strip()
    if not line:
        continue
    try:
        obj = json.loads(line)
    except Exception:
        continue
    t = obj.get("type", "")
    if t == "user" and not obj.get("isMeta", False):
        break
    if t == "assistant":
        content = obj.get("message", {}).get("content", [])
        for item in content:
            if isinstance(item, dict) and item.get("name") == "ExitPlanMode":
                plan = item.get("input", {}).get("plan", "")
                break
        if plan is not None:
            break
if plan:
    sys.stdout.write(plan)
'

PLAN_TEXT=""
if command -v python3 >/dev/null 2>&1; then
    PLAN_TEXT=$(python3 -c "$_py_script" "$JSONL_PATH" 2>/dev/null) || PLAN_TEXT=""
fi

[[ -z "$PLAN_TEXT" ]] && exit 0

# /borg-plan Writes the approved plan's directive (skipped above: the file was new) and then Edits it. That Edit targets
# the plan's own file, which `borg start` links, so promoting here would write a second copy that fights the skill's
# link. See _is_own_directive for what makes a file the plan's own. An Edit to any other directive is ordinary work and
# still promotes.
PLAN_SLUG=$(_declared_slug "" "$PLAN_TEXT")
if [[ "$_target_is_directive" -eq 1 ]] && _is_own_directive "$_target_path" "$PLAN_TEXT" "$PLAN_SLUG"; then
    _debug "edit targets the approved plan's own directive ${_target_path}; not promoting a copy"
    exit 0
fi

# ── Promote the plan: directive under docs/plans/directives/, PROJECT_PLAN.md linked to it ────────

_rc=0
_promote_plan "$REPO_ROOT" "$PLAN_TEXT" "$PLAN_SLUG" || _rc=$?
[[ "$_rc" -eq 1 ]] && exit 0

# PreToolUse stderr on exit 0 goes to the debug log only (https://code.claude.com/docs/en/hooks,
# "Exit code 0"). `systemMessage` is a universal JSON field shown to the user; deliberately NO
# permissionDecision, so tool flow is untouched. Plain text, one object, and always one when a directive was written:
# a written-but-unlinked directive (rc 2) names the remedy, and a collision names the file kept and the file written.
_stem="${PLAN_DIRECTIVE##*/}"
if [[ "$_rc" -eq 2 ]]; then
    _msg="▸ borg: auto-promoted in-session plan to ${PLAN_DIRECTIVE} but PROJECT_PLAN.md is not linked;"
    _msg="${_msg} run: borg start ${_stem%.md}"
else
    _msg="▸ borg: auto-promoted in-session plan to ${PLAN_DIRECTIVE} (PROJECT_PLAN.md links to it)"
fi
[[ -n "${PLAN_NOTE:-}" ]] && _msg="${_msg}. Note: ${PLAN_NOTE}"
jq -n --arg msg "$_msg" '{systemMessage: $msg}' 2>/dev/null || true

exit 0
