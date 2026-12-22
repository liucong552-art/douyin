"""Optional offline browser tests. Run with Python Playwright and Chromium installed."""
import json
from pathlib import Path
import unittest
from urllib.parse import parse_qs, urlsplit

try:
    from playwright.sync_api import expect, sync_playwright
except ImportError:
    sync_playwright = None


@unittest.skipUnless(sync_playwright, "optional Playwright tests")
class UploadBrowserTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        installer = (Path(__file__).resolve().parents[1] / "install-services.sh").read_text(encoding="utf8")
        html = installer.split("<<'SIMPLECLOUD_HTML'\n")[1].split("\nSIMPLECLOUD_HTML")[0]
        # Use small slices so the test does not require a large video or a server.
        cls.html = html.replace("const CHUNK = 16 * 1024 * 1024;", "const CHUNK = 1024;")
        pw = sync_playwright().start()
        cls.addClassCleanup(pw.stop)
        cls.browser = pw.chromium.launch()
        cls.addClassCleanup(cls.browser.close)

    def setUp(self):
        self.pending = {}
        self.confirmed = set()
        self.actions = []
        self.page = self.browser.new_page(viewport=dict(width=320, height=720))
        self.addCleanup(self.page.close)
        self.page.set_default_timeout(5000)
        self.page.route("**/*", self.handle)
        self.page.goto("https://cloud.test/files")
        expect(self.page.locator("#free")).to_contain_text("可用")

    def handle(self, route):
        query = parse_qs(urlsplit(route.request.url).query)
        if not query:
            route.fulfill(content_type="text/html", body=self.html)
            return
        if "api" in query:
            reply = dict(total=100, free=80, used=20, items=[], limit=1000)
        else:
            action = query["transfer"][0]
            self.actions.append(action)
            if action == "start":
                self.count = len(json.loads(route.request.post_data)["hashes"])
                reply = dict(id="local", received=sorted(self.confirmed))
            elif action == "chunk":
                # Hold acknowledgements until the test chooses which one arrives first.
                self.pending[int(query["index"][0])] = route
                return
            elif action == "finish":
                reply = dict(complete=True)
            else:
                reply = dict(ok=True)
        route.fulfill(json=reply)

    def select_file(self):
        self.page.locator("#files").set_input_files(
            dict(name="demo.mp4", mimeType="video/mp4", buffer=b"x" * 6200)
        )

    def wait_for_chunks(self, indices):
        for _ in range(150):
            if set(self.pending) == set(indices):
                return
            self.page.wait_for_timeout(20)
        self.assertEqual(set(self.pending), set(indices))

    def acknowledge(self, index):
        self.confirmed.add(index)
        self.pending.pop(index).fulfill(json=dict(index=index))

    def test_sparse_resume_uses_only_missing_chunks(self):
        self.page.select_option("#parallel", "3")
        self.select_file()
        self.wait_for_chunks([0, 1, 2])
        self.acknowledge(2)
        self.wait_for_chunks([0, 1, 3])
        self.acknowledge(1)
        self.wait_for_chunks([0, 3, 4])
        self.page.click("#pauseAll")
        expect(self.page.locator(".job")).to_have_attribute("data-state", "paused")
        self.assertNotIn("finish", self.actions)
        self.pending.clear()
        self.page.reload()
        expect(self.page.locator("#parallel")).to_have_value("3")
        self.select_file()
        self.wait_for_chunks([0, 3, 4])
        expect(self.page.locator(".status")).to_contain_text("断点续传")
        self.assertTrue(self.page.evaluate("document.documentElement.scrollWidth <= innerWidth"))
        self.acknowledge(4)
        self.wait_for_chunks([0, 3, 5])
        self.acknowledge(5)
        self.wait_for_chunks([0, 3, 6])
        self.acknowledge(6)
        self.acknowledge(3)
        self.assertNotIn("finish", self.actions)
        self.acknowledge(0)
        expect(self.page.locator(".job")).to_have_attribute("data-state", "done")
        self.assertEqual(self.confirmed, set(range(7)))
        self.assertEqual(self.actions.count("finish"), 1)
        expect(self.page.locator("#ratio")).to_have_text("100%")

    def test_changing_limit_and_cancel(self):
        self.page.select_option("#parallel", "6")
        self.select_file()
        self.wait_for_chunks(range(6))
        self.page.select_option("#parallel", "1")
        for i in range(5):
            self.acknowledge(i)
        expect(self.page.locator(".status")).to_contain_text("已确认 5/7")
        self.assertEqual(set(self.pending), {5})
        self.acknowledge(5)
        self.wait_for_chunks([6])
        self.page.once("dialog", lambda dialog: dialog.accept())
        self.page.locator(".job").get_by_text("取消", exact=True).click()
        expect(self.page.locator("#transfers")).to_be_hidden()
        self.assertEqual(self.actions[-1], "cancel")
        self.assertNotIn("finish", self.actions)

    def test_terminal_error_stops_peers(self):
        self.page.select_option("#parallel", "3")
        self.select_file()
        self.wait_for_chunks([0, 1, 2])
        self.pending.pop(1).fulfill(status=409, json={"error": "文件已存在"})
        expect(self.page.locator(".job")).to_have_attribute("data-state", "failed")
        expect(self.page.locator(".status")).to_have_text("文件已存在")
        self.assertNotIn("finish", self.actions)
        self.assertEqual(self.actions.count("chunk"), 3)

    def test_automatic_retry_retains_other_confirmations(self):
        self.page.evaluate("Object.defineProperty(navigator, 'connection', {value: {saveData:true}})")
        self.select_file()
        self.wait_for_chunks([0])
        self.acknowledge(0)
        self.wait_for_chunks([1])
        self.pending.pop(1).fulfill(status=503, json={"error": "请稍后重试"})
        expect(self.page.locator(".status")).to_contain_text("重试")
        for index in range(1, 7):
            self.wait_for_chunks([index])
            self.acknowledge(index)
        expect(self.page.locator(".job")).to_have_attribute("data-state", "done")
        self.assertEqual(self.actions.count("chunk"), 8)
        self.assertEqual(self.actions.count("finish"), 1)

    def test_auto_reduces_concurrency_after_a_transient_error(self):
        self.page.evaluate("Object.defineProperty(navigator, 'connection', {value: {effectiveType:'4g'}})")
        self.select_file()
        initial = self.page.evaluate("AUTO_LIMIT")
        self.wait_for_chunks(range(initial))
        self.pending.pop(0).fulfill(status=503, json={"error": "网络繁忙"})
        expect(self.page.locator(".status")).to_contain_text("重试")
        self.wait_for_chunks(range(initial))
        # Current writes may finish but no new work may replace the first one.
        self.acknowledge(1)
        expect(self.page.locator(".status")).to_contain_text("已确认 1/7")
        self.assertEqual(set(self.pending), set(range(initial)) - {1})
        self.page.click("#pauseAll")
        expect(self.page.locator(".job")).to_have_attribute("data-state", "paused")
        self.assertNotIn("finish", self.actions)


if __name__ == "__main__":
    unittest.main()
