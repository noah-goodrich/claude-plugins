#!/usr/bin/env bats
# backfill-spend.bats — behaviour tests for token-cost/scripts/backfill-spend.sh
#
# Hermetic: every test builds its own projects tree and log under BATS_TEST_TMPDIR,
# and runs the real script against the real token-spend-log.sh hook (no stubs), so
# the records asserted here are exactly what a user's ledger would receive.
#   1. Dependency / input failures — exit 1 with a message, write nothing
#   2. Happy path — one record per top-level session, real timestamps and cost
#   3. Idempotence and exclusion — re-runs, EXCLUDE_SESSION, pre-existing records
#   4. Discovery rules — depth limit, extension filter, empty tree
#   5. Honest accounting — the "added" count matches what actually landed in the log

SCRIPT="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)/backfill-spend.sh"

setup() {
    export CLAUDE_PROJECTS_DIR="$BATS_TEST_TMPDIR/projects"
    export TOKEN_SPEND_LOG="$BATS_TEST_TMPDIR/out/spend.jsonl"
    export HOME="$BATS_TEST_TMPDIR/home"
    unset EXCLUDE_SESSION BORG_NO_SPEND_RECORD TOKEN_SPEND_TS
    mkdir -p "$CLAUDE_PROJECTS_DIR" "$HOME"
}

# _session <project-dir-name> <session-id> <cwd> <last-timestamp> [input-tokens]
# Writes a two-line transcript: an early user line (different cwd and timestamp) and a final
# sonnet assistant line, so first-vs-last mistakes are visible.
_session() {
    local dir="$CLAUDE_PROJECTS_DIR/$1" sid="$2" cwd="$3" ts="$4" tokens="${5:-1000000}"
    mkdir -p "$dir"
    jq -nc '{type:"user", timestamp:"2026-01-01T00:00:00Z", cwd:"/early/dir"}' > "$dir/$sid.jsonl"
    jq -nc --arg c "$cwd" --arg t "$ts" --argjson n "$tokens" \
        '{type:"assistant", timestamp:$t, cwd:$c,
          message:{model:"claude-sonnet-4-5", usage:{input_tokens:$n, output_tokens:0}}}' \
        >> "$dir/$sid.jsonl"
}

_records() { wc -l < "$TOKEN_SPEND_LOG" | tr -d ' '; }

# ---------------------------------------------------------------------------
# 1. Dependency / input failures
# ---------------------------------------------------------------------------

@test "failure: missing jq exits 1 with a message and creates no log" {
    local bin="$BATS_TEST_TMPDIR/nojq"
    mkdir -p "$bin"
    local t
    for t in dirname find grep mkdir touch printf cat date tr; do
        ln -s "$(command -v "$t")" "$bin/$t"
    done
    run env PATH="$bin" "$BASH" "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"jq required"* ]]
    [ ! -e "$TOKEN_SPEND_LOG" ]
}

@test "failure: missing projects dir exits 1 and names the dir" {
    run env CLAUDE_PROJECTS_DIR="$BATS_TEST_TMPDIR/nope" bash "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"no projects dir: $BATS_TEST_TMPDIR/nope"* ]]
    [ ! -e "$TOKEN_SPEND_LOG" ]
}

@test "failure: hook missing next to the script exits 1 and names the hook" {
    mkdir -p "$BATS_TEST_TMPDIR/copy/scripts"
    cp "$SCRIPT" "$BATS_TEST_TMPDIR/copy/scripts/backfill-spend.sh"
    run bash "$BATS_TEST_TMPDIR/copy/scripts/backfill-spend.sh"
    [ "$status" -eq 1 ]
    [[ "$output" == *"hook not found"* ]]
    [[ "$output" == *"token-spend-log.sh"* ]]
}

# ---------------------------------------------------------------------------
# 2. Happy path
# ---------------------------------------------------------------------------

@test "backfill: one record per top-level session with the right fields" {
    _session proj-a sess-a /work/alpha 2026-03-01T10:00:00Z
    _session proj-b sess-b /work/beta 2026-03-02T11:30:00Z

    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"backfill: added 2 new session record(s) to $TOKEN_SPEND_LOG"* ]]
    [ "$(_records)" -eq 2 ]

    run jq -r 'select(.session_id=="sess-a") | [.ts, .project, .cwd, .end_reason] | join("|")' "$TOKEN_SPEND_LOG"
    [ "$output" = "2026-03-01T10:00:00Z|alpha|/work/alpha|backfill" ]
    run jq -r 'select(.session_id=="sess-b") | [.ts, .project] | join("|")' "$TOKEN_SPEND_LOG"
    [ "$output" = "2026-03-02T11:30:00Z|beta" ]
}

@test "backfill: record timestamp is the session's LAST timestamp, not the first or now" {
    _session proj-a sess-a /work/alpha 2026-03-01T10:00:00Z
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(jq -r '.ts' "$TOKEN_SPEND_LOG")" = "2026-03-01T10:00:00Z" ]
}

@test "backfill: cost comes from the transcript usage (1M sonnet input = 3.00 USD)" {
    _session proj-a sess-a /work/alpha 2026-03-01T10:00:00Z 1000000
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(jq -r '.est_cost_usd' "$TOKEN_SPEND_LOG")" = "3" ]
    [ "$(jq -r '.main.by_model["claude-sonnet-4-5"].input' "$TOKEN_SPEND_LOG")" = "1000000" ]
}

@test "backfill: transcript with no timestamps still records, stamped with a real ISO time" {
    mkdir -p "$CLAUDE_PROJECTS_DIR/proj-a"
    printf '{"type":"user"}\n' > "$CLAUDE_PROJECTS_DIR/proj-a/sess-notime.jsonl"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(_records)" -eq 1 ]
    [[ "$(jq -r '.ts' "$TOKEN_SPEND_LOG")" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z$ ]]
}

@test "backfill: creates the log's parent directory when absent" {
    _session proj-a sess-a /work/alpha 2026-03-01T10:00:00Z
    [ ! -d "$BATS_TEST_TMPDIR/out" ]
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ -f "$TOKEN_SPEND_LOG" ]
}

# ---------------------------------------------------------------------------
# 3. Idempotence and exclusion
# ---------------------------------------------------------------------------

@test "idempotent: a second run adds nothing and leaves the log byte-identical" {
    _session proj-a sess-a /work/alpha 2026-03-01T10:00:00Z
    _session proj-b sess-b /work/beta 2026-03-02T11:30:00Z
    bash "$SCRIPT" > /dev/null
    cp "$TOKEN_SPEND_LOG" "$BATS_TEST_TMPDIR/first.jsonl"

    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"added 0 new"* ]]
    cmp "$TOKEN_SPEND_LOG" "$BATS_TEST_TMPDIR/first.jsonl"
}

@test "idempotent: only sessions missing from the log are added" {
    _session proj-a sess-a /work/alpha 2026-03-01T10:00:00Z
    bash "$SCRIPT" > /dev/null
    _session proj-b sess-b /work/beta 2026-03-02T11:30:00Z

    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"added 1 new"* ]]
    [ "$(_records)" -eq 2 ]
    [ "$(jq -r 'select(.session_id=="sess-a") | .session_id' "$TOKEN_SPEND_LOG" | wc -l | tr -d ' ')" -eq 1 ]
}

@test "exclude: EXCLUDE_SESSION is skipped, others are recorded" {
    _session proj-a live-sess /work/alpha 2026-03-01T10:00:00Z
    _session proj-b done-sess /work/beta 2026-03-02T11:30:00Z

    run env EXCLUDE_SESSION=live-sess bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"added 1 new"* ]]
    [ "$(jq -r '.session_id' "$TOKEN_SPEND_LOG")" = "done-sess" ]
}

@test "exclude: an unset EXCLUDE_SESSION does not swallow sessions" {
    _session proj-a sess-a /work/alpha 2026-03-01T10:00:00Z
    run bash "$SCRIPT"
    [[ "$output" == *"added 1 new"* ]]
}

# ---------------------------------------------------------------------------
# 4. Discovery rules
# ---------------------------------------------------------------------------

@test "discovery: subagent transcripts below the session level are ignored" {
    _session proj-a sess-a /work/alpha 2026-03-01T10:00:00Z
    mkdir -p "$CLAUDE_PROJECTS_DIR/proj-a/sess-a/subagents"
    cp "$CLAUDE_PROJECTS_DIR/proj-a/sess-a.jsonl" "$CLAUDE_PROJECTS_DIR/proj-a/sess-a/subagents/agent-1.jsonl"
    cp "$CLAUDE_PROJECTS_DIR/proj-a/sess-a.jsonl" "$CLAUDE_PROJECTS_DIR/proj-a/sess-a/nested.jsonl"

    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"added 1 new"* ]]
    [ "$(_records)" -eq 1 ]
    [ "$(jq -r '.subagents.agent_count' "$TOKEN_SPEND_LOG")" -eq 1 ]
}

@test "discovery: non-jsonl files beside a session are ignored" {
    _session proj-a sess-a /work/alpha 2026-03-01T10:00:00Z
    printf 'x' > "$CLAUDE_PROJECTS_DIR/proj-a/notes.txt"
    printf 'x' > "$CLAUDE_PROJECTS_DIR/proj-a/sess-a.meta.json"

    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(_records)" -eq 1 ]
    [ "$(jq -r '.session_id' "$TOKEN_SPEND_LOG")" = "sess-a" ]
}

@test "discovery: empty projects tree adds 0 and still creates an empty log" {
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"added 0 new"* ]]
    [ -f "$TOKEN_SPEND_LOG" ]
    [ "$(_records)" -eq 0 ]
}

# ---------------------------------------------------------------------------
# 5. Honest accounting
# ---------------------------------------------------------------------------

@test "accounting: the added count reports 0 when the hook records nothing" {
    _session proj-a sess-a /work/alpha 2026-03-01T10:00:00Z
    run env BORG_NO_SPEND_RECORD=1 bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(_records)" -eq 0 ]
    [[ "$output" == *"added 0 new"* ]]
}
