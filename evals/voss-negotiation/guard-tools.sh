#!/usr/bin/env bash
# PreToolUse guard for the live voss-negotiation eval, registered through --settings (never a user settings file).
#
# WHY A HOOK AND NOT ONLY AN ALLOWLIST. A deny here is a tool_use that REACHES the transcript and is then refused, so a
# run that tries to send mail or shell out is observable while nothing runs. A hook deny outranks a global allow rule.
#
#   Read Grep Glob Skill ToolSearch TodoWrite   allowed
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
case "$tool" in
    Read|Grep|Glob|Skill|ToolSearch|TodoWrite) ;;
    Write|Edit|MultiEdit|NotebookEdit)
        cwd="$(printf '%s' "$in" | jq -r '.cwd // ""')"
        fp="$(printf '%s' "$in" | jq -r '.tool_input.file_path // .tool_input.notebook_path // ""')"
        [ -n "$cwd" ] && [ -n "$fp" ] || deny "eval guard: no path, failing closed"
        case "$fp" in /*) ;; *) fp="$cwd/$fp" ;; esac
        case "$fp" in
            *..*) deny "eval guard: path escapes the fixture" ;;
            "$cwd"/*) ;;
            *) deny "eval guard: writes are limited to the fixture directory" ;;
        esac
        ;;
    *) deny "eval guard: this tool is not allowed in this eval" ;;
esac
exit 0
