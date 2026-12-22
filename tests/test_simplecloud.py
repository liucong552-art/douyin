"""Linux integration tests for the exact SimpleCloud payload in the one-line installer."""
import base64
from concurrent.futures import ThreadPoolExecutor
import hashlib
import http.client
import json
import os
from pathlib import Path
import runpy
import sys
import tempfile
import threading
import unittest
from unittest.mock import patch
from urllib.parse import quote


@unittest.skipUnless(sys.platform.startswith("linux"), "SimpleCloud runs in the Linux cloud container")
class SimpleCloudTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        tmp = tempfile.TemporaryDirectory()
        cls.addClassCleanup(tmp.cleanup)
        base = Path(tmp.name)
        cls.root = base / "data"
        cls.root.mkdir()
        script = (Path(__file__).resolve().parents[1] / "install-services.sh").read_text(encoding="utf-8")
        for filename, tag in (("simplecloud.py", "CLOUD_SUITE_PAYLOAD_1"), ("cloud.html", "SIMPLECLOUD_HTML")):
            payload = script.split(f"<<'{tag}'\n", 1)[1].split(f"\n{tag}\n", 1)[0]
            (base / filename).write_text(payload, encoding="utf-8")
        with patch.dict(os.environ, CLOUD_USER="test", CLOUD_PASS="local", CLOUD_ROOT=str(cls.root)):
            app = runpy.run_path(str(base / "simplecloud.py"))
        cls.app = app
        cls.server = app["ThreadingHTTPServer"](("127.0.0.1", 0), app["Handler"])
        cls.addClassCleanup(cls.server.server_close)
        threading.Thread(target=cls.server.serve_forever, daemon=True).start()
        cls.addClassCleanup(cls.server.shutdown)

    def setUp(self):
        self.folder = self.root / self._testMethodName
        self.folder.mkdir()
        self.url = "/" + self.folder.name

    def request(self, url, body=None, status=200, auth=True, header=True, raw=False):
        conn = http.client.HTTPConnection(*self.server.server_address, timeout=5)
        headers = {}
        if auth:
            headers["Authorization"] = "Basic " + base64.b64encode(b"test:local").decode()
        if header:
            headers["X-SimpleCloud"] = "1"
        if isinstance(body, dict):
            body = json.dumps(body).encode()
        try:
            conn.request("GET" if body is None else "POST", url, body, headers)
            response = conn.getresponse()
            content = response.read()
            self.assertEqual(response.status, status, content[:200])
            return content if raw else json.loads(content)
        finally:
            conn.close()

    def items(self, query=""):
        return self.request(self.url + "?api=list" + query)["items"]

    def batch(self, action, items, **options):
        return self.request(self.url, dict(action=action, items=items, **options))["results"]

    def begin(self, *chunks, name="视频.mp4", status=200):
        body = dict(name=name, size=sum(map(len, chunks)),
                    hashes=[hashlib.sha256(c).hexdigest() for c in chunks])
        return self.request(self.url + "?transfer=start", body, status=status)

    def send(self, key, action, index=0, data=b"", status=200):
        return self.request(f"{self.url}?transfer={action}&id={key}&index={index}", data, status=status)

    def test_resume_and_duplicate_acknowledgements(self):
        chunk = b"a" * self.app["CHUNK"]
        key = self.begin(chunk, b"end")["id"]
        self.send(key, "chunk", 2, b"end", 400)
        self.send(key, "chunk", 0, chunk)
        self.assertEqual(self.send(key, "chunk", 0, chunk)["offset"], len(chunk))
        self.assertEqual(self.items(), [])
        self.send(key, "finish", status=400)
        resumed = self.begin(chunk, b"end")
        self.assertEqual(resumed, dict(id=key, offset=len(chunk), received=[0]))
        self.send(key, "chunk", 1, b"end")
        self.assertTrue(self.send(key, "finish")["complete"])
        self.assertTrue(self.send(key, "finish")["complete"])
        self.assertTrue(self.begin(chunk, b"end")["complete"])
        self.assertEqual((self.folder / "视频.mp4").read_bytes(), chunk + b"end")

    def test_sparse_resume_only_sends_missing_chunks(self):
        with patch.dict(self.app["transfer"].__globals__, CHUNK=4):
            chunks = [b"aaaa", b"bbbb", b"cccc", b"z"]
            key = self.begin(*chunks)["id"]
            self.assertEqual(self.send(key, "chunk", 3, chunks[3])["offset"], 0)
            self.send(key, "chunk", 1, chunks[1])
            self.send(key, "finish", status=400)
            self.assertEqual(self.begin(*chunks)["received"], [1, 3])
            self.assertEqual(self.send(key, "chunk", 0, chunks[0])["offset"], 8)
            self.assertEqual(self.begin(*chunks)["offset"], 8)
            self.assertEqual(self.send(key, "chunk", 2, chunks[2])["offset"], 13)
            self.send(key, "finish")
            self.assertEqual((self.folder / "视频.mp4").read_bytes(), b"".join(chunks))

    def test_concurrent_duplicates_and_repair(self):
        with patch.dict(self.app["transfer"].__globals__, CHUNK=4096):
            chunks = [bytes([n]) * 4096 for n in range(8)] + [b"tail"]
            key = self.begin(*chunks)["id"]
            order = [8, 6, 7, 1, 0, 4, 8, 2, 3, 5, 6, 5]
            with ThreadPoolExecutor(max_workers=6) as pool:
                answers = pool.map(lambda i: self.send(key, "chunk", i, chunks[i]), order)
                self.assertEqual([a["index"] for a in answers], order)
            self.assertEqual(self.begin(*chunks)["received"], list(range(9)))
            with (self.app["STAGING"] / (key + ".part")).open("r+b") as part:
                part.seek(4096)
                part.write(b"bad")
            self.send(key, "finish", status=400)
            self.assertEqual(self.begin(*chunks)["received"], [0, 2, 3, 4, 5, 6, 7, 8])
            self.send(key, "chunk", 1, chunks[1])
            self.send(key, "finish")
            self.assertEqual((self.folder / "视频.mp4").read_bytes(), b"".join(chunks))

    def test_upgrade_from_append_only_upload(self):
        with patch.dict(self.app["transfer"].__globals__, CHUNK=4):
            chunks = [b"aaaa", b"bbbb", b"zz"]
            key = self.begin(*chunks)["id"]
            record = self.app["STAGING"] / (key + ".json")
            meta = json.loads(record.read_bytes())
            del meta["received"]
            record.write_text(json.dumps(meta))
            record.with_suffix(".part").write_bytes(b"aaaab")
            self.assertEqual(self.begin(*chunks)["received"], [0])
            self.send(key, "chunk", 2, chunks[2])
            self.send(key, "chunk", 1, chunks[1])
            self.send(key, "finish")
            self.assertEqual((self.folder / "视频.mp4").read_bytes(), b"".join(chunks))

    def test_integrity_before_upload_and_publication(self):
        key = self.begin(b"one")["id"]
        self.send(key, "chunk", 0, b"two", 400)
        self.assertEqual(self.begin(b"one")["offset"], 0)
        self.send(key, "chunk", 0, b"one")
        self.assertNotEqual(self.begin(b"two")["id"], key)
        (self.app["STAGING"] / (key + ".part")).write_bytes(b"bad")
        self.send(key, "finish", status=400)
        self.assertEqual(self.items(), [])
        self.assertEqual(self.begin(b"one")["offset"], 0)

    def test_late_name_conflict_and_empty_file(self):
        key = self.begin(b"new")["id"]
        self.send(key, "chunk", 0, b"new")
        dest = self.folder / "视频.mp4"
        dest.write_bytes(b"old")
        self.send(key, "finish", status=409)
        self.begin(b"new", status=409)
        self.assertEqual(dest.read_bytes(), b"old")
        self.send(self.begin(name="empty")["id"], "finish")
        self.assertEqual((self.folder / "empty").stat().st_size, 0)

    def test_cancel_expiry_and_private_staging(self):
        key = self.begin(b"abc")["id"]
        self.send(key, "chunk", 0, b"abc")
        self.send(key, "cancel")
        self.send(key, "cancel")
        self.assertEqual(self.begin(b"abc")["offset"], 0)
        self.send(key, "chunk", 0, b"abc")
        stage = self.app["STAGING"]
        self.assertNotIn(stage.name, [i["path"] for i in self.request("/?api=list")["items"]])
        self.request("/" + stage.name + "/" + key + ".part", status=400)
        self.app["clean_transfers"]()
        self.assertEqual(self.begin(b"abc")["offset"], 3)
        for suffix in (".part", ".json"):
            os.utime(stage / (key + suffix), (1, 1))
        self.app["clean_transfers"]()
        self.assertFalse((stage / (key + ".part")).exists())
        self.assertFalse((stage / (key + ".json")).exists())

    def test_transfer_is_bound_to_original_directory(self):
        key = self.begin(b"abc")["id"]
        self.request("/?transfer=chunk&id=" + key + "&index=0", b"abc", status=400)
        self.send(key, "chunk", 0, b"abc")
        self.folder.rename(self.folder.with_name("renamed"))
        self.folder.mkdir()
        self.send(key, "finish", status=400)
        self.assertEqual(self.items(), [])
        self.begin(b"abc", name="bad.part", status=400)
        self.begin(b"abc", name="../bad", status=400)

    def test_page_and_auth(self):
        self.request("/", auth=False, status=401)
        self.request(self.url, {"action": "mkdir", "name": "new"}, header=False, status=403)
        self.assertFalse((self.folder / "new").exists())
        self.assertIn(b"SimpleCloud", self.request("/", raw=True))
        data = self.request("/?api=list")
        self.assertGreater(data["total"], 0)
        self.assertGreaterEqual(data["free"], 0)

    def test_names_upload_download_rename(self):
        filename = '直播 & 1+2 #%".mp4'
        encoded = quote(filename)
        self.request(self.url + "?upload=" + encoded, b"video")
        self.request(self.url + "?upload=" + encoded, b"duplicate", status=409)
        self.assertEqual(self.request(self.url + "/" + encoded, raw=True), b"video")
        self.assertEqual(len(self.items()), 1)
        self.assertNotIn("error", self.batch("rename", self.items(), name="renamed.mp4")[0])
        self.assertEqual((self.folder / "renamed.mp4").read_bytes(), b"video")
        self.request(self.url, dict(action="mkdir", name="归档"))
        self.assertTrue((self.folder / "归档").is_dir())

    def test_recursive_search_and_directories(self):
        folder = self.folder / "sub"
        folder.mkdir()
        (folder / "直播.MP4").write_bytes(b"content")
        (self.folder / "other.txt").write_text("123")
        found = self.items("&q=mp4")
        self.assertEqual([i["path"] for i in found], [self.folder.name + "/sub/直播.MP4"])
        self.assertEqual(found[0]["size"], 7)
        self.assertGreater(found[0]["modified"], 0)
        self.assertEqual(len(self.request(self.url + "?api=folders")["items"]), 1)
        items = self.items()
        preview = self.batch("preview", items)
        self.assertEqual(sum(i["size"] for i in preview), 10)
        self.assertTrue(folder.exists())
        for item, result in zip(items, preview):
            item["snapshot"] = result["snapshot"]
        self.assertFalse(any("error" in i for i in self.batch("delete", items)))
        self.assertEqual(self.items(), [])

    def test_recheck_nested_contents_after_preview(self):
        nested = self.folder / "top" / "nested"
        nested.mkdir(parents=True)
        items = self.items()
        items[0]["snapshot"] = self.batch("preview", items)[0]["snapshot"]
        (nested / "fresh").write_text("keep")
        self.assertIn("error", self.batch("delete", items)[0])
        self.assertTrue((nested / "fresh").exists())

    def test_partial_move_no_overwrite(self):
        target = self.folder / "target"
        target.mkdir()
        (target / "one").write_text("old")
        (self.folder / "one").write_text("keep")
        (self.folder / "two").write_text("move")
        (self.folder / "dir").mkdir()
        items = [i for i in self.items() if not i["path"].endswith("/target")]
        results = self.batch("move", items, dest=self.folder.name + "/target")
        self.assertEqual(sum("error" in i for i in results), 1)
        self.assertEqual((self.folder / "one").read_text(), "keep")
        self.assertEqual((target / "one").read_text(), "old")
        self.assertEqual((target / "two").read_text(), "move")
        self.assertTrue((target / "dir").is_dir())
        self.assertFalse((self.folder / "dir").exists())
        self.assertIn("error", self.batch("move", self.items("&q=target"), dest=self.folder.name + "/target/dir")[0])

    def test_stale_and_missing_items_do_not_stop_batch(self):
        changed = self.folder / "changed"
        removed = self.folder / "removed"
        ok = self.folder / "ok"
        for file in (changed, removed, ok):
            file.touch()
        items = self.items()
        removed.unlink()
        changed.write_text("changed")
        results = self.batch("delete", items)
        self.assertEqual(sum("error" in i for i in results), 2)
        self.assertEqual(changed.read_text(), "changed")
        self.assertFalse(ok.exists())

    def test_protected_roots_and_partial_uploads(self):
        protected = {"media", "backup", "files", "photos"}
        for name in protected:
            (self.root / name).mkdir()
        roots = [i for i in self.request("/?api=list")["items"] if i["path"] in protected]
        self.assertEqual(len(roots), 4)
        self.assertTrue(all(i["locked"] for i in roots))
        for action in ("move", "delete"):
            results = self.request("/", dict(action=action, items=roots, dest=self.folder.name))["results"]
            self.assertTrue(all("error" in i for i in results))
        self.assertIn("error", self.request("/", dict(action="rename", items=roots[:1], name="new"))["results"][0])
        (self.folder / "batch").mkdir()
        partial = self.folder / "batch" / "1.part"
        partial.touch()
        self.assertTrue(self.items("&q=.part")[0]["locked"])
        self.assertIn("error", self.batch("delete", self.items("&q=.part"))[0])
        self.assertIn("error", self.batch("delete", self.items())[0])
        self.assertTrue(partial.exists())

    def test_reject_overlapping_or_out_of_scope_selection(self):
        (self.folder / "prefix").mkdir()
        (self.folder / "prefix" / "prefix.txt").touch()
        items = self.items("&q=prefix")
        self.assertEqual(len(items), 2)
        for bad in (items, [items[0], items[0]], [{"path": "../other"}], [{"path": "another/item"}], []):
            self.request(self.url, dict(action="delete", items=bad), status=400)
        self.assertTrue((self.folder / "prefix" / "prefix.txt").exists())

    def test_symlinks_are_not_followed(self):
        outside = self.root.parent / "outside"
        outside.mkdir()
        (outside / "keep").touch()
        (self.folder / "link").symlink_to(outside)
        (self.folder / "inside").touch()
        self.assertEqual(self.items("&q=keep"), [])
        self.request(self.url + "/link?api=list", status=400)
        self.assertIn("error", self.batch("move", self.items(), dest=self.folder.name + "/link")[0])
        self.assertTrue((self.folder / "inside").exists())
        self.assertTrue((outside / "keep").exists())


if __name__ == "__main__":
    unittest.main()
