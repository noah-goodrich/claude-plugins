#!/usr/bin/env bash
# token-spend-log.sh — SessionEnd hook (token-cost plugin).
#
# Appends ONE record per session to ~/.claude/token-spend.jsonl (append-only,
# durable across sessions). DATA COLLECTION ONLY — no analysis/consumption here.
#
# Stores a per-MODEL token breakdown for the main loop and for subagents, kept
# separate. Per-model is required because a single session mixes models (main on
# Opus; subagents on Sonnet/Haiku), and model-tier routing will widen that. The
# raw per-model counts make cost recomputable at ANY future pricing. A cache-aware
# est_cost_usd is included as the headline number to sum across sessions.
#
# schema 3 adds cache_creation_1h / cache_creation_5m alongside the existing
# cache_creation total in every by_model and by_type block — the cache-write TTL split,
# read from usage.cache_creation.ephemeral_{1h,5m}_input_tokens. Additive only: the
# cache_creation total is unchanged and still written, so a schema-2 reader is unaffected.
# 1h writes cost 2x input where 5m writes cost 1.25x, so without the split every write was
# priced at the 5m rate regardless of its real TTL.
#
# schema 2 adds subagents.by_type — per-agent-type token attribution, read from
# the agent-*.meta.json sibling files that Claude Code writes alongside every
# agent-*.jsonl. The agentType field in meta.json matches the agent name (e.g.
# "borg-nanoprobe", "general-purpose", "Explore"). All existing fields are
# unchanged; by_type is additive only.
#
# Reads the SessionEnd payload on stdin (session_id, transcript_path, cwd, reason).
# ALWAYS exits 0 — must never disrupt session teardown. Override the log path with
# TOKEN_SPEND_LOG. History is reconstructable from the durable transcripts if a
# SessionEnd is ever missed (crash), so a backfill is possible later.

LOG="${TOKEN_SPEND_LOG:-$HOME/.claude/token-spend.jsonl}"

# Synthetic sessions opt out. borg-usage-watch polls `claude -p "/usage"` every 120s; each poll
# opens a real Claude Code session, so this hook fired ~720x/day and wrote a zero-token record
# every time. Within 11 hours those records were 54% of the ledger. They carry no cost, so sums
# stay correct, but every count/average over sessions is skewed by them. The poller sets this on
# its own invocation only.
[ "${BORG_NO_SPEND_RECORD:-}" = "1" ] && exit 0

command -v jq >/dev/null 2>&1 || exit 0

INPUT=$(cat 2>/dev/null || true)
TRANSCRIPT=$(printf '%s' "$INPUT" | jq -r '.transcript_path // ""' 2>/dev/null)
[ -n "$TRANSCRIPT" ] && [ -f "$TRANSCRIPT" ] || exit 0

SESSION_ID=$(printf '%s' "$INPUT" | jq -r '.session_id // "unknown"' 2>/dev/null)
CWD=$(printf '%s' "$INPUT" | jq -r '.cwd // ""' 2>/dev/null)
REASON=$(printf '%s' "$INPUT" | jq -r '.reason // ""' 2>/dev/null)

# Per-model usage breakdown across assistant messages in the given file(s):
#   { "<model>": {input, output, cache_creation,
#                   cache_creation_1h, cache_creation_5m, cache_read}, ... }
_bymodel() {
    jq -cs '[.[] | select(.message.usage? != null)
              | {m:(.message.model // "unknown"), u:.message.usage}]
        | group_by(.m)
        | map({(.[0].m): {
            input:(map(.u.input_tokens//0)|add // 0),
            output:(map(.u.output_tokens//0)|add // 0),
            cache_creation:(map(.u.cache_creation_input_tokens//0)|add // 0),
            cache_creation_1h:(map(.u.cache_creation.ephemeral_1h_input_tokens//0)|add // 0),
            cache_creation_5m:(map(.u.cache_creation.ephemeral_5m_input_tokens//0)|add // 0),
            cache_read:(map(.u.cache_read_input_tokens//0)|add // 0)}})
        | add // {}
        | with_entries(select((.value | .input + .output + .cache_creation + .cache_read) > 0))' "$@" 2>/dev/null
}

# Cache-aware cost (USD) of a per-model breakdown. Rates per million tokens.
#
# Tier order matters twice over. "opus-5|opus-4-[6-9]" must precede the generic "opus"
# fallback so the $5/$25 generation is not billed at the historical $15/$75 (that miss is
# what made `borg spend` read ~3x high for every Opus 5 session). "sonnet-5" must precede
# the generic "sonnet" arm for the same reason in the other direction: Sonnet 5 is $2/$10,
# cheaper than Sonnet 4.6's $3/$15, so the generic arm over-bills it.
#
# w5m/w1h are the header's TTL multiples (1.25x, 2x) applied to each tier's input rate.
# A breakdown with no TTL split -- anything derived from a transcript predating the nested
# cache_creation object -- keeps the 5m rate rather than being silently re-priced, so the
# split is read only when it is actually present and non-zero.
_costof() {
    jq -n --argjson bm "$1" '
        def rate(m): (m|ascii_downcase) as $m
          | if   ($m|test("fable|mythos"))        then {i:10, o:50, w5m:12.50, w1h:20.00, r:1.00}
            elif ($m|test("opus-5|opus-4-[6-9]")) then {i:5,  o:25, w5m:6.25,  w1h:10.00, r:0.50}
            elif ($m|test("opus"))                then {i:15, o:75, w5m:18.75, w1h:30.00, r:1.50}
            elif ($m|test("sonnet-5"))            then {i:2,  o:10, w5m:2.50,  w1h:4.00,  r:0.20}
            elif ($m|test("sonnet"))              then {i:3,  o:15, w5m:3.75,  w1h:6.00,  r:0.30}
            elif ($m|test("haiku"))               then {i:1,  o:5,  w5m:1.25,  w1h:2.00,  r:0.10}
            else {i:15, o:75, w5m:18.75, w1h:30.00, r:1.50} end;
        ([ $bm | to_entries[] | .value as $u | rate(.key) as $r
           | (($u.cache_creation_1h // 0) as $w1h | ($u.cache_creation_5m // 0) as $w5m
              | $u.input*$r.i + $u.output*$r.o + $u.cache_read*$r.r
                + (if ($w1h + $w5m) > 0 then $w1h*$r.w1h + $w5m*$r.w5m
                   else ($u.cache_creation // 0)*$r.w5m end)) ]
         | add // 0) / 1000000' 2>/dev/null
}

# Per-subagent-type token breakdown across the given agent-*.jsonl files.
#
# For each file, reads the sibling agent-*.meta.json to get agentType. Claude Code
# writes meta.json alongside every agent transcript; in 373/373 real sessions audited
# coverage was 100%. When meta.json is absent (e.g. older sessions or custom tooling),
# the agent is bucketed under "unknown" — this is a BEST-EFFORT fallback, not a
# reliable type, and is documented here so callers know to treat "unknown" as
# "meta.json missing", not a real agent category.
#
# Returns: { "<agentType>": {input, output, cache_creation,
#             cache_creation_1h, cache_creation_5m, cache_read}, ... }
# Returns: {} on error or when called with no arguments (zero-subagent sessions).
_bytype() {
    [ "$#" -eq 0 ] && printf '{}' && return
    local result='{}'
    for f in "$@"; do
        local meta agent_type usage
        meta="${f%.jsonl}.meta.json"
        if [ -f "$meta" ]; then
            agent_type=$(jq -r '.agentType // "unknown"' "$meta" 2>/dev/null)
        else
            agent_type="unknown"
        fi
        # Normalise empty / null to "unknown"
        case "$agent_type" in
            ""| "null") agent_type="unknown" ;;
        esac

        # Token totals for this single subagent transcript
        usage=$(jq -cs '[.[] | select(.message.usage? != null) | .message.usage]
            | {input:(map(.input_tokens//0)|add//0),
               output:(map(.output_tokens//0)|add//0),
               cache_creation:(map(.cache_creation_input_tokens//0)|add//0),
               cache_creation_1h:(map(.cache_creation.ephemeral_1h_input_tokens//0)|add//0),
               cache_creation_5m:(map(.cache_creation.ephemeral_5m_input_tokens//0)|add//0),
               cache_read:(map(.cache_read_input_tokens//0)|add//0)}' "$f" 2>/dev/null)
        [ -z "$usage" ] && continue

        # Accumulate into result by type
        result=$(jq -nc --argjson r "$result" --arg t "$agent_type" --argjson u "$usage" '
            ($r[$t] // {input:0, output:0, cache_creation:0,
                        cache_creation_1h:0, cache_creation_5m:0, cache_read:0}) as $existing |
            $r + {($t): {
                input:     ($existing.input          + ($u.input//0)),
                output:    ($existing.output         + ($u.output//0)),
                cache_creation: ($existing.cache_creation + ($u.cache_creation//0)),
                cache_creation_1h: ($existing.cache_creation_1h + ($u.cache_creation_1h//0)),
                cache_creation_5m: ($existing.cache_creation_5m + ($u.cache_creation_5m//0)),
                cache_read:     ($existing.cache_read     + ($u.cache_read//0))
            }}' 2>/dev/null)
        [ -z "$result" ] && result='{}'
    done
    printf '%s' "$result"
}

MAIN_BM=$(_bymodel "$TRANSCRIPT"); [ -n "$MAIN_BM" ] || MAIN_BM='{}'

# Subagent transcripts (direct + workflow) live under <transcript>/subagents/.
SUBDIR="${TRANSCRIPT%.jsonl}/subagents"
AGENT_COUNT=0
SUB_BM='{}'
SUB_BT='{}'
if [ -d "$SUBDIR" ]; then
    sub_files=()
    while IFS= read -r f; do sub_files+=("$f"); done < <(find "$SUBDIR" -name 'agent-*.jsonl' 2>/dev/null)
    AGENT_COUNT=${#sub_files[@]}
    if [ "$AGENT_COUNT" -gt 0 ]; then
        b=$(_bymodel "${sub_files[@]}"); [ -n "$b" ] && SUB_BM="$b"
        t=$(_bytype  "${sub_files[@]}"); [ -n "$t" ] && SUB_BT="$t"
    fi
fi

MAIN_COST=$(_costof "$MAIN_BM"); [ -n "$MAIN_COST" ] || MAIN_COST=0
SUB_COST=$(_costof "$SUB_BM"); [ -n "$SUB_COST" ] || SUB_COST=0
COST=$(jq -n --argjson a "$MAIN_COST" --argjson b "$SUB_COST" '(($a + $b) * 100 | round) / 100' 2>/dev/null)
[ -n "$COST" ] || COST=0

# Timestamp: live session end time, or TOKEN_SPEND_TS when replaying (backfill).
TS="${TOKEN_SPEND_TS:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}"

# Project name: cwd basename, EXCEPT Claude Desktop's local agent-mode sessions, whose cwd is
# always .../Claude/local-agent-mode-sessions/<uuid>/.../outputs and would otherwise all collapse
# into a meaningless "outputs" bucket. Label those claude-desktop instead.
case "$CWD" in
    */local-agent-mode-sessions/*) PROJECT="claude-desktop" ;;
    */.claude/worktrees/*)         _wt="${CWD%/.claude/worktrees/*}"; PROJECT="${_wt##*/}" ;;
    *)                             PROJECT="${CWD##*/}" ;;
esac

mkdir -p "$(dirname "$LOG")"
jq -nc --arg ts "$TS" --arg sid "$SESSION_ID" --arg proj "$PROJECT" --arg cwd "$CWD" \
    --arg reason "$REASON" --argjson mainbm "$MAIN_BM" --argjson subbm "$SUB_BM" \
    --argjson subbt "$SUB_BT" \
    --argjson agents "$AGENT_COUNT" --argjson maincost "$MAIN_COST" --argjson subcost "$SUB_COST" \
    --argjson cost "$COST" \
    '{schema:3, ts:$ts, session_id:$sid, project:$proj, cwd:$cwd, end_reason:$reason,
      main:{by_model:$mainbm, est_cost_usd:(($maincost*100|round)/100)},
      subagents:{by_model:$subbm, by_type:$subbt, agent_count:$agents,
                 est_cost_usd:(($subcost*100|round)/100)},
      est_cost_usd:$cost}' \
    >> "$LOG" 2>/dev/null

exit 0
