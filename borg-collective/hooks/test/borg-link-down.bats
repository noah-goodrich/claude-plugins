#!/usr/bin/env bats
# borg-link-down.bats — smoke tests for borg-collective/hooks/borg-link-down.sh
#
# Focus: deterministic, hermetic behaviours that don't require a live borg.
# External commands are stubbed with PATH-prepended fakes in the per-test setup.
#
# Test categories:
#   1. Guard — exits 0 immediately when borg is not installed
#   2. Empty input — exits 0 when stdin is empty / CWD is missing
#   3. Orchestrator mode — exits 0 without touching registry when CWD == workspace root
#   4. Project mode — writes state.json with status=active; emits valid JSON output

HOOK="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)/borg-link-down.sh"

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

# Create a minimal fake command that just exits 0 (or prints a canned value).
_fake() {
    local name="$1" body="${2:-exit 0}"
    local bin="$BATS_TEST_TMPDIR/fakes/bin"
    mkdir -p "$bin"
    printf '#!/usr/bin/env bash\n%s\n' "$body" > "$bin/$name"
    chmod +x "$bin/$name"
}

# Prepend the fakes bin to PATH for the duration of one test.
_use_fakes() {
    export PATH="$BATS_TEST_TMPDIR/fakes/bin:$PATH"
}


# Path of the per-project state.json the hooks now write (AC5: <state root>/projects/<repo12|local>-<path12>/).
# Mirrors lib/borg-hooks.sh::_borg_project_state_key in the borg-collective source.
_sha12() { { shasum -a 256 2>/dev/null || sha256sum; } | cut -c1-12; }
_state_file() {
    local phys repo
    phys="$(cd "$1" && pwd -P)"
    repo="$(git -C "$phys" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" || repo=""
    if [ -n "$repo" ]; then
        printf '%s/borg/projects/%s-%s/state.json\n' "$XDG_STATE_HOME" "$(printf '%s' "$repo" | _sha12)" "$(printf '%s' "$phys" | _sha12)"
    else
        printf '%s/borg/projects/local-%s/state.json\n' "$XDG_STATE_HOME" "$(printf '%s' "$phys" | _sha12)"
    fi
}
setup() {
    mkdir -p "$BATS_TEST_TMPDIR/fakes/bin"

    # Canonical fake for borg (present, no-op)
    _fake borg "exit 0"

    # jq: real jq on CI; if missing, stub enough for the guard check only.
    # We rely on real jq being available (bats job installs it).

    export TOKEN_SPEND_LOG="$BATS_TEST_TMPDIR/spend.jsonl"
    export BORG_ORCHESTRATOR_ROOT="$BATS_TEST_TMPDIR/orchestrator-root"
    export BORG_DIR="$BATS_TEST_TMPDIR/borg"
    export HOME="$BATS_TEST_TMPDIR/home"
    export XDG_STATE_HOME="$BATS_TEST_TMPDIR/state"
    mkdir -p "$HOME/.claude" "$HOME/.config/borg" "$BORG_DIR"
    export BORG_REGISTRY="$BORG_DIR/registry.json"
}

# ---------------------------------------------------------------------------
# 1. Guard: borg absent → exits 0 immediately, no writes
# ---------------------------------------------------------------------------

@test "guard: exits 0 when borg is not in PATH" {
    # Remove borg from fakes so PATH lookup fails
    rm -f "$BATS_TEST_TMPDIR/fakes/bin/borg"
    _use_fakes

    run bash "$HOOK" <<< '{}'
    [ "$status" -eq 0 ]
}

@test "guard: produces no output when borg absent" {
    rm -f "$BATS_TEST_TMPDIR/fakes/bin/borg"
    _use_fakes

    run bash "$HOOK" <<< '{}'
    [ -z "$output" ]
}

# ---------------------------------------------------------------------------
# 2. Empty / minimal input
# ---------------------------------------------------------------------------

@test "empty stdin: exits 0 with borg present but no CWD" {
    _use_fakes

    run bash "$HOOK" <<< '{}'
    [ "$status" -eq 0 ]
}

@test "null CWD in JSON: exits 0 without error" {
    _use_fakes

    run bash "$HOOK" <<< '{"session_id":"s1","cwd":""}'
    [ "$status" -eq 0 ]
}

# ---------------------------------------------------------------------------
# 3. Orchestrator mode — CWD matches BORG_ORCHESTRATOR_ROOT
# ---------------------------------------------------------------------------

@test "orchestrator mode: exits 0" {
    _use_fakes
    mkdir -p "$BATS_TEST_TMPDIR/orchestrator-root"
    # Minimal registry so the overview branch doesn't crash
    printf '{"projects":{}}' > "$BORG_REGISTRY"

    run bash "$HOOK" <<< "{\"session_id\":\"s1\",\"cwd\":\"$BATS_TEST_TMPDIR/orchestrator-root\"}"
    [ "$status" -eq 0 ]
}

@test "orchestrator mode: output is valid JSON with hookSpecificOutput" {
    _use_fakes
    mkdir -p "$BATS_TEST_TMPDIR/orchestrator-root"
    printf '{"projects":{}}' > "$BORG_REGISTRY"

    run bash "$HOOK" <<< "{\"session_id\":\"s1\",\"cwd\":\"$BATS_TEST_TMPDIR/orchestrator-root\"}"
    [ "$status" -eq 0 ]
    # Must produce valid JSON
    printf '%s' "$output" | jq . > /dev/null
    # Must include hookSpecificOutput key
    key=$(printf '%s' "$output" | jq -r 'keys[0]')
    [ "$key" = "hookSpecificOutput" ]
}

@test "orchestrator mode: does not create state.json" {
    _use_fakes
    mkdir -p "$BATS_TEST_TMPDIR/orchestrator-root"
    printf '{"projects":{}}' > "$BORG_REGISTRY"

    bash "$HOOK" <<< "{\"session_id\":\"s1\",\"cwd\":\"$BATS_TEST_TMPDIR/orchestrator-root\"}" > /dev/null
    [ ! -f "$BATS_TEST_TMPDIR/orchestrator-root/.borg/state.json" ]
}

# ---------------------------------------------------------------------------
# 4. Project mode — writes state and emits context JSON
# ---------------------------------------------------------------------------

@test "project mode: exits 0 for a simple project CWD" {
    _use_fakes
    local proj="$BATS_TEST_TMPDIR/myproject"
    mkdir -p "$proj"
    printf '{"projects":{}}' > "$BORG_REGISTRY"

    run bash "$HOOK" <<< "{\"session_id\":\"s42\",\"cwd\":\"$proj\"}"
    [ "$status" -eq 0 ]
}

@test "project mode: state.json written with status=active" {
    _use_fakes
    local proj="$BATS_TEST_TMPDIR/myproject2"
    mkdir -p "$proj"
    printf '{"projects":{}}' > "$BORG_REGISTRY"

    bash "$HOOK" <<< "{\"session_id\":\"s42\",\"cwd\":\"$proj\"}" > /dev/null
    [ -f "$(_state_file "$proj")" ]
    status_val=$(jq -r '.status' "$(_state_file "$proj")")
    [ "$status_val" = "active" ]
}

@test "project mode: state.json does not store last_activity (derived from git at read time)" {
    _use_fakes
    local proj="$BATS_TEST_TMPDIR/myproject3"
    mkdir -p "$proj"
    printf '{"projects":{}}' > "$BORG_REGISTRY"

    bash "$HOOK" <<< "{\"session_id\":\"s42\",\"cwd\":\"$proj\"}" > /dev/null
    last=$(jq -r '.last_activity' "$(_state_file "$proj")")
    [ "$last" = "null" ]
}

@test "project mode: state.json records the session_id" {
    _use_fakes
    local proj="$BATS_TEST_TMPDIR/myproject4"
    mkdir -p "$proj"
    printf '{"projects":{}}' > "$BORG_REGISTRY"

    bash "$HOOK" <<< "{\"session_id\":\"sess-xyz\",\"cwd\":\"$proj\"}" > /dev/null
    sid=$(jq -r '.claude_session_id' "$(_state_file "$proj")")
    [ "$sid" = "sess-xyz" ]
}

@test "project mode: output (if any) is valid JSON" {
    _use_fakes
    local proj="$BATS_TEST_TMPDIR/myproject5"
    mkdir -p "$proj"
    printf '{"projects":{}}' > "$BORG_REGISTRY"

    run bash "$HOOK" <<< "{\"session_id\":\"s1\",\"cwd\":\"$proj\"}"
    [ "$status" -eq 0 ]
    # No PROJECT_PLAN.md here, so the plan nudge guarantees non-empty output
    [ -n "$output" ]
    printf '%s' "$output" | jq -e '.hookSpecificOutput.additionalContext | type == "string" and length > 0' > /dev/null
}

@test "project mode: plan-mode nudge included when no PROJECT_PLAN.md" {
    _use_fakes
    local proj="$BATS_TEST_TMPDIR/myproject6"
    mkdir -p "$proj"
    printf '{"projects":{}}' > "$BORG_REGISTRY"

    run bash "$HOOK" <<< "{\"session_id\":\"s1\",\"cwd\":\"$proj\"}"
    [ "$status" -eq 0 ]
    # Output must mention borg-plan nudge (plan workflow requirement text)
    printf '%s' "$output" | grep -q "borg-plan"
}

@test "project mode: no plan-mode nudge when PROJECT_PLAN.md exists" {
    _use_fakes
    local proj="$BATS_TEST_TMPDIR/myproject7"
    mkdir -p "$proj"
    git -C "$proj" init -q
    printf 'stub plan' > "$proj/PROJECT_PLAN.md"
    printf '{"projects":{}}' > "$BORG_REGISTRY"

    run bash "$HOOK" <<< "{\"session_id\":\"s1\",\"cwd\":\"$proj\"}"
    [ "$status" -eq 0 ]
    # The dirty tree guarantees output, so the absence check below cannot pass on empty output
    [ -n "$output" ]
    result=$(printf '%s' "$output" | jq -r '.hookSpecificOutput.additionalContext // ""')
    printf '%s' "$result" | grep -qi "uncommitted"
    if printf '%s' "$result" | grep -q "borg-plan"; then
        return 1
    fi
}

@test "project mode: uncommitted reminder appears when git status is dirty" {
    _use_fakes
    local proj="$BATS_TEST_TMPDIR/myproject8"
    mkdir -p "$proj"
    git -C "$proj" init -q
    printf 'dirty' > "$proj/untracked.txt"
    printf '{"projects":{}}' > "$BORG_REGISTRY"

    run bash "$HOOK" <<< "{\"session_id\":\"s1\",\"cwd\":\"$proj\"}"
    [ "$status" -eq 0 ]
    ctx=$(printf '%s' "$output" | jq -r '.hookSpecificOutput.additionalContext // ""')
    printf '%s' "$ctx" | grep -qi "uncommitted"
}
