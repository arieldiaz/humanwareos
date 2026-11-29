# Journal

Gathers one local day for the daily journal and files the entry an agent writes from it. [docs/capture-funnel.md](docs/capture-funnel.md) owns the rules.

```sh
journal.py gather --date <YYYY-MM-DD> [--photos <file from photos.py day>] > bundle.json
journal.py write --bundle bundle.json --model <name> < entry.md
```

`gather` reads `evidence/sessions/` and, when `HUMANWARE_VOICE_CAPTURES_DB` is set, the voice-intake capture store, both read-only. It keeps the owner's turns and the last reply before the owner next spoke, drops system-written turns, and lists every input it could not read under `unavailable`. `write` files the entry at `generated/journal/<yyyy>/<yyyy-mm-dd>.md`, mode `0600`, under a header it builds from the bundle. An earlier entry for the same day is renamed `<day>.v<n>.md`, never overwritten.

Required environment: `HUMANWARE_DATA_ROOT` and `HUMANWARE_TZ`.

## Tests

```sh
python3 -m unittest discover -s ops/journal -p "test_*.py"
```
