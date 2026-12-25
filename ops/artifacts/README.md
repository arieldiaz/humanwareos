# Artifact service

`artifact_manager.py` is the only writer of the artifact registry, the immutable revision store, and the generated review projection under the instance data root. `publisher.py` mirrors the displayed registered revision to the public site repository on request with an `artifact-publish.json` marker (`shell: "site"`, its `version` number, `history_url`); the site build owns the public shell and footer. The model and URLs are in [`docs/versioning.md`](../../docs/versioning.md).

In an assembled runtime both run from `<runtime>/current/framework/ops/artifacts/` and read the data root from `config/instance.json`. The instance supplies `config/services/artifacts.json` (`listen`, `publicOrigin`, `publicRepo`, `privateMarkers`, `legacyRoot`), its launchd and Caddy wiring, and optionally `surface/artifacts/theme.css` and `surface/artifacts/icons.json`, a map of project id to icon path; the library shows a monogram for any project without one.

Promote a staged directory as the working session's artifact. The first promotion in a session creates artifact N; every later one in that session is its next version. The command prints the live URL.

```text
/usr/bin/python3 "<runtime>/current/framework/ops/artifacts/artifact_manager.py" create --source <STAGED_DIRECTORY> --project <PROJECT_SLUG> --project-name <PROJECT_NAME> --session <SESSION_KEY> --title <TITLE> --date <DATE_LABEL>
```

Generate or edit images straight into the staged directory with `image_generator.py`. It runs one `codex exec` turn with Codex's built-in image tool, which bills the owner's signed-in ChatGPT subscription rather than an API key, moves each full-resolution image out of Codex's own folder into `originals/`, and appends its prompt, Codex version, parameters, reference checksums, and date to `provenance.json`; `create` rejects originals and provenance that do not match. Repeat `--reference` to edit from up to 16 images. Codex failures, including subscription limits, exit nonzero with Codex's message. It never posts to a chat.

```text
/usr/bin/python3 "<runtime>/current/framework/ops/artifacts/image_generator.py" --staging <STAGED_DIRECTORY> --name <IMAGE_SLUG> --prompt <PROMPT> [--reference <IMAGE>]... [--aspect <W:H>] [--count 1-4]
```

The image tool does not promise transparency. `remove_background.swift <INPUT> <OUTPUT.png>` cuts the foreground out with macOS Vision as an sRGB RGBA PNG at full size; write the cutout beside `index.html` as a derived asset and keep its source in `originals/`.

`create` refuses a page, stylesheet, or SVG that links or imports a font host or declares `@font-face`, naming the file and line; artifacts use the device's own fonts. Older revisions are immutable and unchecked.

Never write the revision store, registry, or projection by hand. Verify the store and projection with `artifact_manager.py verify`, and rebuild the projection with `rebuild`.

`migrate --sessions <FILE>` converts a pre-schema-3 registry: it groups revisions strictly by creating session (`{"<project>/<revision>": "<session>"|null}`), numbers artifacts and versions by date, keeps old addresses as redirects, and prints the plan with the current registry checksum. It writes only with `--write`; rehearse against a copied store first.

`group --plan <FILE>` merges projects and folds artifacts: `{"projects": [{"id", "name", "merge": [<project>]}], "groups": [{"project", "title", "artifacts": [<n> | "<project>/<n>" | "<project>/<n>/versions/<k>"]}]}`. A listed version moves into the group's artifact, and an artifact left without versions is retired; listing a version twice, or folding away an artifact whose version another group lists, is an error. Merged revisions are linked, never moved; folded versions are renumbered by date; every retired address becomes a registry redirect, and `--write` records the old-to-new mapping under `manifests/groupings/`. Without `--write` it prints the resulting layout, mapping, and warnings. A recorded plan is not re-applied. Grouping then renumbers artifacts densely, as `renumber` does.

`renumber` numbers each project's artifacts 1..N by first version date, sets `nextNumber`, points old addresses at their new numbers, and drops redirects a live address now occupies. It prints the old-to-new table, dropped redirects, and untitled artifacts; `--apply` snapshots the registry under `archives/`, writes it, and rebuilds the projection. A schema-3 registry must be renumbered before `create` accepts it.
