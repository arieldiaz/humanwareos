"""Contract tests for the photo library tool against a small stand-in for the library API."""
import hashlib
import http.server
import json
import pathlib
import sys
import tempfile
import threading
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).parent))
import photos  # noqa: E402


class FakeLibrary(http.server.BaseHTTPRequestHandler):
    """Holds assets by checksum, albums and share links in memory, with the real API's quirks."""
    assets, albums, links, located, methods = {}, {}, {}, set(), []

    def log_message(self, *args):
        pass

    def _send(self, status, body):
        raw = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def _handle(self):
        cls = FakeLibrary
        cls.methods.append(self.command)
        raw = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        path = self.path.removeprefix("/api")
        if self.headers.get("x-api-key") != "test-key":
            return self._send(401, {"message": "bad key"})
        if path == "/assets/bulk-upload-check":
            return self._send(200, {"results": [{"id": item["id"], "assetId": cls.assets.get(item["checksum"])}
                                                for item in json.loads(raw)["assets"]]})
        if path == "/assets" and self.command == "POST":
            checksum = self.headers["x-immich-checksum"]
            if hashlib.sha1(raw.split(b"application/octet-stream\r\n\r\n")[1].rsplit(b"\r\n--", 1)[0]).hexdigest() != checksum:
                return self._send(400, {"message": "checksum mismatch"})
            duplicate = checksum in cls.assets
            cls.assets.setdefault(checksum, f"asset-{len(cls.assets) + 1}")
            return self._send(200 if duplicate else 201, {"id": cls.assets[checksum], "status": "duplicate" if duplicate else "created"})
        if path == "/albums" and self.command == "GET":
            return self._send(200, [{"id": key, "albumName": album["name"], "assetCount": len(album["ids"])} for key, album in cls.albums.items()])
        if path == "/albums" and self.command == "POST":
            key = f"album-{len(cls.albums) + 1}"
            cls.albums[key] = {"name": json.loads(raw)["albumName"], "ids": set()}
            return self._send(201, {"id": key, "albumName": cls.albums[key]["name"], "assetCount": 0})
        if path.startswith("/albums/") and path.endswith("/assets"):
            cls.albums[path.split("/")[2]]["ids"] |= set(json.loads(raw)["ids"])
            return self._send(200, [])
        if path.startswith("/albums/"):
            album = cls.albums[path.split("/")[2]]
            return self._send(200, {"id": path.split("/")[2], "albumName": album["name"], "assetCount": len(album["ids"])})
        if path == "/search/metadata":
            ids = sorted(cls.albums[json.loads(raw)["albumIds"][0]]["ids"])
            return self._send(200, {"assets": {"nextPage": None, "items": [
                {"id": key, "exifInfo": {"latitude": 42.0 if key in cls.located else None}} for key in ids]}})
        if path.startswith("/shared-links?albumId="):
            return self._send(200, [link for link in cls.links.values() if link["album"]["id"] == path.split("=")[1]])
        if path == "/shared-links" and self.command == "GET":
            return self._send(200, list(cls.links.values()))
        if path == "/shared-links" and self.command == "POST":
            body = json.loads(raw)
            key = f"link-{len(cls.links) + 1}"
            cls.links[key] = {"id": key, "key": "k" + key, "slug": body.get("slug"), "password": body.get("password"), "expiresAt": body.get("expiresAt"),
                              "allowDownload": body["allowDownload"] and body["showMetadata"], "album": {"id": body["albumId"]}}
            return self._send(201, cls.links[key])
        if path.startswith("/shared-links/") and self.command == "PATCH":
            body, link = json.loads(raw), cls.links[path.split("/")[2]]
            link.update(slug=body.get("slug"), allowDownload=body["allowDownload"] and body["showMetadata"])  # an omitted slug is cleared
            return self._send(200, {key: value for key, value in link.items() if key != "album"})
        if path.startswith("/shared-links/") and self.command == "DELETE":
            del cls.links[path.split("/")[2]]
            return self._send(200, None)
        if path.startswith("/shared-links/"):
            return self._send(200, cls.links[path.split("/")[2]])
        return self._send(404, {"message": f"no route {self.command} {path}"})

    do_GET = do_POST = do_PUT = do_PATCH = do_DELETE = _handle


class PhotosTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), FakeLibrary)
        threading.Thread(target=cls.server.serve_forever, daemon=True).start()

    @classmethod
    def tearDownClass(cls):
        cls.server.shutdown()

    def setUp(self):
        for store in (FakeLibrary.assets, FakeLibrary.albums, FakeLibrary.links, FakeLibrary.located):
            store.clear()
        FakeLibrary.methods.clear()
        self.library = photos.Library(f"http://127.0.0.1:{self.server.server_port}", "test-key")
        self.folder = pathlib.Path(self.enterContext(tempfile.TemporaryDirectory()))
        (self.folder / "DCIM").mkdir()
        for name, data in {"DCIM/a.JPG": b"one", "DCIM/b.cr3": b"two", "DCIM/c.mov": b"three", "notes.txt": b"skip", "DCIM/.hidden.jpg": b"skip"}.items():
            (self.folder / name).write_bytes(data)

    def test_import_adds_only_new_media_and_only_reads_the_source(self):
        before = {path: path.read_bytes() for path in self.folder.rglob("*") if path.is_file()}
        first = photos.import_folder(self.library, self.folder, "Shoot")
        self.assertEqual((first["files"], first["uploaded"], first["alreadyInLibrary"], first["failed"]), (3, 3, 0, []))
        (self.folder / "DCIM" / "d.jpg").write_bytes(b"four")
        second = photos.import_folder(self.library, self.folder, "Shoot")
        self.assertEqual((second["uploaded"], second["alreadyInLibrary"], second["assets"]), (1, 3, 4))
        self.assertEqual(len(FakeLibrary.albums), 1)
        self.assertEqual(len(next(iter(FakeLibrary.albums.values()))["ids"]), 4)
        self.assertEqual(before, {path: path.read_bytes() for path in before})
        self.assertNotIn("DELETE", FakeLibrary.methods)

    def test_share_is_one_link_per_album_and_an_edit_keeps_its_slug(self):
        photos.import_folder(self.library, self.folder, "Lake Day 2026")
        first = photos.share_album(self.library, "Lake Day 2026", base="https://photos.example")
        self.assertEqual((first["url"], first["download"], first["items"], first["created"]),
                         ("https://photos.example/s/lake-day-2026", True, 3, True))
        again = photos.share_album(self.library, "Lake Day 2026", download=False, base="https://photos.example")
        self.assertEqual((again["url"], again["download"], again["created"]), (first["url"], False, False))
        self.assertEqual(len(FakeLibrary.links), 1)
        photos.unshare(self.library, "lake-day-2026")
        self.assertEqual(FakeLibrary.links, {})

    def test_a_downloadable_share_of_located_photos_needs_an_explicit_yes(self):
        photos.import_folder(self.library, self.folder, "Home")
        FakeLibrary.located.add("asset-1")
        with self.assertRaisesRegex(photos.LibraryError, "1 of 3 items .* GPS position"):
            photos.share_album(self.library, "Home", base="https://photos.example")
        self.assertEqual(FakeLibrary.links, {})
        self.assertFalse(photos.share_album(self.library, "Home", download=False, base="https://photos.example")["download"])
        self.assertEqual(photos.share_album(self.library, "Home", with_location=True, base="https://photos.example")["itemsWithLocation"], 1)

    def test_a_missing_album_or_key_is_an_error_not_a_guess(self):
        with self.assertRaisesRegex(photos.LibraryError, "no album named"):
            photos.share_album(self.library, "Nope", base="https://photos.example")
        with self.assertRaisesRegex(photos.LibraryError, "401"):
            photos.Library(f"http://127.0.0.1:{self.server.server_port}", "wrong").call("GET", "/albums")


if __name__ == "__main__":
    unittest.main()
