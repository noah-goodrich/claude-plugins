# Private card notes

The full paraphrased cards (about 215, from every chapter and the appendix of "Never Split the Difference") are kept outside this repo on purpose, because they paraphrase a copyrighted book.

## Where they are

The cards folder is machine-local and is named in `~/.config/noah-strategy/voss-negotiation.local.md`. Read that file only if it exists. It is never committed to any repo.

Files in the cards folder: `chapters-01-02.md`, `chapters-03-04.md`, `chapters-05-06.md`, `chapters-07-08.md`, `chapters-09-10.md`, `appendix-one-sheet.md`.

## How to use them

1. Open `card-index.md` (in this folder) and pick card ids by stage. Ids are listed per stage and per negotiation type.
2. Read only those cards: `grep -n -A16 "^- id: <id>$" <file>` on the cards folder.
3. If the local file or the cards folder it names is missing, say so and fall back to `SKILL.md` and `verification.md`. Do not rebuild cards from memory.
4. Trust the `confidence` field. Medium or low means the helper inferred it. Medium-rated medium (email, text, video) guidance is mostly inferred, because the book has little on writing or texting.
5. Cards are paraphrases with short quotes under 15 words. Do not paste them into emails or share them.

## Known gaps in the cards

- The book says almost nothing about text messages, video calls or email beyond the one-sentence "Have you given up on this project?" follow-up and a few examples. Medium ratings for those are inferred.
- Little on dealing with a person who lacks authority; the closest cards are the behind-the-table cards and one inferred card.
- Ethics guidance is thin and partly inferred.
- Some `related` ids point to cards that do not exist.
