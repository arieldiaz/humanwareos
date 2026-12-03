#!/usr/bin/env python3
"""Drive the instance photo library (Immich) for an agent: import a folder, share an album, list a day.

docs/capture-funnel.md owns the rules. The library is the system of record for photos and video;
this tool only adds, organizes, and creates or revokes share links. It never deletes a photo, and
it never deletes or moves a source file.

Configuration comes from the environment, supplied by the instance:
  IMMICH_URL          private library origin (default http://127.0.0.1:2283)
  IMMICH_API_KEY      scoped agent key, hydrated from the secret manager
  PHOTOS_SHARE_BASE   origin that serves share galleries (the public proxy), no trailing slash
  PHOTOS_TZ           IANA zone that defines a "day" (default: the host zone)
"""
import argparse
import datetime as dt
import hashlib
import http.client
import json
import os
import pathlib
import re
import sys
import urllib.parse
import uuid
import zoneinfo

PHOTO = {".jpg", ".jpeg", ".heic", ".heif", ".png", ".webp", ".gif", ".tif", ".tiff", ".avif",
         ".dng", ".cr2", ".cr3", ".nef", ".arw", ".raf", ".rw2", ".orf", ".pef", ".srw"}
VIDEO = {".mp4", ".mov", ".m4v", ".mts", ".m2ts", ".avi", ".mkv", ".webm", ".3gp"}
MEDIA = PHOTO | VIDEO
CHUNK = 1 << 20


class LibraryError(Exception):
    pass


class Library:
    def __init__(self, url=None, key=None):
        self.url = urllib.parse.urlsplit((url or os.environ.get("IMMICH_URL") or "http://127.0.0.1:2283").rstrip("/"))
        self.key = key or os.environ.get("IMMICH_API_KEY")
        if not self.key:
            raise LibraryError("IMMICH_API_KEY is not set; run through the instance secret manager")

    def _connection(self):
        cls = http.client.HTTPSConnection if self.url.scheme == "https" else http.client.HTTPConnection
        return cls(self.url.netloc, timeout=600)

    def _finish(self, connection, method, path):
        response = connection.getresponse()
        raw = response.read()
        connection.close()
        if response.status >= 400:
            try:
                message = json.loads(raw).get("message")
            except ValueError:
                message = raw[:200].decode("utf-8", "replace")
            raise LibraryError(f"{method} {path}: {response.status} {message}")
        return json.loads(raw) if raw else None

    def call(self, method, path, body=None):
        connection = self._connection()
        headers = {"x-api-key": self.key, "Accept": "application/json"}
        data = None
        if body is not None:
            data = json.dumps(body).encode()
            headers["Content-Type"] = "application/json"
        connection.request(method, self.url.path + "/api" + path, body=data, headers=headers)
        return self._finish(connection, method, path)

    def upload(self, path, sha1_hex):
        """Stream one file as multipart form data; the server answers created or duplicate."""
        stat = path.stat()
        modified = dt.datetime.fromtimestamp(stat.st_mtime, dt.timezone.utc).isoformat().replace("+00:00", "Z")
        boundary = uuid.uuid4().hex
        fields = {"fileCreatedAt": modified, "fileModifiedAt": modified, "filename": path.name}
        head = b"".join(f'--{boundary}\r\nContent-Disposition: form-data; name="{name}"\r\n\r\n{value}\r\n'.encode()
                        for name, value in fields.items())
        head += (f'--{boundary}\r\nContent-Disposition: form-data; name="assetData"; filename="{path.name}"\r\n'
                 "Content-Type: application/octet-stream\r\n\r\n").encode()
        tail = f"\r\n--{boundary}--\r\n".encode()
        connection = self._connection()
        connection.putrequest("POST", self.url.path + "/api/assets")
        for name, value in {"x-api-key": self.key, "Accept": "application/json", "x-immich-checksum": sha1_hex,
                            "Content-Type": f"multipart/form-data; boundary={boundary}",
                            "Content-Length": str(len(head) + stat.st_size + len(tail))}.items():
            connection.putheader(name, value)
        connection.endheaders()
        connection.send(head)
        with path.open("rb") as handle:
            while chunk := handle.read(CHUNK):
                connection.send(chunk)
        connection.send(tail)
        return self._finish(connection, "POST", "/assets")

    def album(self, name, create=False):
        matches = [album for album in self.call("GET", "/albums") if album["albumName"] == name]
        if len(matches) > 1:
            raise LibraryError(f"{len(matches)} albums are named {name!r}; rename one in the library")
        if matches:
            return matches[0]
        if not create:
            raise LibraryError(f"no album named {name!r}")
        return self.call("POST", "/albums", {"albumName": name})


def sha1(path):
    digest = hashlib.sha1()
    with path.open("rb") as handle:
        while chunk := handle.read(CHUNK):
            digest.update(chunk)
    return digest.hexdigest()


def media_files(root):
    root = pathlib.Path(root)
    if root.is_file():
        return [root]
    return sorted(path for path in root.rglob("*")
                  if path.is_file() and path.suffix.lower() in MEDIA and not path.name.startswith("."))


def import_folder(library, root, album=None):
    """Upload every media file under root that the library does not hold. Sources are only read."""
    files = media_files(root)
    if not files:
        raise LibraryError(f"no photos or video under {root}")
    sums = {str(path): sha1(path) for path in files}
    known = {}
    for start in range(0, len(files), 500):
        batch = [{"id": name, "checksum": sums[name]} for name in list(sums)[start:start + 500]]
        for result in library.call("POST", "/assets/bulk-upload-check", {"assets": batch})["results"]:
            if result.get("assetId"):
                known[result["id"]] = result["assetId"]
    report = {"source": str(root), "files": len(files), "uploaded": 0, "alreadyInLibrary": 0, "failed": [], "assetIds": []}
    for path in files:
        name = str(path)
        if name in known:
            report["alreadyInLibrary"] += 1
            report["assetIds"].append(known[name])
            continue
        try:
            result = library.upload(path, sums[name])
        except (LibraryError, OSError) as error:
            report["failed"].append({"file": name, "error": str(error)})
            continue
        report["assetIds"].append(result["id"])
        report["alreadyInLibrary" if result.get("status") == "duplicate" else "uploaded"] += 1
    if album and report["assetIds"]:
        target = library.album(album, create=True)
        library.call("PUT", f"/albums/{target['id']}/assets", {"ids": sorted(set(report["assetIds"]))})
        report["album"] = {"name": album, "id": target["id"]}
    report["assets"] = len(set(report.pop("assetIds")))
    return report


def share_url(link, base=None):
    base = (base or os.environ.get("PHOTOS_SHARE_BASE") or "").rstrip("/")
    if not base:
        raise LibraryError("PHOTOS_SHARE_BASE is not set")
    return f"{base}/s/{link['slug']}" if link.get("slug") else f"{base}/share/{link['key']}"


def describe(library, link, base=None):
    album = link.get("album") or {}
    if album:  # the album embedded in a link carries no item count
        album = library.call("GET", f"/albums/{album['id']}")
    return {"url": share_url(link, base), "album": album.get("albumName"), "items": album.get("assetCount"),
            "download": link["allowDownload"], "password": bool(link.get("password")), "expires": link.get("expiresAt"),
            "id": link["id"]}


def slugify(name):
    return re.sub(r"[^a-z0-9]+", "-", name.lower()).strip("-")[:60]


def album_assets(library, album_id):
    items, page = [], 1
    while page:
        found = library.call("POST", "/search/metadata", {"albumIds": [album_id], "withExif": True, "size": 250, "page": page})["assets"]
        items += found["items"]
        page = int(found["nextPage"]) if found.get("nextPage") else None
    return items


def share_album(library, name, slug=None, expires_days=None, password=None, download=True, with_location=False, base=None):
    """Create the album's one share link, or bring the link it has to the requested settings.

    A download serves original files, and an original carries its embedded GPS position. Until the
    library can serve a full-quality copy with the position removed, a downloadable share of located
    photos is refused unless the owner chose to share those places for this album.
    """
    album = library.album(name)
    located = sum(1 for asset in album_assets(library, album["id"]) if (asset.get("exifInfo") or {}).get("latitude") is not None)
    if download and located and not with_location:
        raise LibraryError(f"{located} of {album['assetCount']} items in {name!r} carry a GPS position, which a downloaded "
                           "original reveals; pass --with-location to share them anyway, or --no-download")
    # The library refuses downloads on a link that hides metadata; the share proxy still hides every field by default.
    body = {"allowDownload": download, "allowUpload": False, "showMetadata": download}
    if expires_days:
        body["expiresAt"] = (dt.datetime.now(dt.timezone.utc) + dt.timedelta(days=expires_days)).isoformat()
    if password:
        body["password"] = password
    existing = library.call("GET", f"/shared-links?albumId={album['id']}")
    if existing:  # an edit that omits the slug clears it, so the slug is always sent
        written = library.call("PATCH", f"/shared-links/{existing[0]['id']}", {**body, "slug": slug or existing[0].get("slug") or slugify(name)})
    else:
        written = library.call("POST", "/shared-links", {**body, "type": "ALBUM", "albumId": album["id"], "slug": slug or slugify(name)})
    link = library.call("GET", f"/shared-links/{written['id']}")
    return {**describe(library, link, base), "itemsWithLocation": located, "created": not existing}


def unshare(library, reference):
    for link in library.call("GET", "/shared-links"):
        if reference in (link["id"], link.get("slug"), link["key"]):
            library.call("DELETE", f"/shared-links/{link['id']}")
            return {"revoked": reference, "album": (link.get("album") or {}).get("albumName")}
    raise LibraryError(f"no share link matches {reference!r}")


def day_assets(library, day, zone=None):
    """Everything taken on one local day, oldest first: the journal's photo input."""
    tz = zoneinfo.ZoneInfo(zone or os.environ.get("PHOTOS_TZ") or "") if (zone or os.environ.get("PHOTOS_TZ")) else None
    start = dt.datetime.combine(dt.date.fromisoformat(day), dt.time.min, tzinfo=tz).astimezone()
    end = start + dt.timedelta(days=1)
    items, page = [], 1
    while page:
        found = library.call("POST", "/search/metadata", {"takenAfter": start.isoformat(), "takenBefore": end.isoformat(),
                                                           "withExif": True, "order": "asc", "size": 250, "page": page})["assets"]
        for asset in found["items"]:
            exif = asset.get("exifInfo") or {}
            items.append({"id": asset["id"], "file": asset["originalFileName"], "type": asset["type"],
                          "taken": asset.get("localDateTime") or asset.get("fileCreatedAt"),
                          "camera": " ".join(filter(None, [exif.get("make"), exif.get("model")])) or None,
                          "place": ", ".join(filter(None, [exif.get("city"), exif.get("state")])) or None})
        page = int(found["nextPage"]) if found.get("nextPage") else None
    return {"day": day, "count": len(items), "assets": items}


def status(library):
    about = library.call("GET", "/server/about")
    counts = library.call("GET", "/assets/statistics")
    return {"library": library.url.geturl(), "version": about.get("version"), "photos": counts.get("images"),
            "videos": counts.get("videos"), "albums": len(library.call("GET", "/albums")),
            "shareLinks": len(library.call("GET", "/shared-links"))}


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("status")
    add = commands.add_parser("import", help="upload a folder or file; skips what the library already holds")
    add.add_argument("path")
    add.add_argument("--album", help="also put every file from this path in the album, creating it if needed")
    share = commands.add_parser("share", help="create (or show) the share link of an album")
    share.add_argument("album")
    share.add_argument("--slug")
    share.add_argument("--expires-days", type=int)
    share.add_argument("--password-env", help="name of an environment variable holding the link password")
    share.add_argument("--no-download", action="store_true")
    share.add_argument("--with-location", action="store_true", help="allow downloads of photos that carry a GPS position")
    commands.add_parser("shares", help="list every share link")
    revoke = commands.add_parser("unshare", help="revoke a share link by slug, key or id")
    revoke.add_argument("reference")
    day = commands.add_parser("day", help="list what was taken on one local day")
    day.add_argument("date")
    args = parser.parse_args(argv)
    try:
        library = Library()
        if args.command == "status":
            result = status(library)
        elif args.command == "import":
            result = import_folder(library, args.path, args.album)
        elif args.command == "share":
            password = os.environ.get(args.password_env) if args.password_env else None
            if args.password_env and not password:
                raise LibraryError(f"{args.password_env} is empty")
            result = share_album(library, args.album, args.slug, args.expires_days, password, not args.no_download, args.with_location)
        elif args.command == "shares":
            result = [describe(library, link) for link in library.call("GET", "/shared-links")]
        elif args.command == "unshare":
            result = unshare(library, args.reference)
        else:
            result = day_assets(library, args.date)
    except LibraryError as error:
        print(f"photos: {error}", file=sys.stderr)
        return 1
    print(json.dumps(result, indent=2))
    return 1 if isinstance(result, dict) and result.get("failed") else 0


if __name__ == "__main__":
    sys.exit(main())
