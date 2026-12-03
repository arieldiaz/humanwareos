# Photos

The agent's route into the instance media library. [docs/capture-funnel.md](docs/capture-funnel.md) owns the rules; this is the tool.

`photos.py` speaks the Immich API with the standard library only. The instance supplies `IMMICH_URL`, `IMMICH_API_KEY` (a scoped key from the secret manager, with no delete permission), `PHOTOS_SHARE_BASE` (the origin that serves share galleries) and `PHOTOS_TZ`.

```sh
photos.py status
photos.py import <folder or file> [--album NAME]
photos.py share <album> [--slug SLUG] [--expires-days N] [--password-env VAR] [--no-download] [--with-location]
photos.py shares
photos.py unshare <slug, key or id>
photos.py day <YYYY-MM-DD>
```

`import` reads the source and never changes it. It hashes every photo and video file, asks the library which it already holds, uploads only the rest, and exits 1 if any file failed. `share` keeps one link per album: a second call brings the existing link to the requested settings. It refuses a downloadable share when any item carries a GPS position, unless `--with-location` is given. `day` lists what was taken on one local day and is the journal's photo input.

## Tests

```sh
python3 -m unittest discover -s ops/photos -p "test_*.py"
```
