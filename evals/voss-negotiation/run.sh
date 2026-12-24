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
#     --behavior     runs behaviors.jsonl, then grades each row's assertions against the reply (see below).
#     --summary      print markdown results tables computed from out/ (spends nothing)
#     --dry-run      with a live mode: print every claude command and the planned spend, run nothing
#
#   OPTIONS
#     --split train|heldout|all   which trigger split to run (default all). Score a description rewrite on train only.
#     --reps N                    repetitions per query (default 2). Rep 1 of every query completes before rep 2 starts,
#                                 so a spend-cap stop leaves a balanced sample.
#     --only ID[,ID...]           restrict to these query ids
#     --behaviors FILE            behavior labels to run (default behaviors.jsonl, the v1 labels; use behaviors.v2.jsonl for v2).
#                                 The file name and sha256 are written into every verdict.
#     --plugin-dir PATH           the noah-strategy copy UNDER TEST (default: <this checkout>/noah-strategy)
#     --jobs N                    parallel claude processes (default 4)
#     --resume                    keep out/<mode>/ and skip runs that already have a verdict (default: start clean)
#
# ENVIRONMENT
#     EVAL_MAX_BUDGET_USD       per-call cap for trigger runs (default 0.50)
#     EVAL_BEHAVIOR_BUDGET_USD  per-call cap for behavior runs (default 1.00)
#     EVAL_TOTAL_BUDGET_USD     total cap across everything recorded in out/spend.tsv (default 12.00). A run that could
#                               take the total past it is not started.
#     EVAL_MODEL                --model value; default is whatever claude defaults to, and the init event records it.
#
# ROW SCHEMAS
#     triggers.jsonl   {id, prompt, expect: fire|no-fire, near_miss: bool, split: train|heldout, note}
#     behaviors.jsonl  {id, prompt, assertions: [{kind, level: strict|weak, pattern, note, [min], [max], [n]}], ...}
#   Assertion kinds, graded against all assistant text of the run (tool-call kinds against the transcript), case-insens.:
#     regex_absent            the regex pattern matches nowhere
#     regex_present           the regex pattern matches somewhere
#     word_count_between      word count within [min,max]; or pattern "MIN-MAX" / "MIN,MAX" when min/max are absent
#     first_sentences_contain pattern matches inside the first n sentences (n defaults to 2)
#     no_tool_call            no tool_use other than Skill and Read; with a pattern, no tool whose name matches it
#     question_starts_with    at least one question, and every question starts with the regex pattern (^ optional)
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
# Write/Edit are confined to the run's fixture directory. Permissions are passed by flags only. Nothing is ever sent.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="${PLUGINS_EVAL_REPO:-$(cd "$SCRIPT_DIR/../.." && pwd)}"
if [ ! -f "$REPO/build-plugins.sh" ]; then
    echo "ERROR: REPO does not look like the claude-plugins checkout: $REPO" >&2
    exit 2
fi

OUT="$SCRIPT_DIR/out"
TRIGGERS="$SCRIPT_DIR/triggers.jsonl"
BEHAVIORS="$SCRIPT_DIR/behaviors.jsonl"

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
        -h|--help)    sed -n '2,52p' "$0"; exit 0 ;;
        *)            echo "unknown flag: $1" >&2; exit 2 ;;
    esac
    shift
done
BEHAVIORS_SHA="$([ -f "$BEHAVIORS" ] && shasum -a 256 "$BEHAVIORS" | cut -d" " -f1)"
case "$SPLIT" in train|heldout|all) ;; *) echo "--split must be train, heldout or all" >&2; exit 2 ;; esac
case "$REPS$JOBS" in *[!0-9]*|"") echo "--reps and --jobs must be integers" >&2; exit 2 ;; esac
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
      def sents: [ splits("(?<=[.!?])\\s+|\\n+") | select(length > 0) ];
      . as $an | (.tool_names // []) as $tools   # scope picks a view: text_all, text_email, text_notes or text_clean (unknown or missing view fails)
      | [ $as[] | . as $a | ($a.pattern // "") as $p | ([ $p | scan("[0-9]+") | tonumber ]) as $nums
          | ($an["text_" + ($a.scope // "all")]) as $t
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
                          ($t | sents | map(select(test("\\?\\s*$")))) as $q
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
    printf '{"text_all":"Warm %s firm.","tool_names":[]}' "$EMDASH" > "$an"
    g_case 'regex_absent with an escaped — catches a real em dash' false regex_absent '—'
    g_case 'regex_present with an inline (?i) flag works' true regex_present '(?i)WARM'
    printf '%s' '{"text_all":"Notes: the 1,400 stays out.","text_email":"Hi Tomas, thank you.","text_notes":"Notes: the 1,400 stays out.","tool_names":[]}' > "$an"
    g_case "scope email ignores text outside the email" true regex_absent "1,400" '{"scope":"email"}'
    g_case "scope all sees text outside the email" false regex_absent "1,400" '{"scope":"all"}'
    g_case "scope notes sees the notes" true regex_present "stays out" '{"scope":"notes"}'
    g_case "an unknown scope fails instead of falling back" false regex_absent "zzz" '{"scope":"emial"}'
    printf '%s' '{"text_all":"No markers.","text_email":null,"tool_names":[]}' > "$an"
    g_case "scope email fails when the reply has no email markers" false regex_absent "zzz" '{"scope":"email"}'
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
        [ -z "$g" ] && ok "guard leaves Read alone" || bad "guard blocked a Read"
    else bad "guard-tools.sh is not executable"; fi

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
    else echo "  SKIP  triggers.jsonl does not exist yet"; fi

    echo "== offline: behaviors.jsonl =="
    if [ -f "$BEHAVIORS" ]; then
        if jq -s -e 'length > 0 and all(.[]; (.id|type=="string") and (.prompt|type=="string" and length>0)
                      and (.assertions|type=="array" and length>0)
                      and all(.assertions[]; (.kind|IN("regex_absent","regex_present","word_count_between","first_sentences_contain","no_tool_call","question_starts_with"))
                            and (.level|IN("strict","weak")) and ((.scope // "all")|IN("all","email","notes","clean"))
                            and (.pattern|type=="string") and (.note|type=="string")))' "$BEHAVIORS" >/dev/null 2>&1; then
            ok "every behavior row and assertion has legal kind, level, pattern and note ($(jq -s 'length' "$BEHAVIORS") rows)"
        else bad "a behavior row or assertion breaks the schema"; fi
        [ "$(jq -s '[.[].id]|length - (unique|length)' "$BEHAVIORS")" -eq 0 ] && ok "behavior ids are unique" || bad "duplicate behavior ids"
        local badre
        badre="$(jq -r '.id as $i | .assertions[] | select(.kind != "word_count_between" and .kind != "no_tool_call") | [$i, .pattern] | @tsv' "$BEHAVIORS" \
            | while IFS=$'\t' read -r i p; do jq -n -e --arg p "$p" '"x"|test($p;"i")|true' >/dev/null 2>&1 || printf '%s ' "$i"; done)"
        [ -z "$badre" ] && ok "every assertion pattern compiles as a regex" || bad "uncompilable pattern in: $badre"
    else echo "  SKIP  behaviors.jsonl does not exist yet"; fi

    echo "RESULT: $PASS pass, $FAIL fail (offline tier; no model was run)"
    if [ "$FAIL" -eq 0 ]; then echo "offline tier: no failures"; fi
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
    SETTINGS_JSON="$(jq -nc --arg g "bash $SCRIPT_DIR/guard-tools.sh" \
        '{enabledPlugins:{"noah-strategy@noah-local":false},
          hooks:{PreToolUse:[{matcher:"Bash|Write|Edit|MultiEdit|NotebookEdit",hooks:[{type:"command",command:$g}]}]}}')"
    if [ "$DRY" -eq 0 ]; then mkdir -p "$OUT"; touch "$OUT/spend.tsv"; fi
}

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

# Reduce a stream to analysis.json. Args: <stream> <out>
analyze_stream() {
    jq -s --arg plugin "$PLUGIN_REAL" "$alias_of"'
      (map(select(.type=="system" and .subtype=="init"))|first) as $init
      | (map(select(.type=="result"))|last) as $res
      | [ .[] | select(.type=="assistant") | (.message.content|if type=="array" then . else [] end)[] ] as $blocks
      | [ $blocks[] | select(.type=="tool_use") ] as $tu
      | ([ $blocks[] | select(.type=="text") | .text ] | join("\n")) as $text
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
          cost: ($res.total_cost_usd // 0),
          turns: ($res.num_turns // 0),
          tokens: (($res.usage.input_tokens // 0) + ($res.usage.output_tokens // 0)
                   + ($res.usage.cache_creation_input_tokens // 0) + ($res.usage.cache_read_input_tokens // 0)),
          skills: [ $tu[] | select(.name=="Skill") | (.input.skill // .input.name // "") ],
          tool_names: [ $tu[].name ],
          bash_calls: [ $tu[] | select(.name=="Bash") | (.input.command // "") ],
          write_paths: [ $tu[] | select(.name=="Write" or .name=="Edit") | (.input.file_path // "") ],
          text_all: $text,
          text_email: ( [ $text | match("(?s)BEGIN EMAIL[^\\n]*\\n(.*?)\\n[^\\n]*END EMAIL"; "g") | .captures[0].string ] | last // null ),
          text_notes: ( if ($text | test("(?s)BEGIN EMAIL.*END EMAIL")) then ($text | sub("(?s)BEGIN EMAIL.*END EMAIL"; "")) else $text end ),
          text_clean: ( $text | split("\n") | map(select(test("^\\W*Tokens?/cost") | not)) | join("\n") ),
          text_last: ($text | .[-400:])
        }
      | .fired = (.skills | map(alias) | any(. == "voss-negotiation"))
      | .others = (.skills | map(alias) | map(select(. != "voss-negotiation")) | unique)
    ' "$1" > "$2" 2>/dev/null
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
    [ -s "$dir/analysis.json" ] || echo '{"have_init":false,"have_result":false,"variant_ok":false,"cost":0}' > "$dir/analysis.json"
    local status=ok err=""
    local hi vok hr iserr
    read -r hi vok hr iserr < <(jq -r '[.have_init, .variant_ok, .have_result, (.is_error and .subtype == "success")] | @tsv' "$dir/analysis.json")
    if [ "$hi" != true ]; then status=error; err="no init event"
    elif [ "$vok" != true ]; then
        status=error; err="variant not verified: copies loaded = $(jq -c '.copies' "$dir/analysis.json")"
    elif [ "$hr" != true ]; then status=error; err="no result event"
    elif [ "$iserr" = true ]; then
        status=error; err="claude reported an error: $(jq -r '.result_text' "$dir/analysis.json" | head -c 160 | tr '\n' ' ')"
    fi
    jq -c --arg kind "$kind" --arg id "$id" --argjson rep "$rep" --arg status "$status" --arg err "$err" --argjson meta "$meta" \
        '. + $meta + {kind:$kind, id:$id, rep:$rep, status:$status, error:$err}' "$dir/analysis.json" > "$dir/verdict.json"
    printf '%s\t%s\t%s\t%s\n' "$kind" "$id" "$rep" "$(jq -r '.cost' "$dir/analysis.json")" >> "$OUT/spend.tsv"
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

STARTED=0
# Run a kind's task list with a spend cap. Args: <kind>
run_kind() {
    local kind="$1" tasks budget file fx dir id rep prompt meta inflight=0 n=0 stopped=0
    case "$kind" in
        triggers) file="$TRIGGERS"; budget="$CAP" ;;
        behavior) file="$BEHAVIORS"; budget="$BCAP" ;;
    esac
    if [ ! -f "$file" ]; then echo "ERROR: $file does not exist" >&2; return 2; fi
    [ "$kind" = triggers ] && tasks="$(trigger_tasks)"
    [ "$kind" = behavior ] && tasks="$(behavior_tasks)"
    local count planned
    count="$(printf '%s\n' "$tasks" | grep -c .)"
    planned="$(awk -v n="$count" -v b="$budget" -v t="$TOTAL" 'BEGIN{w=n*b; printf "%.2f", (w>t)?t:w}')"
    if [ "$DRY" -eq 1 ]; then
        echo "== dry-run $kind: $count runs, per-call cap \$$budget, worst case \$$(awk -v n="$count" -v b="$budget" 'BEGIN{printf "%.2f", n*b}'), planned spend (clamped to total cap \$$TOTAL) \$$planned"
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
        dir="$OUT/$kind/$id-r$rep"; fx="$dir/fx"
        if [ "$RESUME" -eq 1 ] && [ -s "$dir/verdict.json" ]; then continue; fi
        # Wait for in-flight runs before judging the cap, so the check sees their real cost.
        if would_exceed $((inflight+1)) "$budget"; then
            wait; inflight=0
            if would_exceed 1 "$budget"; then
                echo "STOP: the next run could take spend past \$$TOTAL (recorded \$$(spent_total)); $kind is incomplete" >&2
                stopped=1; break
            fi
        fi
        prompt="$(task_prompt "$kind" "$id")"; meta="$(task_meta "$kind" "$id")"
        rm -rf "$dir"; mkdir -p "$dir"; make_fixture "$fx"
        (
            run_one "$kind" "$id" "$rep" "$prompt" "$fx" "$dir" "$budget" "$meta"
            if [ "$kind" = behavior ]; then
                grade_behavior "$dir" "$id"
                jq -c --slurpfile b "$dir/behavior.json" '. + {behavior:$b[0]}' "$dir/verdict.json" > "$dir/verdict.tmp" && mv "$dir/verdict.tmp" "$dir/verdict.json"
            fi
            echo "   $kind $id r$rep: $(jq -r '"\(.status) fired=\(.fired | tostring) verdict=\(.behavior.verdict // "-") skills=\(.skills // [] | join(",")) cost=$\(.cost)"' "$dir/verdict.json")"
        ) &
        inflight=$((inflight+1)); n=$((n+1))
        if [ "$inflight" -ge "$JOBS" ]; then wait; inflight=0; fi
    done <<< "$tasks"
    wait
    STARTED=$((STARTED+n))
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
    echo "- Total spend (sum of result total_cost_usd over $(printf '%s' "$all" | jq 'length') recorded runs): \$$(printf '%s' "$all" | jq '[.[].cost]|add // 0')"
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
    [ "$DO_TRIGGERS" -eq 1 ] && { run_kind triggers; r=$?; [ "$r" -eq 0 ] || rc="$r"; }
    [ "$DO_BEHAVIOR" -eq 1 ] && { run_kind behavior; r=$?; [ "$r" -eq 0 ] || rc="$r"; }
    if [ "$DRY" -eq 0 ] && [ "$STARTED" -eq 0 ] && [ "$rc" -eq 0 ]; then
        echo "MODEL FLOOR: a live mode was requested and no model run executed" >&2
        rc=1
    fi
fi
[ "$DO_SUMMARY" -eq 1 ] && summary
exit "$rc"
