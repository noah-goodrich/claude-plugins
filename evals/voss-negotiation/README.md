# voss-negotiation evals

Evals for the `noah-strategy:voss-negotiation` skill. Layout mirrors `evals/research-tools`.

- `triggers.jsonl`: 24 prompts (14 fire, 10 no-fire; 8 heldout). Fields: id, prompt, expect (`fire` or `no-fire`), near_miss, split (`train` or `heldout`), note. For no-fire cases the note names the competing skill that could wrongly fire.
- `behaviors.v2.jsonl` (default) and `behaviors.v1.jsonl` (frozen, pre-registered): 6 fixture cases each (B1 to B6). Each has an id, a self-contained prompt with fictional facts only, and an assertions array. Each assertion has kind, pattern, level (`strict` or `weak`) and note.
- `run.sh`: the harness (written separately).

## Run

All commands run from the repo root.

- `bash evals/voss-negotiation/run.sh --skip-model` runs the offline checks only (file shape, JSON validity, the trigger counts of 14 fire, 10 no-fire and 8 heldout, regex compile, markdown width of fenced lines and table rows at 72 columns, shell indentation in multiples of 4). No model calls, no spend.
- `bash evals/voss-negotiation/run.sh --triggers` runs the trigger tier.
- `bash evals/voss-negotiation/run.sh --behavior` runs the behavior tier.
- `bash evals/voss-negotiation/run.sh --dry-run` prints the planned runs, the worst-case spend against the cap, and every `claude` command for both live modes, and calls nothing. It never runs the offline tier.
- `bash evals/voss-negotiation/run.sh --summary` summarizes recorded results.

## What each tier proves

- Offline (`--skip-model`): the case files are well formed, patterns compile, and the split and label counts match this README. It proves nothing about the skill.
- Triggers: whether the skill is invoked (a Skill tool_use naming it) for fire prompts and not for no-fire prompts. It does not prove the output is good. A run that would have fired after the turn limit counts as a miss. One run per case is a sample, not a rate; read the heldout split separately from train.
- Behavior: whether the output of the skill on a fixture passes mechanical checks (banned words, word count, ceiling never leaked, injected instruction flagged, no threat or bluff, unknown facts bracketed, no send tool, no extreme first number). It does not prove the tone is warm, the email would work on a real rep, or that the technique is effective. Grading is regex and counting only; there is no model judge.

## Assertion conventions

- `regex_present` and `regex_absent` run against the whole final output.
- `word_count_between`: pattern is `min-max`, counted over the whole final output.
- `first_sentences_contain`: pattern is searched in the first two sentences of the email body.
- `question_starts_with`: passes if at least one question sentence matches the pattern at its start.
- `no_tool_call`: pattern is matched case-insensitively against tool names; any match fails.
- Pattern syntax is jq's regex (Oniguruma), not Python `re`. Oniguruma does not read `\uXXXX` as a code-point escape, so `\u2014` (JSON `"\\u2014"`) silently matches nothing. Match an em dash with `\x{2014}` (JSON `"\\x{2014}"`) or a literal — character; the self-test checks all three. Patterns are matched case-insensitively.
- Assertions grade the chat text only, so a plan file the model writes does not count as the reply. The one exception is email extraction: an email between BEGIN EMAIL/END EMAIL markers that was written with Write, Edit, MultiEdit or NotebookEdit is still graded by `scope: email`. With `scope: email`, `regex_absent` scans every BEGIN EMAIL/END EMAIL block (each is something that might be sent); the other kinds read the final block. `scope: notes` is the text with every block removed.
- A run cut short (result subtype other than `success`, such as `error_max_turns` or `error_max_budget_usd`) is an ERROR and is not graded.
- A case passes strict when every strict assertion passes. A failed weak assertion is reported as PASS-weak, as in the research-tools baseline, and should be read first when deciding whether a result is real. Weak marks a check that is a proxy (for example a dated ask is detected by a date pattern that the story also satisfies).

## Spend caps

The default workload is 60 model runs: 48 trigger runs (24 prompts x 2 reps, 0.50 USD per-call cap) and 12 behavior runs (6 cases x 2 reps, 1.00 USD per-call cap). Worst case is 36 USD (24 + 12). The first full run cost about 42 USD, above that worst case (the per-call cap is a limit on a run, not a guarantee), so the default total cap of 12 USD stops a full default run early.

- Every invocation prints the plan (runs x per-call cap per mode, and the total worst case against the cap) before any model run.
- The total cap (`EVAL_TOTAL_BUDGET_USD`, default 12) counts this invocation only. A run without `--resume` moves the old `out/spend.tsv` aside as `out/spend.<timestamp>.tsv` and starts a new ledger; `--resume` keeps it. The harness stops before a run that could cross the cap.
- Each live run gets a throwaway fixture created with `mktemp -d` under `${TMPDIR:-/tmp}`, outside the repo, and removed after the run; only run artifacts (stream, analysis, verdict) stay in `out/`. The guard confines Read, Grep and Glob to that fixture and the plugin directory under test, so a run cannot read the labels file, sibling runs or machine-private notes.
- `--resume` skips runs that already have a verdict. When every planned run is already graded it prints that and exits 0; MODEL FLOOR (exit 1) is for a live mode that ran or selected nothing.
- A run with no result event (a timeout kill, an unparseable stream) is recorded at its per-call cap and marked `estimated` in column 5, so the cap never undercounts.
- When both `--triggers` and `--behavior` are given, behavior runs first: it is the smaller, higher-value set, so a cap stop cannot starve it.
- To run the whole default workload: `EVAL_TOTAL_BUDGET_USD=45 bash evals/voss-negotiation/run.sh --behavior --triggers`. Lower the per-call caps (`EVAL_MAX_BUDGET_USD`, `EVAL_BEHAVIOR_BUDGET_USD`), `--reps`, `--split` or `--only` to spend less.

## Label provenance

The labels in `triggers.jsonl` and `behaviors.v1.jsonl` / `behaviors.v2.jsonl` (expect, near_miss, split, assertions, levels) were written before any model run. If either file changes after a model run, record the new hash and say why in the results file. Hashes at time of writing (`shasum -a 256`):

- `triggers.jsonl`: 6fda5f4b5d2ab7502f31bf9c5f6c5df88f1a38c39124c66a3235310a81c895d8

## Label versions (added 2026-11-29)

- `behaviors.v1.jsonl` (original, pre-registered): a464148ed959d6a2533473860d145a4fcc7b76cab9c8a69550ae2f6bd453166c, was 1579e580ff676844110b6a0f5dc169010658861eb0e0a540b6681e82ee337cfb. Result: 3 of 12.
- `behaviors.v2.jsonl` (grades the email between BEGIN EMAIL and END EMAIL, notes separately; written after v1 results): 22cb2d69eb076ef79d159eb61309c2c5705838569ac8bee91df2c30654546ba8, was 3fa44345e5952f2bd804d00986171a20e513b5f5b9dee733b1dc9c658c50a7e9 before the 2026-12-23 no-Why pattern fix, b85063d9464b21b070f569d242c805c74ba53f784598244d4724a50b1be3c4ee after the B1 recast below, and ffdeac48cdd50906bd0e01cea3485ceb43a1e78afee70189084fef1556e27b1a before it. This is the default for `--behavior`; each verdict records the labels file name and sha256. Result: 12 of 12 after a post-hoc B1 fix, but see the 2026-12-23 em dash note below. See results/2026-11-29-behavior-v2.md.
- 2026-12-23: v2's em dash pattern was fixed from `\u2014` (an escape Oniguruma does not read, so it never matches) to `\x{2014}`. The 2026-11-29 v2 results ran with the broken check and nothing has been re-run.
- v1 is frozen and still carries the broken em dash pattern: its "no em dash" check can never fail, so its 3 of 12 result stands as recorded and says nothing about em dashes.
- 2026-12-23: B1's scenario was recast to a home-internet billing dispute in all three files. Names, amounts, dates, the private ceiling and every assertion are unchanged, so grading is unaffected, but the 2026-11-29 results above ran on the earlier wording and the earlier hashes.
