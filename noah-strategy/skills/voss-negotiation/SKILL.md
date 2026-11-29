---
name: voss-negotiation
description: Plan and draft a negotiation (email, call script, fallback ladder) using Chris Voss style tactical empathy: accusation audit, labels, mirrors, calibrated how/what questions, an anchored ask and an Ackerman-style concession ladder. Use for hardship or fee-forgiveness requests, vendor or timeshare disputes, bill reductions, refunds, and any "ask a company for something they would rather not give" task. Drafts only; never sends.
---

# Voss negotiation skill

Source status (be honest about this when relying on the skill): v0.2. The core techniques were written from Claude's recall, then checked on 2026-11-28 against a text copy of Chris Voss and Tahl Raz, "Never Split the Difference" that Noah supplied. See `references/verification.md` for each claim, its verdict and its chapter. Confirmed: accusation audit, "that's right" through summaries, mirroring and labeling, calibrated how/what questions, "How am I supposed to do that?", the Ackerman ladder and its nonround final number plus non-cash item, the late-night FM DJ voice, the one-sentence "Have you given up on this project?" email, and "behind the table" decision makers. Adjusted after checking: the book says let the other side anchor on price in most cases, and the Ackerman first offer is 65 percent of the target, not zero. Also in the book: the 7-38-55 rule (Ch. 8), cited as a guide for spotting mismatches between words and tone, not a universal law. Not supported by the book: the exact wording "Would it be ridiculous to..." (the book uses a mislabeled emotion or a deliberately ridiculous question to provoke a "No"). The email structure and the word limit are Claude's own judgment, not Voss. Later the same day, six helper agents extracted paraphrased cards from every chapter and the appendix. They are kept outside the repo; see `references/noah-notes.md` for where, and `references/card-index.md` to find cards by stage or negotiation type. The cards were checked only for copied wording, and cards marked medium confidence are inferences; the book has little on texting or video. Prefer `references/verification.md` over this page when they disagree.

## Rules that always apply

- Draft only. Never send an email, place a call, or accept terms for Noah. Create Gmail drafts, with To/Cc filled only when the address was verified in Gmail.
- Never state a fact that was not checked in a document, portal or email. Mark anything unconfirmed as `[confirm before sending]`.
- No threats, no bluffing about lawyers or regulators, no invented deadlines. A real deadline can be stated plainly.
- Firm is not rude. Warm tone, hard ask.
- Writing voice: follow the noah-voice rules (no em dashes; avoid "genuinely", "straightforward", "honestly", "navigate", "landscape", "leverage", "delve"; use "frankly" if needed).

## Step 1: intake (write answers into a plan file in the project folder)

1. Counterpart: name, role, what authority they likely have, who is above them.
2. Ideal outcome (the anchor), realistic outcome, walk-away point (the best alternative if they say no).
3. Real ceiling in dollars, if money is involved. Ask Noah for it. Do not invent one.
4. Facts with sources: dates, amounts, case numbers, who said what. Quote the document, not memory.
5. Their likely constraints and fears (policy, quotas, being blamed). Their "black swan": a fact about them that would change their mind if we knew it.
6. Channel: email gets a reply and a call time, not the whole deal. The book's voice advice (calm, slow, downward-inflecting) applies to calls, so the email's job is to start a conversation with the right person.

## Step 2: the email, in this order

1. Accusation audit: say the worst things they are thinking about us first, kindly. ("It probably looks like we've been avoiding you.")
2. Label the emotions and the history. Start with "It seems like", "It sounds like", "It looks like".
3. Short factual story of what went wrong on their side, with dates.
4. State the full ask as the target outcome (the anchor). Make it concrete.
5. Two to four calibrated questions, "how" and "what" only. Include:
   - "How are we supposed to ...?" (a polite no that makes them solve it)
   - "What would it take for ... ?"
   - one question that makes "No" a safe answer (the book's examples provoke a "No" with a mislabeled emotion or a deliberately ridiculous question; "Would it be ridiculous to ...?" is our adaptation)
   - a behind-the-table question, such as "How on board is the rest of your team?" or "How does this decision get made on your side?" (the book prefers how/what; "who" questions tend to draw only facts)
   - avoid "why", which the book treats as an accusation
6. Close by asking for a time to talk with the decision maker. Keep it under about 350 words (our rule, not the book's). Move detail to the plan file.
7. If they go silent after a polite follow-up, the book's one-sentence follow-up is "Have you given up on this project?" Adapt the noun to the situation.

## Step 3: the call (put this in the plan file as a script)

- Slow, calm, warm downward voice. Pause after the ask and let them fill the silence.
- Open with the label, then the question. Mirror the last 1 to 3 words of what they say to get more information.
- Collect their "that's right" by summarizing their position and the emotion behind it. A "you're right" is only politeness; a "that's right" means they feel understood.
- Treat "no" as the start. Ask what would need to be true for it to become yes.
- Never accept or reject on the call. Ask them to confirm in writing and name the next step and date.

## Step 4: concession ladder (Ackerman-style)

Use only when money is the variable and Noah has given a real target `X` (the most he will pay; the book calls it the target price).
1. The book's first offer is 65% of X, as a deliberate extreme anchor. In most price talks it says to let the other side name the first number. Anchor emotions first (accusation audit). A $0 opening ask is more aggressive than the book's first offer; if used, say so to Noah.
2. Then raise to 85% of X, then 95% of X, then 100% of X, in decreasing steps. Move only after they counter and after a few calibrated questions and "no" responses.
3. Make the final number precise and nonround (for example $987, not $1,000) and add one non-cash item to signal you are at your limit. The book's example of a non-cash item is something they probably don't want; ours may instead be something cheap for them, such as written confirmation or points usable for a stay.
4. Between steps, answer with a calibrated question instead of a number ("How am I supposed to do that?").

## Step 5: log

Record every contact in the plan file: date, who, what they said, what they agreed to, what to send next. Write down any promise in the next email so it exists in writing.

## Output checklist

- Plan file with anchor, ceiling, facts and sources, ladder, call script.
- Gmail draft (no send), with unverified items bracketed.
- A short note to Noah listing what was verified, what is still bracketed, and what only he can decide.
