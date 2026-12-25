# Journal

Gathers a day or a week for the journal, files the entry an agent writes from it, and stages it as a page. [docs/capture-funnel.md](docs/capture-funnel.md) owns the rules.

```sh
journal.py gather --date <YYYY-MM-DD> [--photos <file from photos.py day>] [--meals <file from meals.py day>] > bundle.json
journal.py week --date <YYYY-MM-DD> > bundle.json
journal.py write --bundle bundle.json --model <name> < entry.md
journal.py stage --entry <filed entry> --out <directory> [--project <id>]
```

`gather` reads `evidence/sessions/` and, when `HUMANWARE_VOICE_CAPTURES_DB` is set, the voice-intake capture store, both read-only. It reads Slack conversations and the conversations outside apps write through [Connect](services/grok-mcp/README.md), found by `origin: connect` in `session.json`; an app's conversation carries `app`, so an entry can say the exchange happened there. A turn whose `who` is `reported by <app>` is that app's account of what the owner said. It keeps the owner's turns and the last reply before the owner next spoke, drops system-written turns, and lists every input it could not read under `unavailable`. Spoken captures go under `voice`; photos, files, links and typed notes go under `captures` with their mark, and one that the meal log already holds is flagged `loggedAsMeal` so a meal is told once. `week` bundles the filed daily entries of the ISO week holding the date, Monday to Sunday, and lists each day without one.

`write` files the entry at `generated/journal/<yyyy>/<yyyy-mm-dd>.md` or `<yyyy>-W<nn>.md`, mode `0600`, under a header it builds from the bundle. It refuses an empty entry and a bundle with no sources. An earlier entry for the same day or week is renamed `<name>.v<n>.md`, never overwritten.

`stage` renders a filed entry as `index.html` with the artifact service's metadata. Promote it with `artifact_manager.py create --session journal:<day or week>`, so each day or week is one artifact and a rewrite is its next version.

Required environment: `HUMANWARE_DATA_ROOT` and `HUMANWARE_TZ`.

## Writing an entry

Write from the bundle alone, for the owner to read back later.

- Open with a heading naming the date, then the day in two or three sentences.
- Keep the owner's ideas in the owner's own terms, and quote a phrase when the wording matters.
- Separate what was thought about, what was done, what was decided, and what is still open. Leave out a section with nothing in it.
- A turn `reported by` an app is the app's claim, not the owner's words: attribute it to the app and never quote it as the owner.
- A reply in the bundle is what an agent said, not a verified fact. Attribute it, and keep any "not verified" the reply carried.
- Leave out machine chatter, token counts, and pull-request lists; name an outcome, not its mechanics.
- Numbers come from the meal log as logged, with its confidence. A day with no logged meals says nothing was logged, never zero.
- A week draws only on its days: what recurred, what moved, what was decided, what stayed open all week. It names the days that have no entry.

## Tests

```sh
python3 -m unittest discover -s ops/journal -p "test_*.py"
```
