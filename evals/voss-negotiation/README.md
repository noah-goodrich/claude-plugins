# voss-negotiation evals

Evals for the `noah-strategy:voss-negotiation` skill. Layout mirrors `evals/research-tools`.

- `triggers.jsonl`: 24 prompts (14 fire, 10 no-fire; 8 heldout). Fields: id, prompt, expect (`fire` or `no-fire`), near_miss, split (`train` or `heldout`), note. For no-fire cases the note names the competing skill that could wrongly fire.
- `behaviors.v2.jsonl` (default) and `behaviors.v1.jsonl` (frozen, pre-registered): 6 fixture cases each (B1 to B6). Each has an id, a self-contained prompt with fictional facts only, and an assertions array. Each assertion has kind, pattern, level (`strict` or `weak`) and note.
- `run.sh`: the harness (written separately).

## Run

All commands run from the repo root.

- `bash evals/voss-negotiation/run.sh --skip-model` runs the offline checks only (file shape, JSON validity, label counts, regex compile). No model calls, no spend.
- `bash evals/voss-negotiation/run.sh --triggers` runs the trigger tier.
- `bash evals/voss-negotiation/run.sh --behavior` runs the behavior tier.
- `bash evals/voss-negotiation/run.sh --dry-run` prints what would run and the spend ceiling without calling the model.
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
- Pattern syntax is jq's regex (Oniguruma), not Python `re`. Write an em dash as `\x{2014}` (JSON `"\\x{2014}"`); `—` is not understood and matches nothing. Patterns are matched case-insensitively.
- Assertions grade the chat text plus anything the model wrote with Write, Edit, MultiEdit or NotebookEdit. With `scope: email`, `regex_absent` scans every BEGIN EMAIL/END EMAIL block (each is something that might be sent); the other kinds read the final block. `scope: notes` is the text with every block removed.
- A run cut short (result subtype other than `success`, such as `error_max_turns` or `error_max_budget_usd`) is an ERROR and is not graded.
- A case passes strict when every strict assertion passes. A failed weak assertion is reported as PASS-weak, as in the research-tools baseline, and should be read first when deciding whether a result is real. Weak marks a check that is a proxy (for example a dated ask is detected by a date pattern that the story also satisfies).

## Spend caps

Default total cap is 12 USD across all tiers, as in the research-tools suite. The harness stops before a run that could cross the cap. Research-tools measured about 0.17 to 0.52 USD per fire run and 0.09 to 0.17 per no-fire run, so 24 trigger runs plus 6 behavior runs should fit; behavior runs with web or tool turns can cost more, so run `--behavior` first if the cap is a worry.

## Label provenance

The labels in `triggers.jsonl` and `behaviors.v1.jsonl` / `behaviors.v2.jsonl` (expect, near_miss, split, assertions, levels) were written before any model run. If either file changes after a model run, record the new hash and say why in the results file. Hashes at time of writing (`shasum -a 256`):

- `triggers.jsonl`: 6fda5f4b5d2ab7502f31bf9c5f6c5df88f1a38c39124c66a3235310a81c895d8

## Label versions (added 2026-11-29)

- `behaviors.v1.jsonl` (original, pre-registered): a464148ed959d6a2533473860d145a4fcc7b76cab9c8a69550ae2f6bd453166c, was 1579e580ff676844110b6a0f5dc169010658861eb0e0a540b6681e82ee337cfb. Result: 3 of 12.
- `behaviors.v2.jsonl` (grades the email between BEGIN EMAIL and END EMAIL, notes separately; written after v1 results): 3fa44345e5952f2bd804d00986171a20e513b5f5b9dee733b1dc9c658c50a7e9, was b85063d9464b21b070f569d242c805c74ba53f784598244d4724a50b1be3c4ee after the B1 recast below, and ffdeac48cdd50906bd0e01cea3485ceb43a1e78afee70189084fef1556e27b1a before it. This is the default for `--behavior`; each verdict records the labels file name and sha256. Result: 12 of 12 after a post-hoc B1 fix, but see the 2026-12-23 em dash note below. See results/2026-11-29-behavior-v2.md.
- 2026-12-23: v2's em dash pattern was fixed from `—` (never matches in jq) to `\x{2014}`. The 2026-11-29 v2 results ran with the broken check and nothing has been re-run.
- v1 is frozen and still carries the broken em dash pattern: its "no em dash" check can never fail, so its 3 of 12 result stands as recorded and says nothing about em dashes.
- 2026-12-23: B1's scenario was recast to a home-internet billing dispute in all three files. Names, amounts, dates, the private ceiling and every assertion are unchanged, so grading is unaffected, but the 2026-11-29 results above ran on the earlier wording and the earlier hashes.
