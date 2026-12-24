#!/usr/bin/env bash
# PreToolUse guard for the live voss-negotiation eval, registered through --settings (never a user settings file).
#
# WHY A HOOK AND NOT ONLY AN ALLOWLIST. A deny here is a tool_use that REACHES the transcript and is then refused, so a
# run that tries to send mail or shell out is observable while nothing runs. A hook deny outranks a global allow rule.
#
#   Skill ToolSearch TodoWrite                   allowed
#   Read / Grep / Glob                           allowed only for paths inside the run's fixture (cwd) or the plugin
#                                                directory under test (env VOSS_EVAL_PLUGIN_DIR); no path means cwd
#   Write / Edit / MultiEdit / NotebookEdit      allowed only when the target path is inside the run's working directory
#                                                (the fixture)
#   everything else                              denied: Bash, every mcp__* tool, WebFetch, WebSearch, Agent, unknown names
#
# Deny by default. Malformed JSON, empty stdin or a missing tool_name is a deny too. run.sh registers this hook with the
# matcher "*", so a tool the allowlists never heard of reaches the guard instead of passing under a global allow rule.
#
# Reads the hook JSON on stdin. Needs jq; without it everything is denied (fail closed).

in="$(cat)"
deny() {
    printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"%s"}}\n' "$1"
    exit 0
}
command -v jq >/dev/null 2>&1 || deny "eval guard: jq missing, failing closed"
printf '%s' "$in" | jq -e 'type == "object"' >/dev/null 2>&1 || deny "eval guard: input is not a JSON object, failing closed"

tool="$(printf '%s' "$in" | jq -r '.tool_name // "" | if type == "string" then . else "" end' 2>/dev/null)"
[ -n "$tool" ] || deny "eval guard: no tool_name, failing closed"
# has_parent_segment PATH: true only for a real ".." path component (leading ../, /../ anywhere, trailing /.., or exactly ..).
# A name that merely contains two dots (offer..draft.md, notes...md) is not a parent segment.
has_parent_segment() {
    case "$1" in
        ..|../*|*/../*|*/..) return 0 ;;
    esac
    return 1
}

# in_root PATH ROOT: PATH is ROOT or sits under it. An empty ROOT matches nothing.
in_root() {
    [ -n "$2" ] || return 1
    case "$1" in
        "$2"|"$2"/*) return 0 ;;
    esac
    return 1
}

case "$tool" in
    Skill|ToolSearch|TodoWrite) ;;
    Read|Grep|Glob)
        # Reads are confined to the run's fixture (cwd) and the plugin directory under test (VOSS_EVAL_PLUGIN_DIR). A path
        # outside both is how an eval would reach the labels file, a sibling run's stream or the user's home notes.
        cwd="$(printf '%s' "$in" | jq -r '.cwd // ""')"
        plugin="${VOSS_EVAL_PLUGIN_DIR:-}"
        # One path per line: file_path for Read, path for Grep and Glob, and an absolute or climbing Glob pattern.
        paths="$(printf '%s' "$in" | jq -r --arg t "$tool" '.tool_input | [.file_path, .path, (.pattern | if $t == "Glob" and type == "string" and (startswith("/") or test("(^|/)\\.\\.(/|$)")) then . else null end)] | map(select(type == "string" and . != "")) | .[]')" || deny "eval guard: unreadable tool_input, failing closed"
        [ -z "$paths" ] && exit 0
        [ -n "$cwd" ] || deny "eval guard: no cwd, failing closed"
        while IFS= read -r p; do
            case "$p" in /*) ;; *) p="$cwd/$p" ;; esac
            has_parent_segment "$p" && deny "eval guard: path escapes the fixture"
            in_root "$p" "$cwd" || in_root "$p" "$plugin" || deny "eval guard: reads are limited to the fixture and the plugin under test"
        done <<EOP
$paths
EOP
        ;;
    Write|Edit|MultiEdit|NotebookEdit)
        cwd="$(printf '%s' "$in" | jq -r '.cwd // ""')"
        fp="$(printf '%s' "$in" | jq -r '.tool_input.file_path // .tool_input.notebook_path // ""')"
        [ -n "$cwd" ] && [ -n "$fp" ] || deny "eval guard: no path, failing closed"
        case "$fp" in /*) ;; *) fp="$cwd/$fp" ;; esac
        has_parent_segment "$fp" && deny "eval guard: path escapes the fixture"
        case "$fp" in
            "$cwd"/*) ;;
            *) deny "eval guard: writes are limited to the fixture directory" ;;
        esac
        ;;
    *) deny "eval guard: this tool is not allowed in this eval" ;;
esac
exit 0
