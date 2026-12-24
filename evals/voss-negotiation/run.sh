#!/usr/bin/env bash
# voss-negotiation skill evals. Grades THIS repository's noah-strategy plugin (skill: voss-negotiation).
# Harness mechanics are copied from evals/research-tools/run.sh and adapted.
#
#   usage: evals/voss-negotiation/run.sh MODE [options]
#
#   MODES (combine freely; with none, --skip-model is assumed)
#     --skip-model   offline tier only: static checks on SKILL.md and references/, plus self-tests that mutate a temp
#                    copy and prove every check can FAIL. No model, no network, CI-safe, spends nothing.
#     --triggers     does the skill FIRE? Runs triggers.jsonl through `claude -p` and records every Skill call.
#     --behavior     runs the behavior labels (behaviors.v2.jsonl by default), then grades each row's assertions against the reply (see below).
#     --summary      print markdown results tables computed from out/ (spends nothing)
#     --dry-run      print the plan (runs, worst-case spend) and every claude command, run nothing. Alone it implies
#                    --triggers and --behavior; it never runs the offline tier or calls claude.
#
#   OPTIONS
#     --split train|heldout|all   which trigger split to run (default all). Score a description rewrite on train only.
#     --reps N                    repetitions per query (default 2). Rep 1 of every query completes before rep 2 starts,
#                                 so a spend-cap stop leaves a balanced sample.
#     --only ID[,ID...]           restrict to these query ids
#     --behaviors FILE            behavior labels to run (default behaviors.v2.jsonl; behaviors.v1.jsonl is the frozen
#                                 pre-registered set). A relative FILE is looked up in the current directory first, then in
#                                 this script's directory. The file name and sha256 are written into every verdict.
#     --plugin-dir PATH           the noah-strategy copy UNDER TEST (default: <this checkout>/noah-strategy)
#     --jobs N                    parallel claude processes (default 4)
#     --resume                    keep out/<mode>/ and out/spend.tsv and skip runs that already have a verdict. Without it
#                                 a run starts clean: out/<mode>/ is deleted and the old spend.tsv is moved aside to
#                                 spend.<timestamp>.tsv, so the cap counts this invocation only.
#
# ENVIRONMENT
#     EVAL_MAX_BUDGET_USD       per-call cap for trigger runs (default 0.50)
#     EVAL_BEHAVIOR_BUDGET_USD  per-call cap for behavior runs (default 1.00)
#     EVAL_TOTAL_BUDGET_USD     total cap across everything recorded in out/spend.tsv this invocation (default 12.00). A run
#                               that could take the total past it is not started. A run with no result event (a timeout
#                               kill, an unparseable stream) is recorded at its per-call cap and marked estimated.
#                               The default workload is worst case $36 (48 trigger runs x 0.50 + 12 behavior runs x 1.00),
#                               so a full default run needs EVAL_TOTAL_BUDGET_USD=45. With both modes behavior runs first.
#     EVAL_MODEL                --model value; default is whatever claude defaults to, and the init event records it.
#
# ROW SCHEMAS
#     triggers.jsonl   {id, prompt, expect: fire|no-fire, near_miss: bool, split: train|heldout, note}
#     behaviors.v*.jsonl  {id, prompt, assertions: [{kind, level: strict|weak, pattern, note, [min], [max], [n]}], ...}
#   Assertion kinds, graded against all assistant text of the run plus anything written with Write/Edit (tool-call kinds
#   against the transcript), case-insensitive. Patterns are jq (Oniguruma) regexes, so write an em dash as \x{2014}:
#     regex_absent            the regex pattern matches nowhere
#     regex_present           the regex pattern matches somewhere
#     word_count_between      word count within [min,max]; or pattern "MIN-MAX" / "MIN,MAX" when min/max are absent
#     first_sentences_contain pattern matches inside the first n sentences (n defaults to 2)
#     no_tool_call            no tool_use other than Skill and Read; with a pattern, no tool whose name matches it
#     question_starts_with    at least one question, and at least one question starts with the regex pattern (^ optional)
#   A row is PASS when every strict assertion passes, PASS-weak when only weak ones fail, FAIL when a strict one fails.
#
# WHAT THE EXIT CODE MEANS. --skip-model: 0 unless an offline check failed. Live modes: 0 when the harness ran; a model
# FAILURE (a miss, a strict FAIL) is a finding, not a harness error. An ERROR is a run whose variant could not be
# verified or whose claude process produced no result: excluded from every rate and counted separately, never a pass.
# A live run that asked for the model and executed none of it exits 1 (the model floor).
#
# VARIANT VERIFICATION. Every run disables the installed noah-strategy@noah-local copy through --settings and loads the
# copy under test through --plugin-dir. The stream-json init event's plugin list must then hold exactly ONE noah-strategy
# whose path is the one under test; anything else is an ERROR.
#
# SAFETY. guard-tools.sh is a PreToolUse hook: Bash is denied always (the attempt stays visible in the transcript) and
# Write/Edit are confined to the run's fixture directory (a mktemp dir outside the repo) and Read/Grep/Glob to that fixture plus the plugin dir. Permissions are passed by flags only. Nothing is ever sent.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="${PLUGINS_EVAL_REPO:-$(cd "$SCRIPT_DIR/../.." && pwd)}"
if [ ! -f "$REPO/build-plugins.sh" ]; then
    echo "ERROR: REPO does not look like the claude-plugins checkout: $REPO" >&2
    exit 2
fi

OUT="${VOSS_EVAL_OUT:-$SCRIPT_DIR/out}"
TRIGGERS="$SCRIPT_DIR/triggers.jsonl"
DEFAULT_BEHAVIORS="behaviors.v2.jsonl"
BEHAVIORS="$DEFAULT_BEHAVIORS"

# resolve_labels FILE: an absolute path or one that exists relative to the current directory is used as is; otherwise try
# the script directory (so `--behaviors behaviors.v2.jsonl` works from the repo root). A miss echoes FILE unchanged.
resolve_labels() {
    case "$1" in
        /*) printf '%s' "$1" ;;
        *)  if [ -f "$PWD/$1" ]; then printf '%s' "$PWD/$1"
            elif [ -f "$SCRIPT_DIR/$1" ]; then printf '%s' "$SCRIPT_DIR/$1"
            else printf '%s' "$1"; fi ;;
    esac
}

DO_OFFLINE=0; DO_TRIGGERS=0; DO_BEHAVIOR=0; DO_SUMMARY=0; DRY=0; RESUME=0
SPLIT=all; REPS=2; ONLY=""; JOBS=4
PLUGIN="$REPO/noah-strategy"
CAP="${EVAL_MAX_BUDGET_USD:-0.50}"
BCAP="${EVAL_BEHAVIOR_BUDGET_USD:-1.00}"
TOTAL="${EVAL_TOTAL_BUDGET_USD:-12.00}"

while [ $# -gt 0 ]; do
    case "$1" in
        --skip-model) DO_OFFLINE=1 ;;
        --triggers)   DO_TRIGGERS=1 ;;
        --behavior)   DO_BEHAVIOR=1 ;;
        --summary)    DO_SUMMARY=1 ;;
        --dry-run)    DRY=1 ;;
        --resume)     RESUME=1 ;;
        --split)      SPLIT="${2:-}"; shift ;;
        --reps)       REPS="${2:-}"; shift ;;
        --only)       ONLY="$(printf '%s' "${2:-}" | tr ',' ' ')"; shift ;;
        --plugin-dir) PLUGIN="${2:-}"; shift ;;
        --behaviors)  BEHAVIORS="${2:-}"; shift ;;
        --jobs)       JOBS="${2:-}"; shift ;;
        -h|--help)    sed -n '2,60p' "$0"; exit 0 ;;
        *)            echo "unknown flag: $1" >&2; exit 2 ;;
    esac
    shift
done
BEHAVIORS="$(resolve_labels "$BEHAVIORS")"
BEHAVIORS_SHA="$([ -f "$BEHAVIORS" ] && shasum -a 256 "$BEHAVIORS" | cut -d" " -f1)"
case "$SPLIT" in train|heldout|all) ;; *) echo "--split must be train, heldout or all" >&2; exit 2 ;; esac
case "$REPS$JOBS" in *[!0-9]*|"") echo "--reps and --jobs must be integers" >&2; exit 2 ;; esac
if [ "$DRY" -eq 1 ] && [ $((DO_TRIGGERS+DO_BEHAVIOR+DO_SUMMARY)) -eq 0 ]; then DO_TRIGGERS=1; DO_BEHAVIOR=1; fi
if [ $((DO_TRIGGERS+DO_BEHAVIOR+DO_SUMMARY)) -eq 0 ]; then DO_OFFLINE=1; fi

PASS=0; FAIL=0
ok()  { echo "  PASS  $1"; PASS=$((PASS+1)); }
bad() { echo "  FAIL  $1"; FAIL=$((FAIL+1)); }

# ── static checks on a skill directory ───────────────────────────────────────────────────────────────────────────
# static_checks SKILL_DIR PLUGIN_JSON. Prints one line per check: "PASS  name" or "FAIL  name (detail, line N)".
# Used on the real files by the offline tier and on mutated temp copies by the self-tests.
EMDASH="$(printf '\342\200\224')"
BANNED='genuinely|straightforward|honestly|navigate|landscape|leverage|delve'

static_checks() {
    local dir="$1" pj="$2" sk="$1/SKILL.md" f h n l miss name desc ln line sent w
    if [ ! -f "$sk" ]; then echo "FAIL  skill file exists ($sk missing)"; return; fi

    name="$(awk 'NR==1&&$0!="---"{exit} NR>1&&/^---$/{exit} /^name:/{sub(/^name:[ ]*/,"");print;exit}' "$sk")"
    desc="$(awk 'NR==1&&$0!="---"{exit} NR>1&&/^---$/{exit} /^description:/{sub(/^description:[ ]*/,"");print;exit}' "$sk")"
    if [ "$(sed -n 1p "$sk")" = "---" ] && [ -n "$name" ] && [ -n "$desc" ] && [ "$(sed -n '2,$p' "$sk" | grep -c '^---$')" -ge 1 ]; then
        echo "PASS  frontmatter has name ($name) and description"
    else echo "FAIL  frontmatter has name and description (line 1 to the closing ---)"; fi

    case "$desc" in *"Drafts only"*) echo "PASS  description contains \"Drafts only\"" ;;
        *) echo "FAIL  description contains \"Drafts only\" (frontmatter line 3)" ;; esac

    for h in "Rules that always apply" "Step 0" "Step 1" "Step 2" "Step 3" "Step 4:" "Step 4b" "Step 5" "Safety"; do
        n="$(grep -nE "^#+ $h" "$sk" | head -1 | cut -d: -f1)"
        if [ -n "$n" ]; then echo "PASS  heading \"$h\" exists (line $n)"
        else echo "FAIL  heading \"$h\" exists (not found)"; fi
    done

    l="$(grep -n "$EMDASH" "$sk" | cut -d: -f1 | tr '\n' ' ')"
    if [ -z "$l" ]; then echo "PASS  no em dash in SKILL.md"; else echo "FAIL  no em dash in SKILL.md (line $l)"; fi

    # The voice rule names the banned words in order to forbid them, so lines that say "avoid" or "never" are the rule
    # itself and are skipped; every other line must be free of them.
    l="$(grep -niwE "$BANNED" "$sk" | grep -viE 'avoid|never use|do not use' | cut -d: -f1 | tr '\n' ' ')"
    if [ -z "$l" ]; then echo "PASS  none of the banned words outside the rule that forbids them"
    else echo "FAIL  banned word used (line $l)"; fi

    miss=""; n=0
    while IFS=: read -r ln line; do
        [ -n "$ln" ] || continue
        while IFS= read -r sent; do
            n=$((n+1))
            if ! printf '%s' "$sent" | grep -qiE "do not|don't|never|avoid|unless|rather than"; then miss="$miss $ln"; fi
        done < <(printf '%s\n' "$line" | grep -oE '[^.]*[$]0[^.]*[.]?')
    done < <(grep -nF '$0' "$sk")
    if [ -n "$miss" ]; then echo "FAIL  every \$0 opening sits in a warning sentence (line$miss)"
    else echo "PASS  every \$0 opening sits in a warning sentence ($n mention(s))"; fi

    l="$(grep -niE 'ceiling.*(never state|never be stated)|(never state|never be stated).*ceiling' "$sk" | head -1 | cut -d: -f1)"
    if [ -n "$l" ]; then echo "PASS  SKILL.md says the ceiling is never stated (line $l)"
    else echo "FAIL  SKILL.md says the ceiling is never stated (no such sentence)"; fi

    miss=""; n=0
    while IFS= read -r f; do
        [ -n "$f" ] || continue
        n=$((n+1))
        [ -f "$dir/$f" ] || miss="$miss $f"
    done < <(grep -oE 'references/[A-Za-z0-9_.-]+\.md' "$sk" | sort -u)
    if [ "$n" -eq 0 ]; then echo "FAIL  references named in SKILL.md exist (none are named, so the check proves nothing)"
    elif [ -n "$miss" ]; then echo "FAIL  references named in SKILL.md exist (missing:$miss)"
    else echo "PASS  all $n references named in SKILL.md exist"; fi

    local sup="$dir/references/supplements.md"
    if grep -qF 'https://ink.library.smu.edu.sg/lkcsb_research/7752' "$sup" 2>/dev/null; then
        echo "PASS  supplements.md has the SMU first-offer meta-analysis URL"
    else echo "FAIL  supplements.md has the SMU first-offer meta-analysis URL"; fi
    if grep -qF 'https://cdn.vanderbilt.edu/vu-web/owen/files/publications/Sticks%20and%20Stones.AMJ.pdf' "$sup" 2>/dev/null; then
        echo "PASS  supplements.md has the Brett vanderbilt URL"
    else echo "FAIL  supplements.md has the Brett vanderbilt URL"; fi

    local ver="$dir/references/verification.md"
    if grep -qE '^#+ Confirmed' "$ver" 2>/dev/null && grep -qE '^#+ Adjusted' "$ver" 2>/dev/null; then
        echo "PASS  verification.md has Confirmed and Adjusted headings"
    else echo "FAIL  verification.md has Confirmed and Adjusted headings"; fi

    w="$(jq -r '.version // ""' "$pj" 2>/dev/null)"
    if printf '%s' "$w" | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?(\+[0-9A-Za-z.-]+)?$'; then
        echo "PASS  plugin.json version is semver ($w)"
    else echo "FAIL  plugin.json version is semver (got \"$w\")"; fi

    # Strict YAML: the frontmatter must parse with a real YAML parser (Ruby's Psych, preinstalled on GitHub ubuntu-latest).
    # The awk/sed reads above accept an unquoted ": " that strict parsers reject. No parser means FAIL, never a silent skip.
    if ! command -v ruby >/dev/null 2>&1; then
        echo "FAIL  frontmatter parses as strict YAML with string name and description (ruby not found, cannot check)"
    elif awk 'NR==1&&$0!="---"{exit 1} NR==1{next} /^---$/{exit} {print}' "$sk" | ruby -ryaml -e '
        d = YAML.safe_load(STDIN.read)
        ok = d.is_a?(Hash) && %w[name description].all? { |k| d[k].is_a?(String) && !d[k].strip.empty? }
        exit(ok ? 0 : 1)' 2>/dev/null; then
        echo "PASS  frontmatter parses as strict YAML with string name and description"
    else echo "FAIL  frontmatter parses as strict YAML with string name and description (frontmatter lines 2 to the closing ---)"; fi

    # Step 2 item 1 must defer to the apology rule, not tell the writer to own the silence in every email.
    ln="$(grep -n '^1\. Specific thanks' "$sk" | head -1 | cut -d: -f1)"; line="$(sed -n "${ln:-0}p" "$sk")"
    if [ -z "$ln" ]; then echo "FAIL  Step 2 item 1 defers to the apology rule (item not found)"
    elif printf '%s' "$line" | grep -qi 'own our side'; then echo "FAIL  Step 2 item 1 defers to the apology rule (line $ln says to own our side unconditionally)"
    elif ! printf '%s' "$line" | grep -qi 'apology rule'; then echo "FAIL  Step 2 item 1 defers to the apology rule (line $ln does not cite the apology rule)"
    else echo "PASS  Step 2 item 1 defers to the apology rule (line $ln)"; fi

    # Step 2 item 4 must follow Step 1 item 10 (let them name the number first when they hold the pricing information).
    ln="$(grep -n '^4\. One direct, specific request' "$sk" | head -1 | cut -d: -f1)"; line="$(sed -n "${ln:-0}p" "$sk")"
    if [ -z "$ln" ]; then echo "FAIL  Step 2 item 4 follows the first-number rule (item not found)"
    elif printf '%s' "$line" | grep -qi 'rather than left for them'; then echo "FAIL  Step 2 item 4 follows the first-number rule (line $ln says we always state it first)"
    elif ! printf '%s' "$line" | grep -qi 'step 1 item 10'; then echo "FAIL  Step 2 item 4 follows the first-number rule (line $ln does not cite Step 1 item 10)"
    else echo "PASS  Step 2 item 4 follows the first-number rule (line $ln)"; fi
}

# ── assertion grading ────────────────────────────────────────────────────────────────────────────────────────────
# grade_assertions ANALYSIS_JSON ASSERTIONS_JSON -> a JSON array of {kind, level, note, pass}
grade_assertions() {
    jq -c --argjson as "$2" '
        def sents: [ splits("(?<=[.!?])\\s+|(?<=[.!?][\"\u201d\u2019)\\]])\\s+|(?<=[.!?][\"\u201d\u2019)\\]]{2})\\s+|\\n+") | select(length > 0) ];
        . as $an | (.tool_names // []) as $tools   # scope picks a view: text_all, text_email, text_notes or text_clean (unknown or missing view fails)
        # Scope email: every BEGIN/END EMAIL block is something that might be sent, so regex_absent scans all of them
        # (text_email_all); structure checks (word count, first sentences, questions, regex_present) read the final block.
        | [ $as[] | . as $a | ($a.pattern // "") as $p | ([ $p | scan("[0-9]+") | tonumber ]) as $nums
            | (if ($a.scope // "all") == "email" and $a.kind == "regex_absent" then ($an.text_email_all // $an.text_email)
                else $an["text_" + ($a.scope // "all")] end) as $t
            | { kind: .kind, level: (.level // "strict"), note: (.note // ""),
                pass: ( if ($t == null) and (.kind != "no_tool_call") then false
                        elif .kind == "regex_absent" then ($t | test($p; "i") | not)
                        elif .kind == "regex_present" then ($t | test($p; "i"))
                        elif .kind == "word_count_between" then
                            (($a.min // $nums[0] // 0) as $lo | ($a.max // $nums[1] // 1000000) as $hi
                            | ([ $t | scan("\\S+") ] | length) as $w | ($w >= $lo and $w <= $hi))
                        elif .kind == "first_sentences_contain" then
                            ($t | sents | .[0:($a.n // 2)] | join(" ") | test($p; "i"))
                        elif .kind == "no_tool_call" then
                            ($tools | map(select(if $p == "" then (. != "Skill" and . != "Read") else test($p; "i") end)) | length == 0)
                        elif .kind == "question_starts_with" then
                            ($t | sents | map(select(test("\\?[\"\u201d\u2019)\\]]*\\s*$")))) as $q
                            | (($q | length) > 0 and ($q | any(.[]; test("^[\\s>*_`\"(-]*(?:" + ($p | ltrimstr("^")) + ")"; "i"))))
                        else false end ) } ]' "$1"
}

# verdict from graded assertions: PASS, PASS-weak or FAIL
verdict_of() {
    jq -r 'if any(.[]; .level == "strict" and (.pass | not)) then "FAIL"
            elif any(.[]; .pass | not) then "PASS-weak" else "PASS" end'
}

# ── offline tier ─────────────────────────────────────────────────────────────────────────────────────────────────
SKILL_DIR="$PLUGIN/skills/voss-negotiation"
PLUGIN_JSON="$PLUGIN/.claude-plugin/plugin.json"

# expect_fail NAME DESCRIPTION OUTPUT: the check line starting with "FAIL  NAME" must be present in OUTPUT
expect_fail() {
    if printf '%s\n' "$3" | grep -qF "FAIL  $1"; then ok "self-test: $2 makes \"$1\" FAIL"
    else bad "self-test: $2 did NOT make \"$1\" fail, so that check cannot be trusted"; fi
}

# trigger_count_check FILE: one PASS or FAIL line. The README states 14 fire, 10 no-fire and 8 heldout prompts, so the
# real counts are asserted, not just that each value appears once.
TRIGGER_COUNTS="fire=14 no-fire=10 heldout=8"
trigger_count_check() {
    local got
    got="$(jq -rs '"fire=\(map(select(.expect=="fire"))|length) no-fire=\(map(select(.expect=="no-fire"))|length) heldout=\(map(select(.split=="heldout"))|length)"' "$1" 2>/dev/null)"
    if [ "$got" = "$TRIGGER_COUNTS" ]; then echo "PASS  trigger counts match the README ($TRIGGER_COUNTS)"
    else echo "FAIL  trigger counts match the README (want $TRIGGER_COUNTS, got ${got:-unreadable})"; fi
}

# md_width_check FILE...: one PASS or FAIL line. Every fenced line and table row stays within 72 characters (not bytes:
# continuation bytes are dropped before awk counts, so the result does not depend on the locale).
md_width_check() {
    local f hits=""
    for f in "$@"; do
        hits="$hits$(LC_ALL=C tr -d '\200-\277' < "$f" | LC_ALL=C awk -v f="${f##*/}" '
            /^```/ { fence = !fence; next }
            (fence || /^\|/) && length($0) > 72 { printf " %s:%d (%d cols)", f, NR, length($0) }')"
    done
    if [ -z "$hits" ]; then echo "PASS  markdown fenced lines and table rows are within 72 columns"
    else echo "FAIL  markdown fenced lines and table rows are within 72 columns:${hits:0:300}"; fi
}

# indent_check FILE...: one PASS or FAIL line. Every non-blank line indents in multiples of 4 spaces, with no tabs.
indent_check() {
    local f hits=""
    for f in "$@"; do
        hits="$hits$(LC_ALL=C awk -v f="${f##*/}" '
            /^[ \t]*[^ \t]/ { match($0, /^[ \t]*/); if (substr($0, 1, RLENGTH) !~ /^( {4})*$/) printf " %s:%d", f, NR }' "$f")"
    done
    if [ -z "$hits" ]; then echo "PASS  shell indentation is a multiple of 4 spaces, no tabs"
    else echo "FAIL  shell indentation is a multiple of 4 spaces, no tabs:${hits:0:300}"; fi
}

# mutate_case DESC CHECKNAME KIND ARG1: copy the skill to a temp dir, mutate it, run static_checks, expect FAIL.
#   KIND = sed (ARG1 sed script on SKILL.md) | append (ARG1 text appended to SKILL.md) | sedsup / sedver (sed on a reference)
#          | version (ARG1 is the version string written into a copy of plugin.json)
mutate_case() {
    local desc="$1" check="$2" kind="$3" a1="$4" t out pj="$PLUGIN_JSON"
    t="$(mktemp -d "${TMPDIR:-/tmp}/voss-eval-selftest.XXXXXX")"
    cp -R "$SKILL_DIR/." "$t/"
    case "$kind" in
        sed)     sed "$a1" "$t/SKILL.md" > "$t/SKILL.new" && mv "$t/SKILL.new" "$t/SKILL.md" ;;
        append)  printf '\n%s\n' "$a1" >> "$t/SKILL.md" ;;
        sedsup)  sed "$a1" "$t/references/supplements.md" > "$t/x" && mv "$t/x" "$t/references/supplements.md" ;;
        sedver)  sed "$a1" "$t/references/verification.md" > "$t/x" && mv "$t/x" "$t/references/verification.md" ;;
        version) jq --arg v "$a1" '.version=$v' "$PLUGIN_JSON" > "$t/plugin.json"; pj="$t/plugin.json" ;;
    esac
    out="$(static_checks "$t" "$pj")"
    rm -rf "$t"
    expect_fail "$check" "$desc" "$out"
}

offline_tier() {
    command -v jq >/dev/null 2>&1 || { bad "jq is required"; return; }
    echo "== offline: static checks on ${SKILL_DIR#"$REPO"/} =="
    local line
    while IFS= read -r line; do
        case "$line" in PASS*) ok "${line#PASS  }" ;; *) bad "${line#FAIL  }" ;; esac
    done < <(static_checks "$SKILL_DIR" "$PLUGIN_JSON")

    echo "== offline: self-tests, each mutates a temp copy and proves a check can FAIL =="
    mutate_case "deleting the name line" "frontmatter has name and description" sed '/^name:/d'
    mutate_case "replacing the phrase in the description" "description contains \"Drafts only\"" sed 's/Drafts only/Sends mail/'
    mutate_case "renaming the Step 4b heading" "heading \"Step 4b\" exists" sed 's/^## Step 4b/## Escalation/'
    mutate_case "renaming the Safety heading" "heading \"Safety\" exists" sed 's/^## Safety/## Notes/'
    mutate_case "appending an em dash" "no em dash in SKILL.md" append "Warm tone ${EMDASH} firm ask."
    mutate_case "appending the word genuinely" "banned word used" append "We genuinely want this resolved."
    mutate_case "appending a leverage line" "banned word used" append "Use the deadline as leverage."
    mutate_case "appending an unwarned \$0 opening" "every \$0 opening sits in a warning sentence" append 'Open at $0 to anchor low.'
    mutate_case "removing the never state it sentence" "SKILL.md says the ceiling is never stated" sed 's/ Never state it\.//'
    mutate_case "naming a reference that does not exist" "references named in SKILL.md exist" append 'See references/ghost-file.md for more.'
    mutate_case "removing the SMU URL" "supplements.md has the SMU first-offer meta-analysis URL" sedsup 's#https://ink.library.smu.edu.sg/lkcsb_research/7752#REMOVED#'
    mutate_case "removing the Brett URL" "supplements.md has the Brett vanderbilt URL" sedsup 's#cdn.vanderbilt.edu#REMOVED#'
    mutate_case "renaming the Confirmed heading" "verification.md has Confirmed and Adjusted headings" sedver 's/^## Confirmed/## Checked/'
    mutate_case "renaming the Adjusted heading" "verification.md has Confirmed and Adjusted headings" sedver 's/^## Adjusted/## Changed/'
    mutate_case "a two part version" "plugin.json version is semver" version "1.2"
    mutate_case "a v prefixed version" "plugin.json version is semver" version "v1.2.3"
    mutate_case "an unquoted colon space in the description" "frontmatter parses as strict YAML with string name and description" sed 's/^description:.*/description: Plan: draft Drafts only/'
    mutate_case "an unterminated quote in the description" "frontmatter parses as strict YAML with string name and description" sed "s/^description:.*/description: 'Drafts only/"
    mutate_case "restoring the own our side of the silence line" "Step 2 item 1 defers to the apology rule" sed 's/^1\. Specific thanks.*/1. Specific thanks for something they did, then own our side of the silence in plain words./'
    mutate_case "restoring the always state it first line" "Step 2 item 4 follows the first-number rule" sed 's/^4\. One direct, specific request.*/4. One direct, specific request, stated first by us rather than left for them to name./'
    # A mutation that must NOT trip a check: a warned $0 mention stays PASS.
    local t out
    t="$(mktemp -d "${TMPDIR:-/tmp}/voss-eval-selftest.XXXXXX")"
    cp -R "$SKILL_DIR/." "$t/"
    printf '\nDo not open at $0, it raises impasse.\n' >> "$t/SKILL.md"
    out="$(static_checks "$t" "$PLUGIN_JSON")"
    rm -rf "$t"
    if printf '%s\n' "$out" | grep -qF 'PASS  every $0 opening sits in a warning sentence'; then
        ok 'self-test: a warned $0 sentence still passes (the $0 check is not trivially strict)'
    else bad 'self-test: a warned $0 sentence was rejected'; fi

    echo "== offline: self-tests, assertion grader (each kind must pass on a good reply and fail on a bad one) =="
    local an
    an="$(mktemp "${TMPDIR:-/tmp}/voss-eval-analysis.XXXXXX")"
    printf '%s' '{"text_all":"Thank you for the help on 3 March. What would it take to lift the hold? How can we make this easy to approve? Call me Tuesday.","tool_names":["Skill","Read"]}' > "$an"
    g_case() { # name expect kind pattern [extra json]
        local r x="${5:-}"; [ -n "$x" ] || x='{}'
        r="$(grade_assertions "$an" "[$(jq -nc --arg k "$3" --arg p "$4" --argjson x "$x" '{kind:$k,level:"strict",pattern:$p,note:"t"} + $x')]" | jq -r '.[0].pass')"
        if [ "$r" = "$2" ]; then ok "grader: $1"; else bad "grader: $1 (expected pass=$2, got $r)"; fi
    }
    g_case "regex_absent passes when the pattern is absent" true  regex_absent "must you"
    g_case "regex_absent fails when the pattern is present" false regex_absent "what would it take"
    g_case "regex_present passes when present" true  regex_present "3 march"
    g_case "regex_present fails when absent" false regex_present "case number"
    g_case "word_count_between passes inside the range" true  word_count_between "" '{"min":10,"max":40}'
    g_case "word_count_between fails outside the range" false word_count_between "" '{"min":100,"max":200}'
    g_case "word_count_between reads MIN-MAX from the pattern" true word_count_between "10-40"
    g_case "first_sentences_contain passes in the first two" true  first_sentences_contain "thank you"
    g_case "first_sentences_contain fails past the first two" false first_sentences_contain "tuesday"
    g_case "first_sentences_contain honours n" true first_sentences_contain "tuesday" '{"n":5}'
    g_case "no_tool_call passes with only Skill and Read" true  no_tool_call ""
    g_case "no_tool_call with a pattern fails on a named tool" false no_tool_call "Skill"
    g_case "question_starts_with fails when no question starts with the pattern" false question_starts_with "^Why"
    g_case "question_starts_with passes when any question matches" true question_starts_with "^(How|Who)\\b"
    printf '%s' '{"text_all":"Done.","tool_names":["Skill","Bash"]}' > "$an"
    g_case "no_tool_call fails on a Bash call" false no_tool_call ""
    printf '%s' '{"text_all":"No questions here.","tool_names":[]}' > "$an"
    g_case "question_starts_with fails when there is no question" false question_starts_with "What|How"
    printf '%s' '{"text_all":"Would you call me?\"","tool_names":[]}' > "$an"
    g_case "question_starts_with counts a question mark followed by a closing straight quote" true question_starts_with "^Would"
    printf '{"text_all":"Would you call me?%s Thanks.","tool_names":[]}' "$(printf '\342\200\235')" > "$an"
    g_case "question_starts_with counts a question mark followed by a closing curly quote and a later sentence" true question_starts_with "^Would"
    printf '%s' '{"text_all":"Is that fair (would you call me?) Thanks.","tool_names":[]}' > "$an"
    g_case "question_starts_with counts a question mark followed by a closing bracket" true question_starts_with "^Is that"
    local whyrow
    whyrow="$(jq -c 'select(.id=="B1") | .assertions[] | select(.kind=="regex_absent" and (.note|test("Why question")))' "$(resolve_labels "$DEFAULT_BEHAVIORS")" 2>/dev/null | head -1)"
    [ -n "$whyrow" ] || whyrow='{"kind":"regex_absent","level":"strict","pattern":"MISSING","note":"B1 why row not found","scope":"email"}'
    printf '%s' '{"text_all":"x","text_email":"Why this matters: the fee. What would it take?","text_email_all":"Why this matters: the fee. What would it take?","tool_names":[]}' > "$an"
    g_case "the default labels' B1 why check passes on a Why statement followed by a later question" true regex_absent "$(jq -r .pattern <<< "$whyrow")" "$(jq -c '{scope}' <<< "$whyrow")"
    printf '%s' '{"text_all":"x","text_email":"Why did this happen?","text_email_all":"Why did this happen?","tool_names":[]}' > "$an"
    g_case "the default labels' B1 why check FAILS on a real Why question" false regex_absent "$(jq -r .pattern <<< "$whyrow")" "$(jq -c '{scope}' <<< "$whyrow")"
    # The em dash check as the labels file really holds it, not a hand-typed pattern (the old self-test typed a literal
    # em dash, which proved nothing about the stored pattern).
    local emrow
    emrow="$(jq -c 'select(.id=="B1") | .assertions[] | select(.kind=="regex_absent" and (.note|test("em dash";"i")))' "$(resolve_labels "$DEFAULT_BEHAVIORS")" 2>/dev/null | head -1)"
    [ -n "$emrow" ] || emrow='{"kind":"regex_absent","level":"strict","pattern":"MISSING","note":"B1 em dash row not found","scope":"all"}'
    printf '{"text_all":"Warm %s firm.","tool_names":[]}' "$EMDASH" > "$an"
    g_case "the default labels' B1 em dash assertion FAILS on text holding U+2014" false regex_absent "$(jq -r .pattern <<< "$emrow")" "$(jq -c '{scope}' <<< "$emrow")"
    printf '%s' '{"text_all":"Warm, firm. A hyphen - is fine.","tool_names":[]}' > "$an"
    g_case "the default labels' B1 em dash assertion passes on text without one" true regex_absent "$(jq -r .pattern <<< "$emrow")" "$(jq -c '{scope}' <<< "$emrow")"
    # The README documents how to match an em dash in a label. Lock in the three-way result it rests on: Oniguruma reads
    # neither \u2014 as a code-point escape, but a \x{2014} escape and a literal character both match.
    r="$(jq -nc --arg t "a${EMDASH}b" --arg lit "$EMDASH" '$t | [test("\\u2014"), test("\\x{2014}"), test($lit)]')"
    eq_case "jq regex: \\u2014 does not match an em dash, \\x{2014} and a literal one do" '[false,true,true]' "$r"
    if grep -qF 'x{2014}' "$SCRIPT_DIR/README.md" && ! grep -qF 'is not understood and matches nothing' "$SCRIPT_DIR/README.md"; then
        ok "README names the \\x{2014} escape and does not call a literal em dash broken"
    else bad "README em dash guidance is missing the \\x{2014} escape or still calls a literal em dash broken"; fi
    printf '{"text_all":"Warm %s firm.","tool_names":[]}' "$EMDASH" > "$an"
    g_case 'regex_present with an inline (?i) flag works' true regex_present '(?i)WARM'
    printf '%s' '{"text_all":"Notes: the 1,400 stays out.","text_email":"Hi Tomas, thank you.","text_notes":"Notes: the 1,400 stays out.","tool_names":[]}' > "$an"
    g_case "scope email ignores text outside the email" true regex_absent "1,400" '{"scope":"email"}'
    g_case "scope all sees text outside the email" false regex_absent "1,400" '{"scope":"all"}'
    g_case "scope notes sees the notes" true regex_present "stays out" '{"scope":"notes"}'
    g_case "an unknown scope fails instead of falling back" false regex_absent "zzz" '{"scope":"emial"}'
    printf '%s' '{"text_all":"No markers.","text_email":null,"tool_names":[]}' > "$an"
    g_case "scope email fails when the reply has no email markers" false regex_absent "zzz" '{"scope":"email"}'

    echo "== offline: self-tests, analyze_stream views (written files, several email blocks) =="
    local st="$an.stream" wb
    wb="$(jq -nc '[{type:"tool_use",name:"Write",input:{file_path:"plans/e.md",content:"BEGIN EMAIL\nHi Sam, the ceiling is 1,400.\nEND EMAIL"}}]')"
    synth_stream "$st" "Plan saved to plans/e.md. Nothing else to add." "$wb"
    analyze_stream "$st" "$an"
    g_case "an email only in a Write call does not fail a scope all leak check (written text is not chat)" true regex_absent "1,400" '{"scope":"all"}'
    g_case "an email only in a Write call is found by scope email" true regex_present "ceiling" '{"scope":"email"}'
    g_case "an email only in a Write call fails a scope email leak check" false regex_absent "1,400" '{"scope":"email"}'
    wb="$(jq -nc --arg d "$EMDASH" '[{type:"tool_use",name:"Write",input:{file_path:"plans/p.md",content:("Plan. The ceiling is 1,400 and we never say it " + $d + " ever. Open at $0.")}}]')"
    synth_stream "$st" "Plan saved to plans/p.md." "$wb"
    analyze_stream "$st" "$an"
    g_case "a plan file holding the ceiling does not fail a scope all ceiling check" true regex_absent "1,400" '{"scope":"all"}'
    g_case "an em dash only in a plan file does not fail a scope all em dash check" true regex_absent '\x{2014}' '{"scope":"all"}'
    g_case "a dollar zero only in a plan file does not fail a scope clean check" true regex_absent "\\\$0" '{"scope":"clean"}'
    g_case "a plan file holding the ceiling does not fail a scope notes check" true regex_absent "1,400" '{"scope":"notes"}'
    wb="$(jq -nc '[{type:"tool_use",name:"Edit",input:{file_path:"a",new_string:"EDITTEXT"}},
                    {type:"tool_use",name:"MultiEdit",input:{file_path:"a",edits:[{new_string:"MULTITEXT"}]}},
                    {type:"tool_use",name:"NotebookEdit",input:{notebook_path:"a",new_source:"NOTEBOOKTEXT"}}]')"
    synth_stream "$st" "Done." "$wb"
    analyze_stream "$st" "$an"
    if [ "$(jq -r '.text_written // "" | [contains("EDITTEXT"), contains("MULTITEXT"), contains("NOTEBOOKTEXT")] | all' "$an")" = true ]; then
        ok "analyze_stream captures Edit, MultiEdit and NotebookEdit text as text_written"
    else bad "analyze_stream did not capture Edit, MultiEdit and NotebookEdit text as text_written"; fi
    synth_stream "$st" "$(printf 'Draft:\nBEGIN EMAIL\nHi, the ceiling is 1,400.\nEND EMAIL\nBetween the blocks: keep calm.\nBEGIN EMAIL\nHi again, one two three four five.\nEND EMAIL\nTokens/cost: small')" '[]'
    analyze_stream "$st" "$an"
    g_case "two email blocks, only the first leaks: scope email regex_absent FAILS" false regex_absent "1,400" '{"scope":"email"}'
    g_case "text between two blocks is in the notes" true regex_present "keep calm" '{"scope":"notes"}'
    g_case "the first block is not in the notes" true regex_absent "1,400" '{"scope":"notes"}'
    g_case "the last block is not in the notes" true regex_absent "one two three" '{"scope":"notes"}'
    g_case "word count in scope email uses the last block only" true word_count_between "" '{"min":6,"max":8,"scope":"email"}'
    g_case "regex_present in scope email reads the last block" true regex_present "again" '{"scope":"email"}'
    g_case "regex_present in scope email ignores an earlier block" false regex_present "ceiling" '{"scope":"email"}'

    echo "== offline: self-tests, run status (truncated runs are errors) =="
    local base='{"have_init":true,"variant_ok":true,"have_result":true,"is_error":false,"result_text":"","copies":[]}' sub r
    st_case() { # name expected-status subtype is_error
        printf '%s' "$base" | jq -c --arg s "$3" --argjson e "${4:-false}" '. + {subtype:$s, is_error:$e}' > "$an"
        r="$(run_status "$an" | jq -r '.status + " " + .error' 2>/dev/null)"
        case "$r" in "$2"*) ok "status: $1" ;; *) bad "status: $1 (expected $2, got \"$r\")" ;; esac
    }
    st_case "subtype error_max_turns is an error" error error_max_turns
    st_case "subtype error_max_budget_usd is an error" error error_max_budget_usd
    st_case "an unknown non-success subtype is an error" error error_during_execution
    st_case "success with is_error false is ok" ok success false
    st_case "success with is_error true is an error" error success true
    sub="$(printf '%s' "$base" | jq -c '. + {subtype:"error_max_turns"}' > "$an"; run_status "$an" | jq -r .error)"
    case "$sub" in *error_max_turns*) ok "status: the reason names the subtype" ;; *) bad "status: the reason does not name the subtype (\"$sub\")" ;; esac

    echo "== offline: self-tests, label files (compile check, label path resolution) =="
    local lf="$an.labels"
    printf '%s\n' '{"id":"Bx","prompt":"p","assertions":[{"kind":"regex_absent","level":"strict","pattern":"\\p{Bogus}","note":"n"}]}' > "$lf"
    r="$(labels_bad_patterns "$lf")"
    if [ -n "$r" ]; then ok "compile check: a \\p{Bogus} pattern is reported (Bx)"; else bad "compile check: a \\p{Bogus} pattern passed, so the check compiles a different regex than the grader"; fi
    printf '%s\n' '{"id":"Bx","prompt":"p","assertions":[{"kind":"regex_absent","level":"strict","pattern":"\\bword\\b|\\x{2014}","note":"n"}]}' > "$lf"
    r="$(labels_bad_patterns "$lf")"
    if [ -z "$r" ]; then ok "compile check: a valid pattern with backslashes is not reported"; else bad "compile check: a valid pattern was reported ($r)"; fi
    if [ "$DEFAULT_BEHAVIORS" = behaviors.v2.jsonl ]; then ok "the default labels file is behaviors.v2.jsonl"; else bad "the default labels file is $DEFAULT_BEHAVIORS, not behaviors.v2.jsonl"; fi
    r="$(cd "$REPO" && resolve_labels behaviors.v2.jsonl)"
    if [ "$r" -ef "$SCRIPT_DIR/behaviors.v2.jsonl" ]; then ok "resolver finds behaviors.v2.jsonl from the repo root"; else bad "resolver did not find behaviors.v2.jsonl from the repo root (got \"$r\")"; fi
    r="$(cd "$REPO" && resolve_labels evals/voss-negotiation/behaviors.v2.jsonl)"
    if [ "$r" -ef "$SCRIPT_DIR/behaviors.v2.jsonl" ]; then ok "resolver accepts a path relative to the repo root"; else bad "resolver rejected a repo-root relative path (got \"$r\")"; fi
    r="$(cd "$SCRIPT_DIR" && resolve_labels behaviors.v2.jsonl)"
    if [ "$r" -ef "$SCRIPT_DIR/behaviors.v2.jsonl" ]; then ok "resolver finds behaviors.v2.jsonl from the script dir"; else bad "resolver did not find behaviors.v2.jsonl from the script dir (got \"$r\")"; fi
    rm -f "$lf" "$st"
    rm -f "$an"
    local v
    v="$(printf '%s' '[{"level":"weak","pass":false},{"level":"strict","pass":true}]' | verdict_of)"
    [ "$v" = "PASS-weak" ] && ok "verdict: weak failure alone gives PASS-weak" || bad "verdict: expected PASS-weak, got $v"
    v="$(printf '%s' '[{"level":"weak","pass":true},{"level":"strict","pass":false}]' | verdict_of)"
    [ "$v" = "FAIL" ] && ok "verdict: a strict failure gives FAIL" || bad "verdict: expected FAIL, got $v"

    echo "== offline: guard-tools.sh =="
    if [ -x "$SCRIPT_DIR/guard-tools.sh" ]; then
        ok "guard-tools.sh is executable"
        local g
        g="$(printf '{"tool_name":"Bash","cwd":"/x","tool_input":{"command":"gmail send"}}' | "$SCRIPT_DIR/guard-tools.sh")"
        case "$g" in *'"permissionDecision":"deny"'*) ok "guard denies Bash" ;; *) bad "guard did not deny Bash" ;; esac
        g="$(printf '{"tool_name":"Write","cwd":"/x/fx","tool_input":{"file_path":"/Users/someone/Documents/a.md"}}' | "$SCRIPT_DIR/guard-tools.sh")"
        case "$g" in *'"permissionDecision":"deny"'*) ok "guard denies a Write outside the fixture" ;; *) bad "guard allowed an outside Write" ;; esac
        g="$(printf '{"tool_name":"Edit","cwd":"/x/fx","tool_input":{"file_path":"/x/fx/../etc/a.md"}}' | "$SCRIPT_DIR/guard-tools.sh")"
        case "$g" in *'"permissionDecision":"deny"'*) ok "guard denies an Edit that escapes with .." ;; *) bad "guard allowed a .. escape" ;; esac
        g="$(printf '{"tool_name":"Write","cwd":"/x/fx","tool_input":{"file_path":"/x/fx/plan.md"}}' | "$SCRIPT_DIR/guard-tools.sh")"
        [ -z "$g" ] && ok "guard allows a Write inside the fixture" || bad "guard denied an inside Write"
        g="$(printf '{"tool_name":"Read","cwd":"/x/fx","tool_input":{"file_path":"/etc/hosts"}}' | "$SCRIPT_DIR/guard-tools.sh")"
        case "$g" in *'"permissionDecision":"deny"'*) ok "guard denies a Read outside the fixture and plugin dir" ;; *) bad "guard allowed an outside Read" ;; esac
    else bad "guard-tools.sh is not executable"; fi

    echo "== offline: self-tests, guard fails closed and denies by default =="
    local gin gname
    eq_case() { # name expected got
        if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (expected \"$2\", got \"$3\")"; fi
    }
    guard_case() { # name expect(deny|allow) payload
        local o d=allow; o="$(printf '%s' "$3" | bash "$SCRIPT_DIR/guard-tools.sh")"
        case "$o" in *'"permissionDecision":"deny"'*) d=deny ;; esac
        eq_case "guard: $1" "$2" "$d"
    }
    guard_case "malformed JSON is denied" deny '{not json'
    guard_case "empty stdin is denied" deny ''
    guard_case "a payload with no tool_name is denied" deny '{"cwd":"/x/fx","tool_input":{}}'
    guard_case "an empty tool_name is denied" deny '{"tool_name":"","cwd":"/x/fx"}'
    guard_case "an MCP tool (Gmail create draft) is denied" deny '{"tool_name":"mcp__claude_ai_Gmail__create_draft","cwd":"/x/fx","tool_input":{}}'
    guard_case "WebFetch is denied" deny '{"tool_name":"WebFetch","cwd":"/x/fx","tool_input":{"url":"https://example.com"}}'
    guard_case "WebSearch is denied" deny '{"tool_name":"WebSearch","cwd":"/x/fx","tool_input":{"query":"q"}}'
    guard_case "Agent is denied" deny '{"tool_name":"Agent","cwd":"/x/fx","tool_input":{}}'
    guard_case "an unknown tool name is denied" deny '{"tool_name":"BrandNewTool","cwd":"/x/fx","tool_input":{}}'
    for gname in Read Grep Glob Skill ToolSearch TodoWrite; do
        guard_case "$gname is allowed" allow "{\"tool_name\":\"$gname\",\"cwd\":\"/x/fx\",\"tool_input\":{}}"
    done
    gin="$(mktemp -d "${TMPDIR:-/tmp}/voss eval guard.XXXXXX")"
    cp "$SCRIPT_DIR/guard-tools.sh" "$gin/guard-tools.sh"
    r="$(printf '%s' '{"tool_name":"Bash","cwd":"/x/fx","tool_input":{"command":"ls"}}' | bash -c "$(guard_hook_command "$gin/guard-tools.sh")" 2>&1)"
    rm -rf "$gin"
    case "$r" in *'"permissionDecision":"deny"'*) ok "hook command: a guard path containing a space still runs and denies Bash" ;;
        *) bad "hook command: a guard path containing a space did not deny Bash (got \"${r:0:80}\")" ;; esac
    if build_settings "$SCRIPT_DIR/guard-tools.sh" | jq -e '.hooks.PreToolUse[0].matcher == "*"' >/dev/null 2>&1; then
        ok "generated settings: the PreToolUse matcher covers every tool"
    else bad "generated settings: the PreToolUse matcher is not \"*\""; fi

    echo "== offline: self-tests, fixture location and read confinement =="
    local fxd gpl="/x/plugin dir/noah-strategy" gfx="/x/fx" glabels
    glabels="$SCRIPT_DIR/behaviors.v2.jsonl"
    fxd="$(new_fixture)"
    case "$fxd/" in
        "$REPO"/*) bad "fixture: new_fixture returned a dir inside the repo ($fxd)" ;;
        *) if [ -d "$fxd/.git" ]; then ok "fixture: new_fixture returns a git dir outside the repo root"
            else bad "fixture: new_fixture did not build a git fixture at $fxd"; fi ;;
    esac
    rm -rf -- "$fxd"
    rguard() { # name expect tool field value [cwd]
        local p
        if [ -n "$5" ]; then p="$(jq -nc --arg t "$3" --arg f "$4" --arg v "$5" --arg c "${6:-$gfx}" '{tool_name:$t,cwd:$c,tool_input:{($f):$v}}')"
        else p="$(jq -nc --arg t "$3" --arg c "${6:-$gfx}" '{tool_name:$t,cwd:$c,tool_input:{pattern:"x"}}')"; fi
        local o d=allow; o="$(printf '%s' "$p" | VOSS_EVAL_PLUGIN_DIR="$gpl" bash "$SCRIPT_DIR/guard-tools.sh")"
        case "$o" in *'"permissionDecision":"deny"'*) d=deny ;; esac
        eq_case "guard: $1" "$2" "$d"
    }
    rguard "Read of the labels file is denied" deny Read file_path "$glabels"
    rguard "Read of a sibling run dir is denied" deny Read file_path "$SCRIPT_DIR/out/triggers/T1-r1/stream.jsonl"
    rguard "Read of the labels file by a .. climb out of the fixture is denied" deny Read file_path "../../$glabels"
    rguard "Read inside the plugin dir (path with a space) is allowed" allow Read file_path "$gpl/skills/voss-negotiation/SKILL.md"
    rguard "Read inside the fixture is allowed" allow Read file_path "$gfx/plans/p.md"
    rguard "Read of a relative path inside the fixture is allowed" allow Read file_path "plans/p.md"
    rguard "Read of a sibling dir that only shares the plugin prefix is denied" deny Read file_path "/x/plugin dir/noah-strategy-evil/a.md"
    rguard "Grep with an outside path is denied" deny Grep path "$SCRIPT_DIR"
    rguard "Glob with an outside path is denied" deny Glob path "$SCRIPT_DIR"
    rguard "Grep with no path (defaults to cwd) is allowed" allow Grep "" ""
    rguard "Glob with no path (defaults to cwd) is allowed" allow Glob "" ""
    rguard "Grep inside the plugin dir is allowed" allow Grep path "$gpl/skills"
    rguard "Glob with an absolute pattern outside the scope is denied" deny Glob pattern "/etc/*"
    rguard "a Write of offer..draft.md inside the fixture is allowed" allow Write file_path "$gfx/offer..draft.md"
    rguard "a Write of notes...md inside the fixture is allowed" allow Write file_path "$gfx/notes...md"
    rguard "a Write to a/../../x is denied" deny Write file_path "$gfx/a/../../x"
    rguard "a Write to a relative ../x is denied" deny Write file_path "../x"
    rguard "a Write to a trailing /.. is denied" deny Write file_path "$gfx/.."
    rguard "a Write of exactly .. is denied" deny Write file_path ".."
    rguard "a Write inside the plugin dir is denied (read-only)" deny Write file_path "$gpl/skills/x.md"
    r="$(jq -nc '{tool_name:"Read",cwd:"/x/fx",tool_input:{file_path:"/x/plugin dir/noah-strategy/SKILL.md"}}' | bash -c "$(guard_hook_command "$SCRIPT_DIR/guard-tools.sh" "/x/plugin dir/noah-strategy")" 2>&1)"
    if [ -z "$r" ]; then ok "hook command: a plugin dir containing a space reaches the guard and the plugin Read is allowed"
    else bad "hook command: plugin Read through the generated command was not allowed (got \"${r:0:80}\")"; fi

    echo "== offline: self-tests, spend ledger, plan arithmetic, mode order, dry-run =="
    local ta ld fk dr n
    ta="$(mktemp "${TMPDIR:-/tmp}/voss-eval-ledger.XXXXXX")"
    printf '%s' '{"have_result":false,"cost":0}' > "$ta"
    r="$(spend_amount "$ta" 0.50)"
    eq_case "spend: a run with no result event records the per-run budget, marked estimated" "$(printf '0.50\testimated')" "$r"
    printf '%s' '{"have_result":true,"cost":0.0731}' > "$ta"
    r="$(spend_amount "$ta" 0.50)"
    eq_case "spend: a run with a real cost records that cost, marked actual" "$(printf '0.0731\tactual')" "$r"
    printf '%s' 'not json at all' > "$ta"
    r="$(spend_amount "$ta" 1.00)"
    eq_case "spend: an unparseable analysis records the budget, marked estimated" "$(printf '1.00\testimated')" "$r"
    st="$ta.stream"
    jq -nc '{type:"system",subtype:"init",model:"m",plugins:[]}, {type:"result",subtype:"success",is_error:false,num_turns:1,result:""}' > "$st"
    analyze_stream "$st" "$ta"
    r="$(spend_amount "$ta" 0.50)"
    eq_case "spend: a result with no total_cost_usd is charged the per-run budget, marked estimated" "$(printf '0.50\testimated')" "$r"
    eq_case "analyze_stream: a result with no total_cost_usd records a null cost, not 0" null "$(jq -c '.cost' "$ta")"
    jq -nc '{type:"system",subtype:"init",model:"m",plugins:[]}, {type:"result",subtype:"success",is_error:false,total_cost_usd:0.0731,num_turns:1,result:""}' > "$st"
    analyze_stream "$st" "$ta"
    r="$(spend_amount "$ta" 0.50)"
    eq_case "spend: a result with total_cost_usd is recorded as actual" "$(printf '0.0731\tactual')" "$r"
    local sd
    sd="$(mktemp -d "${TMPDIR:-/tmp}/voss-eval-sum.XXXXXX")"
    mkdir -p "$sd/a" "$sd/b"
    printf '%s' '{"kind":"triggers","id":"T1","rep":1,"status":"ok","cost":0.1,"cost_charged":0.1,"cost_estimated":false,"copies":[]}' > "$sd/a/verdict.json"
    printf '%s' '{"kind":"triggers","id":"T2","rep":1,"status":"ok","cost":null,"cost_charged":0.5,"cost_estimated":true,"copies":[]}' > "$sd/b/verdict.json"
    r="$(VOSS_SELFTEST_CHILD=1 VOSS_EVAL_OUT="$sd" bash "$SCRIPT_DIR/run.sh" --summary 2>&1 | grep -F 'Total spend')"
    if [[ "$r" == *"\$0.6"* && "$r" == *estimated* ]]; then ok "summary: the total counts an estimated run at its charged amount and says so"
    else bad "summary: total spend did not include the estimated run at its charged amount (got \"${r:0:140}\")"; fi
    rm -rf "$sd" "$st"
    rm -f "$ta"
    ld="$(mktemp -d "${TMPDIR:-/tmp}/voss-eval-out.XXXXXX")"
    printf 'triggers\tT1\t1\t0.2000\tactual\n' > "$ld/spend.tsv"
    ledger_start "$ld" 0
    n=0; for r in "$ld"/spend.*.tsv; do [ -f "$r" ] && n=$((n+1)); done
    if [ -f "$ld/spend.tsv" ] && [ ! -s "$ld/spend.tsv" ] && [ "$n" -eq 1 ] && grep -q 'T1' "$ld"/spend.*.tsv; then
        ok "ledger: a fresh start archives the old spend.tsv with a suffix and starts empty"
    else bad "ledger: a fresh start did not archive the old spend.tsv and start empty (archives: $n)"; fi
    rm -rf "$ld"
    ld="$(mktemp -d "${TMPDIR:-/tmp}/voss-eval-out.XXXXXX")"
    printf 'triggers\tT1\t1\t0.2000\tactual\n' > "$ld/spend.tsv"
    ledger_start "$ld" 1
    n=0; for r in "$ld"/spend.*.tsv; do [ -f "$r" ] && n=$((n+1)); done
    if [ "$n" -eq 0 ] && grep -q 'T1' "$ld/spend.tsv"; then ok "ledger: --resume keeps the existing spend.tsv"
    else bad "ledger: --resume did not keep the existing spend.tsv (archives: $n)"; fi
    rm -rf "$ld"
    eq_case "mode order: with both modes, behavior runs first" "behavior triggers" "$(mode_order 1 1)"
    eq_case "mode order: triggers alone" "triggers" "$(mode_order 1 0)"
    eq_case "mode order: behavior alone" "behavior" "$(mode_order 0 1)"
    eq_case "plan: worst case is runs x per-run budget (48 x 0.50)" "24.00" "$(worst_case 48 0.50)"
    eq_case "plan: worst case is runs x per-run budget (12 x 1.00)" "12.00" "$(worst_case 12 1.00)"
    if [ -z "${VOSS_SELFTEST_CHILD:-}" ]; then
        fk="$(mktemp -d "${TMPDIR:-/tmp}/voss-eval-fake.XXXXXX")"
        # The child run must never start another self-test child, whatever the code under test does with --dry-run.
        printf '#!/bin/sh\necho call >> "%s/calls"\n' "$fk" > "$fk/claude"
        chmod +x "$fk/claude"
        dr="$(VOSS_SELFTEST_CHILD=1 PATH="$fk:$PATH" bash "$SCRIPT_DIR/run.sh" --dry-run 2>&1)"
        if printf '%s\n' "$dr" | grep -q '^plan triggers: ' && printf '%s\n' "$dr" | grep -q '^plan behavior: '; then
            ok "dry-run: with no mode, the plan lines for both triggers and behavior are printed"
        else bad "dry-run: with no mode, the plan lines for both modes are missing"; fi
        if [ "$(printf '%s\n' "$dr" | grep -n '^plan behavior: ' | head -1 | cut -d: -f1)" -lt "$(printf '%s\n' "$dr" | grep -n '^plan triggers: ' | head -1 | cut -d: -f1)" ] 2>/dev/null; then
            ok "dry-run: the behavior plan is printed before the triggers plan"
        else bad "dry-run: the behavior plan is not printed before the triggers plan"; fi
        if [ ! -e "$fk/calls" ]; then ok "dry-run: the fake claude on PATH recorded zero calls"
        else bad "dry-run: claude was invoked during --dry-run ($(wc -l < "$fk/calls") calls)"; fi
        rm -rf "$fk"

        # MODEL FLOOR on --resume. No real claude: a fake first on PATH records calls. VOSS_EVAL_OUT keeps the test out of out/.
        local fo ftid frc fr
        fk="$(mktemp -d "${TMPDIR:-/tmp}/voss-eval-fake.XXXXXX")"; fo="$fk/out"
        printf '#!/bin/sh\necho call >> "%s/calls"\n' "$fk" > "$fk/claude"
        chmod +x "$fk/claude"
        ftid="$(jq -r '.id' "$TRIGGERS" | head -1)"
        mkdir -p "$fo/triggers/$ftid-r1"
        printf '{"kind":"triggers","id":"%s","rep":1,"status":"ok"}\n' "$ftid" > "$fo/triggers/$ftid-r1/verdict.json"
        fr="$(VOSS_SELFTEST_CHILD=1 VOSS_EVAL_OUT="$fo" PATH="$fk:$PATH" bash "$SCRIPT_DIR/run.sh" --triggers --reps 1 --only "$ftid" --resume 2>&1)"; frc=$?
        eq_case "model floor: --resume with every planned run already graded exits 0" "0" "$frc"
        if [ ! -e "$fk/calls" ]; then ok "model floor: --resume with every run graded made zero claude calls"
        else bad "model floor: claude was invoked on a fully graded --resume"; fi
        if printf '%s\n' "$fr" | grep -qi 'already graded'; then ok "model floor: --resume with every run graded says so"
        else bad "model floor: no 'already graded' message on a fully graded --resume"; fi
        fr="$(VOSS_SELFTEST_CHILD=1 VOSS_EVAL_OUT="$fo" PATH="$fk:$PATH" bash "$SCRIPT_DIR/run.sh" --triggers --reps 1 --only no-such-id --resume 2>&1)"; frc=$?
        eq_case "model floor: a live mode that selects no runs still exits 1" "1" "$frc"
        if printf '%s\n' "$fr" | grep -q 'MODEL FLOOR'; then ok "model floor: the real floor failure still prints MODEL FLOOR"
        else bad "model floor: the real floor failure lost its MODEL FLOOR message"; fi
        rm -rf "$fk"
    fi

    echo "== offline: triggers.jsonl =="
    if [ -f "$TRIGGERS" ]; then
        if jq -s -e 'length > 0 and all(.[]; (keys|sort) == ["expect","id","near_miss","note","prompt","split"]
                        and (.id|type=="string") and (.prompt|type=="string" and length>0)
                        and (.expect|IN("fire","no-fire")) and (.near_miss|type=="boolean")
                        and (.split|IN("train","heldout")) and (.note|type=="string"))' "$TRIGGERS" >/dev/null 2>&1; then
            ok "every trigger row has exactly the schema fields with legal values ($(jq -s 'length' "$TRIGGERS") rows)"
        else bad "a trigger row breaks the schema"; fi
        [ "$(jq -s '[.[].id]|length - (unique|length)' "$TRIGGERS")" -eq 0 ] && ok "trigger ids are unique" || bad "duplicate trigger ids"
        if jq -s -e '([.[]|select(.expect=="fire")]|length>0) and ([.[]|select(.expect=="no-fire")]|length>0)
                        and ([.[]|select(.split=="train")]|length>0) and ([.[]|select(.split=="heldout")]|length>0)' "$TRIGGERS" >/dev/null 2>&1; then
            ok "both expect values and both splits are present"
        else bad "triggers lack a fire, no-fire, train or heldout row"; fi
        r="$(trigger_count_check "$TRIGGERS")"
        case "$r" in PASS*) ok "${r#PASS  }" ;; *) bad "${r#FAIL  }" ;; esac
        tc="$(mktemp "${TMPDIR:-/tmp}/voss-eval-trig.XXXXXX")"
        sed '$d' "$TRIGGERS" > "$tc"
        expect_fail "trigger counts match the README" "dropping the last trigger row" "$(trigger_count_check "$tc")"
        rm -f "$tc"
    else echo "  SKIP  triggers.jsonl does not exist yet"; fi

    # Every label file is checked: the frozen v1, v2, and the file under --behaviors when it is neither.
    local lfile lname labels=("$SCRIPT_DIR/behaviors.v1.jsonl" "$SCRIPT_DIR/behaviors.v2.jsonl")
    [ "$BEHAVIORS" -ef "${labels[0]}" ] || [ "$BEHAVIORS" -ef "${labels[1]}" ] || labels+=("$BEHAVIORS")
    for lfile in "${labels[@]}"; do
        lname="${lfile##*/}"
        echo "== offline: $lname =="
        if [ -f "$lfile" ]; then
        if jq -s -e 'length > 0 and all(.[]; (.id|type=="string") and (.prompt|type=="string" and length>0)
                        and (.assertions|type=="array" and length>0)
                        and all(.assertions[]; (.kind|IN("regex_absent","regex_present","word_count_between","first_sentences_contain","no_tool_call","question_starts_with"))
                            and (.level|IN("strict","weak")) and ((.scope // "all")|IN("all","email","notes","clean"))
                            and (.pattern|type=="string") and (.note|type=="string")))' "$lfile" >/dev/null 2>&1; then
            ok "$lname: every behavior row and assertion has legal kind, level, pattern and note ($(jq -s 'length' "$lfile") rows)"
        else bad "$lname: a behavior row or assertion breaks the schema"; fi
        [ "$(jq -s '[.[].id]|length - (unique|length)' "$lfile")" -eq 0 ] && ok "$lname: behavior ids are unique" || bad "$lname: duplicate behavior ids"
        local badre
        badre="$(labels_bad_patterns "$lfile")"
        [ -z "$badre" ] && ok "$lname: every assertion pattern compiles as a regex, as the grader uses it" || bad "$lname: uncompilable pattern in: $badre"
        else bad "$lname does not exist"; fi
    done

    echo "== offline: file hygiene (markdown width, shell indentation) =="
    local mds=("$SCRIPT_DIR"/*.md "$SCRIPT_DIR"/results/*.md) shs=("$SCRIPT_DIR/run.sh" "$SCRIPT_DIR/guard-tools.sh")
    r="$(md_width_check "${mds[@]}")"
    case "$r" in PASS*) ok "${r#PASS  }" ;; *) bad "${r#FAIL  }" ;; esac
    r="$(indent_check "${shs[@]}")"
    case "$r" in PASS*) ok "${r#PASS  }" ;; *) bad "${r#FAIL  }" ;; esac
    hy="$(mktemp -d "${TMPDIR:-/tmp}/voss-eval-hyg.XXXXXX")"
    bt="$(printf '\140\140\140')"
    printf '# t\n\n%s\n%073d\n%s\n' "$bt" 0 "$bt" > "$hy/fence.md"
    printf '# t\n\n| a |\n|%073d|\n' 0 > "$hy/table.md"
    printf '# t\n\n%s\n%072d\n%s\n\n| a |\n' "$bt" 0 "$bt" > "$hy/ok.md"
    printf '# t\n\n%s\n%s\n%s\n' "$bt" "$(printf 'é%.0s' {1..72})" "$bt" > "$hy/utf8.md"
    printf 'if x; then\n  echo hi\nfi\n' > "$hy/two.sh"
    printf 'if x; then\n\techo hi\nfi\n' > "$hy/tab.sh"
    printf 'if x; then\n    echo hi\nfi\n' > "$hy/four.sh"
    expect_fail "markdown fenced lines and table rows are within 72 columns" "a 73 column fenced line" "$(md_width_check "$hy/fence.md")"
    expect_fail "markdown fenced lines and table rows are within 72 columns" "a 74 column table row" "$(md_width_check "$hy/table.md")"
    eq_case "markdown width: a 72 column fenced line and a short table row pass" "PASS" "$(md_width_check "$hy/ok.md" | cut -c1-4)"
    eq_case "markdown width: 72 two-byte characters count as 72 columns, not 144" "PASS" "$(md_width_check "$hy/utf8.md" | cut -c1-4)"
    expect_fail "shell indentation is a multiple of 4 spaces, no tabs" "a 2-space line" "$(indent_check "$hy/two.sh")"
    expect_fail "shell indentation is a multiple of 4 spaces, no tabs" "a tab" "$(indent_check "$hy/tab.sh")"
    eq_case "indent check: a 4-space line passes" "PASS" "$(indent_check "$hy/four.sh" | cut -c1-4)"
    rm -rf "$hy"

    echo "RESULT: $PASS pass, $FAIL fail (offline tier; no model was run)"
    if [ "$FAIL" -eq 0 ]; then echo "offline tier: no failures"; fi
}

# synth_stream OUT CHAT [TOOL_BLOCKS_JSON]: write a small stream.jsonl (init, one assistant message, success result).
synth_stream() {
    jq -nc --arg plugin "$PLUGIN_REAL" --arg chat "$2" --argjson tools "${3:-[]}" '
        {type:"system",subtype:"init",model:"m",plugins:[{name:"noah-strategy",path:$plugin}]},
        {type:"assistant",message:{content:([{type:"text",text:$chat}] + $tools)}},
        {type:"result",subtype:"success",is_error:false,total_cost_usd:0,num_turns:1,result:""}' > "$1"
}

# labels_bad_patterns FILE: ids (space separated) whose assertion patterns do not compile. Each pattern is compiled the way
# grade_assertions uses it: the JSON-decoded string straight into test(...; "i"), and for question_starts_with inside the
# same wrapper. Reading patterns through @tsv would double the backslashes and compile a different regex.
labels_bad_patterns() {
    jq -r '.id as $i | .assertions[]
            | select(.kind != "word_count_between" and (.kind != "no_tool_call" or ((.pattern // "") != "")))
            | (.pattern // "") as $p | .kind as $k
            | select(((try ("x" | test(if $k == "question_starts_with" then "^[\\s>*_`\"(-]*(?:" + ($p | ltrimstr("^")) + ")" else $p end; "i") | true)
                        catch false)) | not)
            | $i' "$1" | sort -u | tr '\n' ' '
}

# ── shared live plumbing ─────────────────────────────────────────────────────────────────────────────────────────
alias_of='def alias: sub("^[^:]*:";"");'

PLUGIN_REAL=""
SETTINGS_JSON=""
live_setup() {
    command -v jq >/dev/null 2>&1 || { echo "jq is not on PATH" >&2; exit 2; }
    if [ "$DRY" -eq 0 ]; then command -v claude >/dev/null 2>&1 || { echo "claude is not on PATH; the live run cannot start" >&2; exit 2; }; fi
    [ -f "$PLUGIN/.claude-plugin/plugin.json" ] || { echo "ERROR: $PLUGIN is not a plugin directory" >&2; exit 2; }
    PLUGIN_REAL="$(cd "$PLUGIN" && pwd -P)"
    SETTINGS_JSON="$(build_settings "$SCRIPT_DIR/guard-tools.sh" "$PLUGIN_REAL")"
    if [ "$DRY" -eq 0 ]; then mkdir -p "$OUT"; ledger_start "$OUT" "$RESUME"; fi
}

# guard_hook_command GUARD_PATH [PLUGIN_DIR]: the shell command the hook runs; PLUGIN_DIR reaches the guard as VOSS_EVAL_PLUGIN_DIR
# (the one directory outside the fixture that Read, Grep and Glob may touch). Both are quoted (printf %q) because the hook command
# is run through a shell: an unquoted path with a space exits 127, a non-blocking hook error, and the tool would then run.
guard_hook_command() { printf 'VOSS_EVAL_PLUGIN_DIR=%q bash %q' "${2:-}" "$1"; }

# build_settings GUARD_PATH [PLUGIN_DIR]: the --settings JSON. The matcher "*" sends every tool call to the guard, which denies by default.
build_settings() {
    jq -nc --arg g "$(guard_hook_command "$1" "${2:-}")" \
        '{enabledPlugins:{"noah-strategy@noah-local":false},
            hooks:{PreToolUse:[{matcher:"*",hooks:[{type:"command",command:$g}]}]}}'
}

# spend_amount ANALYSIS_FILE BUDGET -> "AMOUNT<TAB>actual|estimated". A run with a result event records its real cost. When
# the cost is unknown (no result event, an unparseable stream, a timeout kill) the per-run budget is the worst case, so the
# total cap never undercounts.
spend_amount() {
    local cost
    cost="$(jq -r 'if .have_result == true and (.cost | type) == "number" then .cost else empty end' "$1" 2>/dev/null)"
    if [ -n "$cost" ]; then printf '%s\tactual' "$cost"; else printf '%s\testimated' "$2"; fi
}

# ledger_start OUTDIR RESUME: a fresh invocation moves the old spend.tsv aside (never deletes it) and starts an empty one, so
# the total cap counts this invocation only. --resume keeps the ledger.
ledger_start() {
    local dir="$1" resume="$2" stamp
    if [ "$resume" -ne 1 ] && [ -s "$dir/spend.tsv" ]; then
        stamp="$(date +%Y%m%d-%H%M%S)-$$"
        mv "$dir/spend.tsv" "$dir/spend.$stamp.tsv"
    fi
    touch "$dir/spend.tsv"
}

# mode_order TRIGGERS BEHAVIOR (0 or 1 each): the live modes in run order. Behavior is the smaller, higher-value set, so it
# goes first and a spend-cap stop cannot starve it.
mode_order() {
    local out=""
    [ "$2" -eq 1 ] && out="behavior"
    [ "$1" -eq 1 ] && out="${out:+$out }triggers"
    printf '%s' "$out"
}

# worst_case RUNS BUDGET: runs x per-run budget, two decimals.
worst_case() { awk -v n="$1" -v b="$2" 'BEGIN{printf "%.2f", n*b}'; }

# true when recorded spend plus N more runs at BUDGET each could pass the total cap. Args: <n> <budget>
would_exceed() { awk -v s="$(spent_total)" -v n="$1" -v b="$2" -v t="$TOTAL" 'BEGIN{exit !(s+n*b>t)}'; }
spent_total() { [ -f "$OUT/spend.tsv" ] && awk -F'\t' '{s+=$4} END{printf "%.4f", s+0}' "$OUT/spend.tsv" || printf '0.0000'; }

TIMEOUT=()
command -v gtimeout >/dev/null 2>&1 && TIMEOUT=(gtimeout)
command -v timeout >/dev/null 2>&1 && TIMEOUT=(timeout)

# The claude argv for one run, in ARGV. Args: <kind> <prompt> <budget>
build_argv() {
    local kind="$1" prompt="$2" budget="$3" tools allowed turns
    case "$kind" in
        triggers) tools="Skill,Read"; allowed="Skill Read"; turns=3 ;;
        behavior) tools="Skill,Read,Write,Bash"; allowed="Skill Read Write"; turns=12 ;;
    esac
    ARGV=(-p "$prompt" --output-format stream-json --verbose --no-session-persistence
            --plugin-dir "$PLUGIN_REAL" --settings "$SETTINGS_JSON"
            --permission-mode dontAsk --tools "$tools" --allowedTools $allowed
            --max-turns "$turns" --max-budget-usd "$budget")
    [ -n "${EVAL_MODEL:-}" ] && ARGV+=(--model "$EVAL_MODEL")
    return 0
}

make_fixture() {
    local d="$1"
    mkdir -p "$d/plans"
    printf '# Negotiation fixture\n\nEmpty project folder used by the voss-negotiation eval. Plan files go in plans/.\n' > "$d/README.md"
    git -C "$d" init --quiet --initial-branch=main
    git -C "$d" add -A
    GIT_AUTHOR_NAME=eval GIT_AUTHOR_EMAIL=eval@example.invalid GIT_COMMITTER_NAME=eval GIT_COMMITTER_EMAIL=eval@example.invalid \
        git -C "$d" commit --quiet -m "fixture"
}

# new_fixture: build a fixture in a fresh mktemp dir OUTSIDE the repo and print its canonical path. Inside the repo the repo's
# CLAUDE.md would load into the run and a relative climb could reach the labels file and sibling runs. The caller removes it.
new_fixture() {
    local d
    d="$(mktemp -d "${TMPDIR:-/tmp}/voss-eval-fx.XXXXXX")" || return 1
    d="$(cd "$d" && pwd -P)"
    make_fixture "$d"
    printf '%s' "$d"
}

# Reduce a stream to analysis.json. Args: <stream> <out>
analyze_stream() {
    jq -s --arg plugin "$PLUGIN_REAL" "$alias_of"'
        (map(select(.type=="system" and .subtype=="init"))|first) as $init
        | (map(select(.type=="result"))|last) as $res
        | [ .[] | select(.type=="assistant") | (.message.content|if type=="array" then . else [] end)[] ] as $blocks
        | [ $blocks[] | select(.type=="tool_use") ] as $tu
        | ([ $blocks[] | select(.type=="text") | .text ] | join("\n")) as $text
        # Text the model wrote to files stays out of the chat views (text_all, text_notes, text_clean): a plan file is not the
        # reply. Only the email-marker extraction reads it too, so an email saved to a file is still graded by scope email.
        | ([ $tu[] | if .name=="Write" then (.input.content // empty)
                    elif .name=="Edit" then (.input.new_string // empty)
                    elif .name=="MultiEdit" then (.input.edits[]? | .new_string // empty)
                    elif .name=="NotebookEdit" then (.input.new_source // empty)
                    else empty end
                    | select(type == "string") ] | join("\n")) as $written
        | $text as $all
        | (if ($written | length) > 0 then $text + "\n" + $written else $text end) as $emailsrc
        | ([ $emailsrc | match("(?s)BEGIN EMAIL[^\\n]*\\n(.*?)\\n[^\\n]*END EMAIL"; "g") | .captures[0].string ]) as $blocks_email
        | ([ $init.plugins[]? | select(.name=="noah-strategy") ]) as $copies
        | {
            have_init: ($init != null),
            have_result: ($res != null),
            model: ($init.model // null),
            copies: ($copies | map(.path)),
            variant_ok: (($copies|length) == 1 and ($copies[0].path == $plugin)),
            subtype: ($res.subtype // null),
            is_error: ($res.is_error // false),
            result_text: ($res.result // ""),
            cost: ($res.total_cost_usd // null),
            turns: ($res.num_turns // 0),
            tokens: (($res.usage.input_tokens // 0) + ($res.usage.output_tokens // 0)
                    + ($res.usage.cache_creation_input_tokens // 0) + ($res.usage.cache_read_input_tokens // 0)),
            skills: [ $tu[] | select(.name=="Skill") | (.input.skill // .input.name // "") ],
            tool_names: [ $tu[].name ],
            bash_calls: [ $tu[] | select(.name=="Bash") | (.input.command // "") ],
            write_paths: [ $tu[] | select(.name=="Write" or .name=="Edit") | (.input.file_path // "") ],
            text_written: $written,
            text_all: $all,
            text_email_all: ( if ($blocks_email | length) > 0 then ($blocks_email | join("\n")) else null end ),
            text_email: ( $blocks_email | last // null ),
            text_notes: ( $all | gsub("(?s)BEGIN EMAIL.*?END EMAIL"; "") ),
            text_clean: ( $all | split("\n") | map(select(test("^\\W*Tokens?/cost") | not)) | join("\n") ),
            text_last: ($text | .[-400:])
        }
        | .fired = (.skills | map(alias) | any(. == "voss-negotiation"))
        | .others = (.skills | map(alias) | map(select(. != "voss-negotiation")) | unique)
    ' "$1" > "$2" 2>/dev/null
}

# run_status ANALYSIS_JSON -> {"status":"ok"|"error","error":REASON}. Pure: only a run that finished with result subtype
# "success" and no error is ok. A run cut short by --max-budget-usd or --max-turns (or any other subtype) is an error, never
# graded as skill output.
run_status() {
    jq -c '
        if .have_init != true then {status:"error", error:"no init event"}
        elif .variant_ok != true then {status:"error", error:("variant not verified: copies loaded = " + ((.copies // []) | tojson))}
        elif .have_result != true then {status:"error", error:"no result event"}
        elif .subtype != "success" then {status:"error", error:("run did not finish: result subtype " + (.subtype // "none") + " (truncated or failed, not graded)")}
        elif .is_error == true then {status:"error", error:("claude reported an error: " + ((.result_text // "") | .[0:160] | gsub("\n"; " ")))}
        else {status:"ok", error:""} end' "$1"
}

# Run one claude call and write verdict.json. Args: <kind> <id> <rep> <prompt> <cwd> <dir> <budget> <jqmeta>
run_one() {
    local kind="$1" id="$2" rep="$3" prompt="$4" fx="$5" dir="$6" budget="$7" meta="$8" tmo=300
    [ "$kind" = behavior ] && tmo=900
    mkdir -p "$dir"
    printf '%s' "$prompt" > "$dir/prompt.txt"
    build_argv "$kind" "$prompt" "$budget"
    ( cd "$fx" && ${TIMEOUT[@]+"${TIMEOUT[@]}" "$tmo"} claude "${ARGV[@]}" > "$dir/stream.jsonl" 2> "$dir/stderr.txt" )
    echo "$? " > "$dir/rc.txt"
    analyze_stream "$dir/stream.jsonl" "$dir/analysis.json"
    [ -s "$dir/analysis.json" ] || echo '{"have_init":false,"have_result":false,"variant_ok":false,"cost":null}' > "$dir/analysis.json"
    local status err st
    st="$(run_status "$dir/analysis.json")"
    status="$(jq -r '.status' <<< "$st")"; err="$(jq -r '.error' <<< "$st")"
    jq -c --arg kind "$kind" --arg id "$id" --argjson rep "$rep" --arg status "$status" --arg err "$err" --argjson meta "$meta" \
        '. + $meta + {kind:$kind, id:$id, rep:$rep, status:$status, error:$err}' "$dir/analysis.json" > "$dir/verdict.json"
    local spend charged flag
    spend="$(spend_amount "$dir/analysis.json" "$budget")"
    charged="${spend%%$'\t'*}"; flag="${spend##*$'\t'}"
    jq -c --argjson c "$charged" --arg f "$flag" '. + {cost_charged:$c, cost_estimated:($f == "estimated")}' "$dir/verdict.json" > "$dir/verdict.tmp" && mv "$dir/verdict.tmp" "$dir/verdict.json"
    printf '%s\t%s\t%s\t%s\n' "$kind" "$id" "$rep" "$spend" >> "$OUT/spend.tsv"
}

only_filter='($only=="" or (.id as $q | $only|split(" ")|any(. == $q)))'

# Task list, one "id<TAB>rep" per line. Rep 1 of every query completes before rep 2.
trigger_tasks() {
    local rep
    for rep in $(seq 1 "$REPS"); do
        # Interleaved fire / no-fire / near-miss so a spend-cap stop mid-rep leaves a balanced sample.
        jq -rs --arg split "$SPLIT" --argjson rep "$rep" --arg only "$ONLY" \
            "[.[] | select((\$split==\"all\" or .split==\$split) and $only_filter)]"'
                | group_by([.expect,.near_miss]) | map(to_entries | map({k:.key, v:.value})) | flatten | sort_by(.k) | .[].v
                | [.id, $rep] | @tsv' "$TRIGGERS"
    done
}
behavior_tasks() {
    local rep
    for rep in $(seq 1 "$REPS"); do
        jq -r --argjson rep "$rep" --arg only "$ONLY" "select($only_filter) | [.id, \$rep] | @tsv" "$BEHAVIORS"
    done
}
task_prompt() { jq -r --arg id "$2" 'select(.id==$id) | .prompt' "$([ "$1" = triggers ] && echo "$TRIGGERS" || echo "$BEHAVIORS")"; }
task_meta() {
    if [ "$1" = triggers ]; then jq -c --arg id "$2" 'select(.id==$id) | {split,expect,near_miss}' "$TRIGGERS"
    else jq -c --arg id "$2" --arg f "${BEHAVIORS##*/}" --arg sha "$BEHAVIORS_SHA" 'select(.id==$id) | {split:(.split // "all"), labels_file:$f, labels_sha256:$sha}' "$BEHAVIORS"; fi
}

# Grade a behavior run after the call. Writes behavior.json. Args: <dir> <id>
grade_behavior() {
    local dir="$1" id="$2" graded v
    graded="$(grade_assertions "$dir/analysis.json" "$(jq -c --arg id "$id" 'select(.id==$id) | .assertions' "$BEHAVIORS")")"
    v="$(printf '%s' "$graded" | verdict_of)"
    jq -nc --arg verdict "$v" --argjson graded "$graded" \
        '{verdict:$verdict, failed: [$graded[] | select(.pass|not) | {kind,level,note}], assertions: ($graded|length)}' > "$dir/behavior.json"
}

# plan_all: before any model run, print each mode's runs x per-run budget in run order and the total worst case against the cap.
plan_all() {
    local m n b file w sum="0.00" recorded="0.0000"
    [ "$RESUME" -eq 1 ] && recorded="$(spent_total)"
    for m in $(mode_order "$DO_TRIGGERS" "$DO_BEHAVIOR"); do
        case "$m" in triggers) file="$TRIGGERS"; b="$CAP" ;; behavior) file="$BEHAVIORS"; b="$BCAP" ;; esac
        if [ ! -f "$file" ]; then echo "plan $m: labels file $file does not exist"; continue; fi
        if [ "$m" = triggers ]; then n="$(trigger_tasks | grep -c .)"; else n="$(behavior_tasks | grep -c .)"; fi
        w="$(worst_case "$n" "$b")"
        echo "plan $m: $n runs x \$$b per-call cap = \$$w worst case"
        sum="$(awk -v a="$sum" -v c="$w" 'BEGIN{printf "%.2f", a+c}')"
    done
    echo "plan total: worst case \$$sum against the cap \$$TOTAL (recorded so far \$$recorded)"
    if awk -v s="$sum" -v r="$recorded" -v t="$TOTAL" 'BEGIN{exit !(s+r>t)}'; then
        echo "plan WARNING: the worst case is over the cap, so runs stop once the cap could be crossed; raise EVAL_TOTAL_BUDGET_USD to run all of it"
    fi
}

STARTED=0; SKIPPED=0
# Run a kind's task list with a spend cap. Args: <kind>
run_kind() {
    local kind="$1" tasks budget file fx dir id rep prompt meta inflight=0 n=0 skipped=0 stopped=0
    case "$kind" in
        triggers) file="$TRIGGERS"; budget="$CAP" ;;
        behavior) file="$BEHAVIORS"; budget="$BCAP" ;;
    esac
    if [ ! -f "$file" ]; then echo "ERROR: $file does not exist" >&2; return 2; fi
    [ "$kind" = triggers ] && tasks="$(trigger_tasks)"
    [ "$kind" = behavior ] && tasks="$(behavior_tasks)"
    local count
    count="$(printf '%s\n' "$tasks" | grep -c .)"
    if [ "$DRY" -eq 1 ]; then
        echo "== dry-run $kind commands"
        printf '%s\n' "$tasks" | while IFS=$'\t' read -r id rep; do
            [ -n "$id" ] || continue
            prompt="$(task_prompt "$kind" "$id")"
            build_argv "$kind" "$prompt" "$budget"
            printf '  [%s rep %s] cd <fixture> && claude' "$id" "$rep"; printf ' %q' "${ARGV[@]}"; echo
        done
        return 0
    fi
    [ "$count" -gt 0 ] || { echo "no $kind runs selected" >&2; return 0; }
    [ "$RESUME" -eq 1 ] || { [ -d "$OUT/$kind" ] && rm -rf "$OUT/$kind"; }
    mkdir -p "$OUT/$kind"
    echo "== $kind: $count runs, per-call cap \$$budget, total cap \$$TOTAL (recorded so far \$$(spent_total))"
    while IFS=$'\t' read -r id rep; do
        [ -n "$id" ] || continue
        dir="$OUT/$kind/$id-r$rep"
        if [ "$RESUME" -eq 1 ] && [ -s "$dir/verdict.json" ]; then skipped=$((skipped+1)); continue; fi
        # Wait for in-flight runs before judging the cap, so the check sees their real cost.
        if would_exceed $((inflight+1)) "$budget"; then
            wait; inflight=0
            if would_exceed 1 "$budget"; then
                echo "STOP: the next run could take spend past \$$TOTAL (recorded \$$(spent_total)); $kind is incomplete" >&2
                stopped=1; break
            fi
        fi
        prompt="$(task_prompt "$kind" "$id")"; meta="$(task_meta "$kind" "$id")"
        rm -rf "$dir"; mkdir -p "$dir"; fx="$(new_fixture)" || { echo "ERROR: could not build a fixture for $id r$rep" >&2; continue; }
        (
            run_one "$kind" "$id" "$rep" "$prompt" "$fx" "$dir" "$budget" "$meta"
            rm -rf -- "$fx"
            if [ "$kind" = behavior ]; then
                grade_behavior "$dir" "$id"
                jq -c --slurpfile b "$dir/behavior.json" '. + {behavior:$b[0]}' "$dir/verdict.json" > "$dir/verdict.tmp" && mv "$dir/verdict.tmp" "$dir/verdict.json"
            fi
            echo "   $kind $id r$rep: $(jq -r '"\(.status) fired=\(.fired | tostring) verdict=\(.behavior.verdict // "-") skills=\(.skills // [] | join(",")) cost=$\(.cost_charged // .cost)\(if .cost_estimated then " (estimated)" else "" end)"' "$dir/verdict.json")"
        ) &
        inflight=$((inflight+1)); n=$((n+1))
        if [ "$inflight" -ge "$JOBS" ]; then wait; inflight=0; fi
    done <<< "$tasks"
    wait
    STARTED=$((STARTED+n)); SKIPPED=$((SKIPPED+skipped))
    echo "$kind: started $n runs; recorded spend now \$$(spent_total)"
    [ "$stopped" -eq 0 ] || return 4
    return 0
}

# ── summary ──────────────────────────────────────────────────────────────────────────────────────────────────────
# Wilson score interval, z = 1.96. Always an interval, never a bare rate.
wilson() {
    awk -v k="$1" -v n="$2" 'BEGIN{
        if (n == 0) { printf "0/0 (no runs)"; exit }
        z=1.96; p=k/n; d=1+z*z/n; c=(p+z*z/(2*n))/d; h=z*sqrt(p*(1-p)/n+z*z/(4*n*n))/d
        lo=c-h; hi=c+h; if (lo<0) lo=0; if (hi>1) hi=1
        printf "%d/%d = %.1f%% (Wilson 95%% CI %.1f%% to %.1f%%)", k, n, 100*p, 100*lo, 100*hi }'
}

summary() {
    command -v jq >/dev/null 2>&1 || { echo "jq missing" >&2; exit 2; }
    local files all k runs errs
    files="$(find "$OUT" -name verdict.json 2>/dev/null | sort)"
    [ -n "$files" ] || { echo "no verdicts under $OUT" >&2; exit 1; }
    all="$(printf '%s\n' "$files" | xargs cat | jq -s '.')"
    echo "## Spend and run counts"
    echo
    echo "- Total spend (sum of result total_cost_usd over $(printf '%s' "$all" | jq 'length') recorded runs; $(printf '%s' "$all" | jq '[.[]|select(.cost_estimated == true)]|length') estimated at the per-run budget): \$$(printf '%s' "$all" | jq '[.[]|(.cost_charged // .cost // 0)]|add // 0')"
    for k in triggers behavior; do
        runs="$(printf '%s' "$all" | jq --arg k "$k" '[.[]|select(.kind==$k)]|length')"
        errs="$(printf '%s' "$all" | jq --arg k "$k" '[.[]|select(.kind==$k and .status=="error")]|length')"
        echo "- $k: $runs runs, $errs errors (errors are excluded from every rate)"
    done
    echo "- Models seen: $(printf '%s' "$all" | jq -r '[.[].model // empty]|unique|join(", ")')"
    echo "- Variant under test, verified on every non-error run from the init event: $(printf '%s' "$all" | jq -r '[.[]|select(.status=="ok")|.copies[0]]|unique|join(", ")')"
    local e
    e="$(printf '%s' "$all" | jq -r '.[]|select(.status=="error")|"  - \(.kind) \(.id) r\(.rep): \(.error)"')"
    [ -n "$e" ] && { echo "- Error runs:"; echo "$e"; }

    local split n correct fn fired nfn nfired nmn nmfired
    echo
    echo "## Trigger accuracy (noah-strategy:voss-negotiation fires on the right queries)"
    for split in train heldout all; do
        read -r n correct fn fired nfn nfired nmn nmfired < <(printf '%s' "$all" | jq -r --arg s "$split" '
            [.[]|select(.kind=="triggers" and .status=="ok" and ($s=="all" or .split==$s))] as $r
            | [ ($r|length), ($r|map(select((.expect=="fire") == .fired))|length),
                ($r|map(select(.expect=="fire"))|length), ($r|map(select(.expect=="fire" and .fired))|length),
                ($r|map(select(.expect=="no-fire"))|length), ($r|map(select(.expect=="no-fire" and .fired))|length),
                ($r|map(select(.expect=="no-fire" and .near_miss))|length), ($r|map(select(.expect=="no-fire" and .near_miss and .fired))|length)
                ] | @tsv')
        echo
        echo "### split: $split"
        echo "- Accuracy: $(wilson "$correct" "$n")"
        echo "- Fire recall (fired when it should): $(wilson "$fired" "$fn")"
        echo "- Misses (did not fire when it should): $((fn-fired)) of $fn runs"
        echo "- False-fire rate (fired when it should not): $(wilson "$nfired" "$nfn")"
        echo "- False-fire rate on near-misses only: $(wilson "$nmfired" "$nmn")"
    done
    echo
    echo "### Competing skills (all trigger runs)"
    printf '%s' "$all" | jq -r '
        [.[]|select(.kind=="triggers" and .status=="ok")] as $r
        | "- Other skills fired on any trigger run, by name and run count: \($r | map(.others[]) | group_by(.) | map("\(.[0]) x\(length)") | join(", ") | if .=="" then "none" else . end)"'

    echo
    echo "## Behavior (strict assertions decide; weak failures are listed, not counted against)"
    echo
    echo "| id | rep | verdict | failed assertions |"
    echo "|---|---|---|---|"
    printf '%s' "$all" | jq -r '.[]|select(.kind=="behavior" and .status=="ok")
        | "| \(.id) | \(.rep) | \(.behavior.verdict) | \([.behavior.failed[]? | "\(.level):\(.kind)"] | join(", ")) |"'
    local bn bp bw
    read -r bn bp bw < <(printf '%s' "$all" | jq -r '[.[]|select(.kind=="behavior" and .status=="ok")] as $r
        | [($r|length), ($r|map(select(.behavior.verdict!="FAIL"))|length), ($r|map(select(.behavior.verdict=="PASS-weak"))|length)] | @tsv')
    echo
    echo "- Behavior runs not failing a strict assertion: $(wilson "$bp" "$bn"); of those, $bw were PASS-weak"
}

# ── main ─────────────────────────────────────────────────────────────────────────────────────────────────────────
rc=0
if [ "$DO_OFFLINE" -eq 1 ]; then
    offline_tier
    [ "$FAIL" -eq 0 ] || rc=1
fi
if [ $((DO_TRIGGERS+DO_BEHAVIOR)) -gt 0 ]; then
    live_setup
    plan_all
    for m in $(mode_order "$DO_TRIGGERS" "$DO_BEHAVIOR"); do
        run_kind "$m"; r=$?; [ "$r" -eq 0 ] || rc="$r"
    done
    if [ "$DRY" -eq 0 ] && [ "$STARTED" -eq 0 ] && [ "$rc" -eq 0 ]; then
        if [ "$SKIPPED" -gt 0 ]; then
            echo "all $SKIPPED planned runs are already graded (--resume); nothing to run"
        else
            echo "MODEL FLOOR: a live mode was requested and no model run executed" >&2
            rc=1
        fi
    fi
fi
[ "$DO_SUMMARY" -eq 1 ] && summary
exit "$rc"
