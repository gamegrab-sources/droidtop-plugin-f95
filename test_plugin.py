"""The F95zone plugin's tests: the Dart suite (test/plugin_test.dart up to 0.8.54) ported case for case, against
src/plugin.py with droidtop's side in memory, plus a check that the built plugin.py loads and answers.

    python3 test_plugin.py          (after ./build.sh for the built-bundle case)
"""
import base64
import importlib.util
import json
import os
import sys
import unittest
from urllib.parse import quote_plus, urlencode

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "common"))
sys.path.insert(0, os.path.join(HERE, "src"))

import plugin as p  # noqa: E402


class FakeHost:
    """droidtop's side in memory: canned answers per address, the plugin's data files, the session, notifications."""

    def __init__(self):
        self.web = {}  # url -> [status, body]
        self.files = {}
        self.requested = []
        self.browser_urls = []
        self.parsed_posts = []
        self.parsed_downloads = None
        self.parser_message = None
        self.browser_limits = []
        self.browser_replies = {}
        self.notified = []
        self.signed_in = False
        self.account = None
        self.captured = None
        self.captured_files = None
        self.contexts = True
        self.opened = None
        self.published = None
        self.copy = {}

    def __call__(self, api, op, args, version):
        key = api + " " + op
        if key == "sources parse_thread":
            self.parsed_posts.append(args["html"])
            if self.parsed_downloads is None:
                return p.Reply.error("UNSUPPORTED", "No shared parser")
            data = {"entries": self.parsed_downloads}
            if self.parser_message is not None:
                data["message"] = self.parser_message
            return p.Reply.ok(data)
        if key in ("net request", "web.session fetch"):
            url = args["url"]
            self.requested.append("%s %s" % (args.get("method") or "GET", url))
            answer = self.web.get(url, [404, ""])
            return p.Reply.ok({"status": answer[0], "url": url, "body": answer[1]})
        if key == "data read":
            data = self.files.get(args["name"])
            if data is None:
                return p.Reply.error("NOT_FOUND", "no file")
            offset = args["offset"]
            end = min(offset + args["length"], len(data))
            return p.Reply.ok({"base64": base64.b64encode(data[offset:end]).decode(), "size": len(data), "eof": end >= len(data)})
        if key == "data write":
            chunk = base64.b64decode(args["base64"])
            name = args["name"]
            self.files[name] = (self.files.get(name, b"") + chunk) if args.get("append") is True else chunk
            return p.Reply.ok({"size": len(self.files[name])})
        if key == "data move":
            data = self.files.pop(args["from"], None)
            if data is None:
                return p.Reply.error("NOT_FOUND", "no file")
            self.files[args["to"]] = data
            return p.Reply.ok({"moved": True})
        if key == "data delete":
            self.files.pop(args["name"], None)
            return p.Reply.ok({"deleted": True})
        if key == "notify post":
            self.notified.append([args["title"], args["text"]])
            return p.Reply.ok({"posted": True})
        if key == "web.session get_status":
            return p.Reply.ok({"signedIn": self.signed_in, "account": self.account})
        if key == "web.session set_account":
            self.account = args["name"]
            return p.Reply.ok({"saved": self.signed_in})
        if key == "web.session clear":
            self.signed_in = False
            return p.Reply.ok({"cleared": True})
        if key == "web.session open_in_session":
            url = args["url"]
            self.browser_urls.append(url)
            self.browser_limits.append(args.get("max", 1))
            replies = self.browser_replies.get(url)
            if replies:
                return p.Reply.ok(replies.pop(0))
            data = {"captured": self.captured is not None or bool(self.captured_files)}
            if self.captured is not None:
                data["download"] = self.captured
            if self.captured_files is not None:
                data["downloads"] = self.captured_files
            return p.Reply.ok(data)
        if key == "context open" and self.contexts:
            self.opened = args
            return p.Reply.ok({"records": 0, "conflicts": []})
        if key == "context publish" and self.contexts:
            self.published = dict(args["records"])
            return p.Reply.ok({"published": 1, "generation": 1, "lines": [], "conflicts": []})
        if key == "context copy" and self.contexts:
            return p.Reply.ok({"generation": 2, "records": self.copy})
        return p.Reply.error("UNSUPPORTED", key)

    def context(self):
        return p.Context.from_json(json.loads(self.files["context.json"].decode()))

    def put_context(self, context):
        self.files["context.json"] = json.dumps(context.to_json()).encode()


def plugin_on(host):
    return p.F95Plugin(host, client=p.F95Client(p.Services(host), pause=lambda s: None), now=lambda: 5000)


def data(reply):
    assert reply["ok"] is True, reply
    return reply["data"]


def item_facet(reply, id):
    return next(f for f in reply["data"]["items"][0]["facets"] if f["id"] == id)


def feed_url(params):
    return "https://f95zone.to/sam/latest_alpha/latest_data.php?" + urlencode(params, quote_via=quote_plus)


# The shape of api.f95checker.dev/full/{id} as it answered on 2026-10-09 (thread 93340), trimmed.
FULL = {
    "type": "14",
    "name": "Eternum",
    "version": "v0.9.5 Public",
    "developer": "Caribdis",
    "status": "1",
    "score": "4.8",
    "description": "You are moving with your best friend to the city of Kredon.",
    "downloads": json.dumps([
        ["Win/Linux", [
            ["AKIRABOX", "//a[starts-with(@href,'https://akirabox.com/')][1]"],
            ["DATANODES", "//a[starts-with(@href,'https://datanodes.to/')][1]"],
        ]],
    ]),
    "image_url": "https://attachments.f95zone.to/2023/10/3018543_f95zone_banner.png",
    "INDEX_ERROR": "",
}
FULL_URL = "https://api.f95checker.dev/full/93340?ts=0"


def fixture_mirror(index):
    return p.mirror_link(index, p.ThreadDetail.parse(93340, FULL).mirrors[index])


def record(plugin):
    return plugin.handle({"point": "library.updates", "op": "record", "args": {"source": "f95zone", "id": "93340"}})


class Threads(unittest.TestCase):
    def test_thread_links(self):
        self.assertEqual(p.parse_thread("https://f95zone.to/threads/star-harbor-v0-9-5-somedev.12345/"), 12345)
        self.assertEqual(p.parse_thread("https://f95zone.to/threads/star-harbor-v0.9.5.12345/post-6789"), 12345)
        self.assertEqual(p.parse_thread("f95zone.to/threads/12345"), 12345)
        self.assertEqual(p.parse_thread("  12345 "), 12345)
        self.assertIsNone(p.parse_thread("https://example.com/threads/12345"))
        self.assertIsNone(p.parse_thread("star harbor"))
        self.assertIsNone(p.parse_thread("0"))

    def test_resolve(self):
        plugin = plugin_on(FakeHost())
        found = data(plugin.handle({"point": "library.updates", "op": "resolve",
                                    "args": {"source": p.SOURCE_KEY, "text": "https://f95zone.to/threads/x.42/"}}))
        self.assertEqual(found["found"], {"id": "42", "url": "https://f95zone.to/threads/42/"})
        self.assertEqual(data(plugin.handle({"point": "library.updates", "op": "resolve", "args": {"text": "not a link"}})), {})

    def test_download_sign_in_message_keeps_droidtops_recovery(self):
        host = FakeHost()
        host.web[FULL_URL] = [200, json.dumps(FULL)]
        reply = plugin_on(host).job("library.updates", "download", {"id": "93340", "link": fixture_mirror(0)})
        self.assertEqual(reply, {"ok": False, "error": p.SIGN_IN_FOR_LINKS})

    def test_settings_row_asks_for_sign_in(self):
        reply = plugin_on(FakeHost()).job("ui.settings", "syncWatched", {})
        self.assertIs(reply["ok"], False)
        self.assertEqual(reply["error"], "Sign in to F95zone first")

    def test_search_cut(self):
        self.assertEqual(p.sanitize_query("The Witch's Curse: Part 2 (v0.3)"), "Witch Curse Part 2 v0 3")
        self.assertEqual(p.sanitize_query("a an the"), "")
        self.assertEqual(p.sanitize_query("Supercalifragilistic expialidocious game"), "Supercalifragilistic expialido")


class Mirrors(unittest.TestCase):
    def test_named_section_must_be_on_the_page(self):
        # A selector scoped to a named section never searches the whole post when that heading is missing.
        page = '<a href="https://akirabox.com/f/1">AKIRABOX</a>'
        sel = "//a[starts-with(@href,'https://akirabox.com/')][1]"
        self.assertIsNone(p.resolve_mirror(page, sel, label="AKIRABOX", section="Win/Linux"))
        self.assertEqual(p.resolve_mirror(page, sel, label="AKIRABOX"), "https://akirabox.com/f/1")


    def test_token_survives_reordering(self):
        first = p.Mirror("Windows", "First host", "https://f95zone.to/link/one")
        chosen = p.Mirror("Windows", "Chosen host", "https://f95zone.to/link/two")
        token = p.mirror_link(1, chosen)
        self.assertEqual(p.mirror_for(p.ThreadDetail(1, "Game", mirrors=[chosen, first]), token), 0)
        self.assertIsNone(p.mirror_for(p.ThreadDetail(1, "Game", mirrors=[chosen, first, chosen]), token))

    def test_fallback_within_named_section(self):
        chosen = p.Mirror("Windows", "Primary", "//a[starts-with(@href,'https://primary.example/')][1]")
        linux = p.Mirror("Linux", "Linux only", "//a[starts-with(@href,'https://linux.example/')][1]")
        fallback = p.Mirror("Windows", "Backup", "//a[starts-with(@href,'https://backup.example/')][1]")
        detail = p.ThreadDetail(1, "Game", mirrors=[chosen, linux, fallback])
        linux_page = '<strong>Linux:</strong><a href="https://linux.example/file">Linux only</a>'
        backup_page = '<strong>Windows:</strong><a href="https://backup.example/file">Backup</a>'
        primary_page = '<strong>Windows:</strong><a href="https://primary.example/file">Primary</a>'
        self.assertIsNone(p.mirror_for_download(detail, linux_page, 0))
        self.assertIs(p.mirror_for_download(detail, linux_page + backup_page, 0)[0], fallback)
        self.assertIs(p.mirror_for_download(detail, primary_page + backup_page, 0)[0], chosen)
        self.assertIs(p.mirror_for_download(detail, primary_page + backup_page, 0, skip_url="https://primary.example/file")[0], fallback)
        self.assertIsNone(p.mirror_for_download(detail, primary_page + linux_page, 0, skip_url="https://primary.example/file"))

    def test_fallback_not_between_named_and_unlabeled(self):
        named = p.Mirror("Downloads", "Named", "//a[starts-with(@href,'https://named.example/')][1]")
        unlabeled = p.Mirror("Downloads", "Unlabeled", "//a[starts-with(@href,'https://unlabeled.example/')][1]",
                             has_section_heading=False)
        detail = p.ThreadDetail(1, "Game", mirrors=[named, unlabeled])
        named_page = '<strong>Downloads:</strong><a href="https://named.example/file">Named</a>'
        unlabeled_page = '<a href="https://unlabeled.example/file">Unlabeled</a>'
        self.assertIs(p.mirror_for_download(detail, named_page, 0)[0], named)
        self.assertIs(p.mirror_for_download(detail, unlabeled_page, 1)[0], unlabeled)
        self.assertIsNone(p.mirror_for_download(detail, unlabeled_page, 0))
        self.assertIsNone(p.mirror_for_download(detail, named_page, 1))

    def test_fallback_stays_in_indexed_group(self):
        detail = p.ThreadDetail.parse(1, {"downloads": [
            ["Windows", [
                ["Primary", "//a[starts-with(@href,'https://primary.example/')]"],
                ["Backup", "//a[starts-with(@href,'https://backup.example/')]"],
            ]],
            ["Windows", [["Other build", "//a[starts-with(@href,'https://other.example/')]"]]],
        ]})
        other = '<strong>Windows:</strong><a href="https://other.example/file">Other build</a>'
        backup = '<strong>Windows:</strong><a href="https://backup.example/file">Backup</a>'
        self.assertIsNone(p.mirror_for_download(detail, other, 0))
        self.assertIs(p.mirror_for_download(detail, other + backup, 0)[0], detail.mirrors[1])

    def test_href_only(self):
        page = """
          <strong>Windows:</strong>
          <a data-href="https://mirror.example/no-link">Linux</a>
          <a title='text with href="https://mirror.example/title"'
             href=https://mirror.example/real data-href="https://mirror.example/preview">Mirror</a>
        """
        self.assertEqual(p.resolve_mirror(page, "//a[starts-with(@href,'https://mirror.example/')][1]", label="Mirror",
                                          section="Windows"), "https://mirror.example/real")

    def test_repeated_platform_headings(self):
        page = """
          <strong>Windows:</strong><a href="https://mirror.example/first">Other</a>
          <strong>Linux:</strong><a href="https://mirror.example/linux">Selected</a>
          <strong>Win:</strong><a href="https://mirror.example/later">Selected</a>
        """
        sel = "//a[starts-with(@href,'https://mirror.example/')][2]"
        self.assertEqual(p.resolve_mirror(page, sel, section="Windows", label="Selected"), "https://mirror.example/later")
        self.assertEqual(p.resolve_mirror(page, sel, section="Linux", label="Selected"), "https://mirror.example/linux")
        self.assertIsNone(p.resolve_mirror(page, sel, section="Mac", label="Selected"))

    def test_named_and_unheaded_downloads(self):
        label, selector = "Mirror host", "//a[contains(@href,'mirror.example')]"
        detail = p.ThreadDetail.parse(1, {"downloads": [["Downloads", [[label, selector]]], ["  ", [[label, selector]]]]})
        named, unheaded = detail.mirrors
        self.assertEqual(named.section, unheaded.section)
        self.assertTrue(named.has_section_heading)
        self.assertFalse(unheaded.has_section_heading)
        reordered = p.ThreadDetail(1, "Game", mirrors=[unheaded, named])
        self.assertEqual(p.mirror_for(reordered, p.mirror_link(0, named)), 1)
        self.assertEqual(p.mirror_for(reordered, p.mirror_link(1, unheaded)), 0)
        old = "0:" + p._json(["Downloads", label, selector])
        self.assertIsNone(p.mirror_for(reordered, old))
        self.assertEqual(p.mirror_for(p.ThreadDetail(1, "Game", mirrors=[named]), old), 0)

    def test_token_text_is_unchanged_from_the_dart_plugin(self):
        # Tokens saved by 0.8.x records must still match: jsonEncode's compact form.
        self.assertEqual(fixture_mirror(0), '0:["Win/Linux","AKIRABOX","//a[starts-with(@href,\'https://akirabox.com/\')][1]",true]')

    def test_details_from_index(self):
        d = p.ThreadDetail.parse(93340, FULL)
        self.assertEqual(d.name, "Eternum")
        self.assertEqual(d.version, "v0.9.5 Public")
        self.assertEqual(d.engine, "Ren'Py")
        self.assertEqual(d.status, "In development")
        self.assertEqual([m.label for m in d.mirrors], ["AKIRABOX", "DATANODES"])
        self.assertIsNone(p.version_or_none("N/A"))

    def test_item_page_bundles(self):
        item = p.item_page_of(p.ThreadDetail.parse(93340, FULL), addresses={1: "https://datanodes.to/f/2"})
        self.assertEqual(item["id"], "93340")
        facets = {f["kind"]: f for f in item["facets"]}
        for kind in ("metadata", "image", "download", "links"):
            self.assertIn(kind, facets)
        self.assertEqual(facets["metadata"]["title"], "Eternum")
        self.assertEqual(facets["metadata"]["status"], "ongoing")
        self.assertEqual(facets["image"]["url"], FULL["image_url"])
        entries = facets["download"]["entries"]
        self.assertEqual([e["host"] for e in entries], ["AKIRABOX", "DATANODES"])
        self.assertNotIn("url", entries[0])
        self.assertEqual(entries[1]["url"], "https://datanodes.to/f/2")
        self.assertTrue(all(e.get("link") is not None for e in entries))
        self.assertEqual(facets["links"]["entries"][0]["url"], "https://f95zone.to/threads/93340/")

    def test_systems(self):
        self.assertEqual(p.systems_of("Win/Linux"), ["windows", "linux"])
        self.assertEqual(p.systems_of("PC"), ["windows"])
        self.assertEqual(p.systems_of("MAC"), ["mac"])
        self.assertEqual(p.systems_of("Android (APK)"), ["android"])
        self.assertEqual(p.systems_of("Linux x64"), ["linux"])
        self.assertEqual(p.systems_of("Extras"), [])
        item = p.item_page_of(p.ThreadDetail.parse(93340, FULL))
        download = next(f for f in item["facets"] if f["kind"] == "download")
        self.assertTrue(all(",".join(e["systems"]) == "windows,linux" for e in download["entries"]))

    def test_selector(self):
        html = ('<a href="https://datanodes.to/a">x</a> <a class="link" href="https://akirabox.com/one">1</a>'
                '<a href="https://akirabox.com/two">2</a>')
        self.assertEqual(p.resolve_mirror(html, "//a[starts-with(@href,'https://akirabox.com/')][1]"), "https://akirabox.com/one")
        self.assertEqual(p.resolve_mirror(html, "//a[starts-with(@href,'https://akirabox.com/')][2]"), "https://akirabox.com/two")
        self.assertIsNone(p.resolve_mirror(html, "//a[starts-with(@href,'https://mega.nz/')][1]"))
        self.assertIsNone(p.resolve_mirror(html, '//div[@id="x"]'))
        self.assertEqual(p.resolve_mirror(html, "https://f95zone.to/masked/abc/1/2"), "https://f95zone.to/masked/abc/1/2")

    def test_first_post_and_stale_count(self):
        page = ('<html data-logged-in="true"><body>'
                '<a href="https://pixeldrain.com/u/sig">sig</a>'
                '<article class="message message--post message-threadStarterPost"><article class="message-body">'
                '<b>vSteam Build</b>: <a class="link link--external" href="https://mega.nz/file/m">MEGA</a> - '
                '<a class="link link--external" href="https://pixeldrain.com/u/steam"><span>PIXELDRAIN</span></a>'
                '</article></article>'
                '<article class="message message--post"><a href="https://pixeldrain.com/u/reply">PIXELDRAIN</a></article>'
                '</body></html>')
        sel = "//a[starts-with(@href,'https://pixeldrain.com/')][2]"
        self.assertEqual(p.resolve_mirror(page, sel, label="PIXELDRAIN", section="vSteam Build"), "https://pixeldrain.com/u/steam")
        self.assertEqual(p.resolve_mirror(page, sel), "https://pixeldrain.com/u/steam")
        self.assertEqual(p.resolve_mirror(page, "//a[starts-with(@href,'https://mega.nz/')][1]", label="MEGA"), "https://mega.nz/file/m")
        self.assertIsNone(p.resolve_mirror(page, "//a[starts-with(@href,'https://gofile.io/')][1]", label="GOFILE"))
        self.assertNotIn("u/reply", p.starter_post(page))
        self.assertNotIn("u/sig", p.starter_post(page))

    def test_label_under_heading(self):
        page = ('<article class="message message-threadStarterPost">'
                'Win: <a href="https://pixeldrain.com/u/w">PIXELDRAIN</a> '
                'Linux: <a href="https://pixeldrain.com/u/l">PIXELDRAIN</a></article>')
        sel = "//a[starts-with(@href,'https://pixeldrain.com/')][5]"
        self.assertEqual(p.resolve_mirror(page, sel, label="PIXELDRAIN", section="Linux"), "https://pixeldrain.com/u/l")
        self.assertEqual(p.resolve_mirror(page, sel, label="PIXELDRAIN", section="Win"), "https://pixeldrain.com/u/w")


class Updates(unittest.TestCase):
    def test_fast_check_parse(self):
        self.assertEqual(p.parse_fast_check('{"93340":1791409117}', [93340, 1]), {93340: 1791409117})
        self.assertIsNone(p.parse_fast_check('"Invalid thread IDs"', [1]))
        with self.assertRaises(p.HostError):
            p.parse_fast_check('{"INDEX_ERROR":"busy"}', [1])

    def test_check_asks_only_changed_and_says_once(self):
        host = FakeHost()
        plugin = plugin_on(host)
        host.web["https://api.f95checker.dev/fast?ids=93340"] = [200, '{"93340":100}']
        host.web["https://api.f95checker.dev/full/93340?ts=100"] = [200, json.dumps(FULL)]
        check = {"point": "library.updates", "op": "check", "args": {"ids": ["93340"]}}
        self.assertEqual(data(plugin.handle(check))["answers"],
                         [{"id": "93340", "version": "v0.9.5 Public", "url": "https://f95zone.to/threads/93340/"}])
        self.assertEqual(host.notified, [])
        host.requested.clear()
        plugin.handle(check)
        self.assertEqual(host.requested, ["GET https://api.f95checker.dev/fast?ids=93340"])
        host.web["https://api.f95checker.dev/fast?ids=93340"] = [200, '{"93340":200}']
        host.web["https://api.f95checker.dev/full/93340?ts=200"] = [200, json.dumps(dict(FULL, version="v0.9.6 Public"))]
        plugin.handle(check)
        self.assertEqual(host.notified[0][1], "Eternum: v0.9.6 Public")
        plugin.handle(check)
        self.assertEqual(len(host.notified), 1)

    def test_index_page_falls_back_to_thread(self):
        host = FakeHost()
        host.web["https://api.f95checker.dev/fast?ids=93340"] = [200, "<html><title>Just a moment...</title></html>"]
        host.web["https://f95zone.to/threads/93340/"] = [200, '<html data-logged-in="true"><title>VN - Ren&#039;Py - Eternum [v0.9.6 Public] [Caribdis] | F95zone</title></html>']
        reply = data(plugin_on(host).handle({"point": "library.updates", "op": "check", "args": {"ids": ["93340"]}}))
        self.assertEqual(reply["answers"], [{"id": "93340", "version": "v0.9.6 Public", "url": "https://f95zone.to/threads/93340/"}])

    def test_unreadable_thread_page_says_why(self):
        host = FakeHost()
        host.web["https://api.f95checker.dev/fast?ids=5"] = [200, "not json"]
        host.web["https://f95zone.to/threads/5/"] = [200, "<html><title>Just a moment...</title></html>"]
        check = {"point": "library.updates", "op": "check", "args": {"ids": ["5"]}}
        self.assertEqual(plugin_on(host).handle(check)["error"]["code"], "BROWSER_CHECK_REQUIRED")
        host.web["https://f95zone.to/threads/5/"] = [200, '<html data-logged-in="true"><body>new layout</body></html>']
        self.assertIn("layout may have changed", plugin_on(host).handle(check)["error"]["message"])

    def test_thread_title(self):
        self.assertEqual(p.parse_thread_title("<title>Eternum [v0.9.6 Public] [Caribdis] | F95zone</title>"),
                         {"name": "Eternum", "version": "v0.9.6 Public"})
        self.assertEqual(p.parse_thread_title("<title>Thief of Hearts [Ep. 3] [Dev] | F95zone</title>")["name"], "Thief of Hearts")
        self.assertEqual(p.parse_thread_title("<title>Game [Final] [Dev] | F95zone</title>")["version"], "Final")
        self.assertEqual(p.parse_thread_title("<title>VN - Ren&#039;Py - Completed - Being a DIK - Season 2 [v0.8] [DrPinkCake] | F95zone</title>")["name"],
                         "Being a DIK - Season 2")
        self.assertEqual(p.parse_thread_title("<title>Thief of Hearts [Ep. 3] [Dev] | F95zone</title>")["version"], "Ep. 3")
        self.assertIsNone(p.parse_thread_title("<title>F95zone</title>"))
        self.assertIsNone(p.parse_thread_title("<html></html>"))
        self.assertIn("browser check", p.index_not_data("<html><title>Just a moment...</title></html>"))
        self.assertIn("web page instead of data", p.index_not_data("<html>error</html>"))

    def test_unknown_thread_is_gone(self):
        host = FakeHost()
        host.web["https://api.f95checker.dev/fast?ids=7"] = [200, "{}"]
        reply = data(plugin_on(host).handle({"point": "library.updates", "op": "check", "args": {"ids": ["7"]}}))
        self.assertEqual(reply["answers"], [{"id": "7", "gone": True}])

    def test_matches_watch_list_first(self):
        host = FakeHost()
        host.put_context(p.Context(watched={93340: p.WatchedThread(93340, "Eternum", 1, installed="v0.9.4")}))
        host.web[feed_url({"cmd": "list", "cat": "games", "page": "1", "search": "Eternum", "sort": "likes", "rows": "15"})] = [
            200, json.dumps({"status": "ok", "msg": {"data": [
                {"thread_id": 93340, "title": "Eternum", "creator": "Caribdis", "version": "v0.9.5 Public"},
                {"thread_id": 5, "title": "Eternum Mod", "creator": "someone"},
            ]}})]
        candidates = data(plugin_on(host).handle({"point": "library.updates", "op": "match",
                                                  "args": {"title": "Eternum", "versions": ["0.9.4"]}}))["candidates"]
        self.assertEqual([c["id"] for c in candidates], ["93340", "5"])
        self.assertEqual(candidates[0]["note"], "On your watch list, v0.9.4 installed")


class WatchList(unittest.TestCase):
    def test_merges_both_ways(self):
        context = p.Context(site_synced_at=100, watched={
            1: p.WatchedThread(1, "Kept", 50),
            2: p.WatchedThread(2, "Unwatched on the site", 50),
            3: p.WatchedThread(3, "Watched here since", 150),
            4: p.WatchedThread(4, "Unwatched here since", 150, watched=False),
        })
        site = {1: "Kept", 4: "Unwatched here since", 9: "New on the site"}
        self.assertEqual(context.pending_for_site(site), {3: True, 4: False})
        del site[4]
        site[3] = "Watched here since"
        context.merge_site(site, 200)
        self.assertEqual({w.id for w in context.active}, {1, 3, 9})
        self.assertFalse(context.watched[2].watched)
        self.assertEqual(context.site_synced_at, 200)

    def test_page_parsing(self):
        html = ('<html data-csrf="123,abc"><div class="structItem"><a href="/threads/eternum.93340/" '
                'data-tp-primary="on" data-xf-init="preview-tooltip">Eternum</a></div>'
                '<a href="/threads/other.5/unread">not primary</a></html>')
        self.assertEqual(p.watched_threads(html), {93340: "Eternum"})
        self.assertEqual(p.csrf_token(html), "123,abc")

    def test_watch_switch(self):
        host = FakeHost()
        plugin = plugin_on(host)
        host.web[FULL_URL] = [200, json.dumps(FULL)]
        off = item_facet(record(plugin), "watch")
        self.assertEqual(off["kind"], "toggle")
        self.assertIs(off["value"], False)
        self.assertEqual(off["call"]["kind"], "job")
        kept = plugin.job("ui.facets", "setWatched", dict(off["call"]["args"], value=True))
        self.assertIn("Sign in to F95zone", kept["values"]["message"])
        self.assertIs(item_facet(record(plugin), "watch")["value"], True)
        self.assertEqual(host.context().watched[93340].name, "Eternum")

    def test_change_publishes_copy(self):
        host = FakeHost()
        plugin_on(host).job("ui.facets", "setWatched", {"id": "93340", "name": "Eternum", "value": True})
        self.assertIsNotNone(host.opened)
        names = [f["name"] for f in host.opened["fields"]]
        self.assertIn("installed", names)
        self.assertIn("notes", names)
        self.assertEqual(host.published["93340"]["name"], "Eternum")
        self.assertEqual(host.published["93340"]["installed"], "")
        self.assertEqual(host.context().copy_keys, {93340})

    def test_received_copy(self):
        host = FakeHost()
        plugin = plugin_on(host)
        plugin.job("ui.facets", "setWatched", {"id": "1", "name": "One", "value": True})
        plugin.job("ui.facets", "setWatched", {"id": "2", "name": "Two", "value": True})
        before = host.context()
        before.watched[3] = p.WatchedThread(3, "Three", 1)
        host.put_context(before)
        host.copy = {
            "1": {"name": "One", "version": "0.3", "installed": "0.2", "finished": "", "notes": ""},
            "4": {"name": "Four", "version": "1.0", "installed": "", "finished": "", "notes": "from the PC"},
        }
        self.assertEqual(plugin.on_event("context.received"), {"ok": True})
        after = host.context()
        self.assertEqual(after.watched[1].installed, "0.2")
        self.assertEqual(after.watched[1].version, "0.3")
        self.assertIsNone(after.watched[1].finished)
        self.assertFalse(after.watched[2].watched)
        self.assertTrue(after.watched[3].watched)
        self.assertEqual(after.watched[4].notes, "from the PC")
        self.assertEqual(after.copy_keys, {1, 4})

    def test_without_context_sync(self):
        host = FakeHost()
        host.contexts = False
        self.assertIs(plugin_on(host).job("ui.facets", "setWatched", {"id": "7", "name": "Seven", "value": True})["ok"], True)
        self.assertTrue(host.context().watched[7].watched)
        self.assertEqual(host.context().copy_keys, set())

    def test_incomplete_list_preserves_state(self):
        for status, body, code in [(503, "unavailable", "FAILED"),
                                   (200, "<title>Just a moment</title>", "BROWSER_CHECK_REQUIRED"),
                                   (200, '<html data-logged-in="false">sign in</html>', "SIGN_IN_REQUIRED"),
                                   (429, "slow down", "RATE_LIMITED")]:
            with self.subTest(code=code):
                host = FakeHost()
                host.signed_in = True
                host.put_context(p.Context(site_synced_at=1000, watched={42: p.WatchedThread(42, "Keep me", 100)}))
                original = host.files["context.json"]
                host.web["https://f95zone.to/watched/threads?page=1"] = [200, '<html data-csrf="token"><a data-tp-primary="on" href="/threads/one.1/">One</a><a class="pageNav-jump--next">Next</a></html>']
                host.web["https://f95zone.to/watched/threads?page=2"] = [status, body]
                with self.assertRaises(p.HostError) as raised:
                    plugin_on(host).sync_watched()
                self.assertEqual(raised.exception.code, code)
                self.assertEqual(host.files["context.json"], original)
                self.assertIsNone(host.published)
                self.assertEqual([r for r in host.requested if r.startswith("POST")], [])

    def test_unconfirmed_change_stays_pending(self):
        for response in ["<html>unexpected page</html>", '{"status":"error"}']:
            with self.subTest(response=response):
                host = FakeHost()
                host.signed_in = True
                host.put_context(p.Context(site_synced_at=1000, watched={42: p.WatchedThread(42, "Pending", 2000)}))
                original = host.files["context.json"]
                host.web["https://f95zone.to/watched/threads?page=1"] = [200, '<html data-csrf="token"><p>You are not watching any threads.</p></html>']
                host.web["https://f95zone.to/threads/42/watch"] = [200, response]
                with self.assertRaises(p.HostError) as raised:
                    plugin_on(host).sync_watched()
                self.assertEqual(raised.exception.code, "FAILED")
                self.assertEqual(host.files["context.json"], original)
                self.assertIsNone(host.published)

    def test_complete_empty_list_removes(self):
        host = FakeHost()
        host.signed_in = True
        host.put_context(p.Context(site_synced_at=1000, watched={42: p.WatchedThread(42, "Removed on site", 100)}))
        host.web["https://f95zone.to/watched/threads?page=1"] = [200, '<html data-csrf="token"><p>You are not watching any threads.</p></html>']
        plugin_on(host).sync_watched()
        saved = host.context()
        self.assertFalse(saved.watched[42].watched)
        self.assertEqual(saved.site_synced_at, 5000)

    def test_sign_in_event(self):
        host = FakeHost()
        host.signed_in = True
        host.web["https://f95zone.to/watched/threads?page=1"] = [200, '<html data-csrf="1,a"><span class="p-navgroup-user-linkText">Reader &amp; Co</span><a href="/threads/x.93340/">x</a></html>']
        self.assertEqual(plugin_on(host).on_event("web.session.signed_in"), {"ok": True})
        self.assertEqual(host.account, "Reader & Co")
        self.assertIn("GET https://f95zone.to/watched/threads?page=1", host.requested)
        self.assertIsNone(p.account_name("<p>no navigation</p>"))

    def test_sync_sends_watch_with_form_token(self):
        host = FakeHost()
        host.signed_in = True
        host.put_context(p.Context(site_synced_at=1000, watched={42: p.WatchedThread(42, "Watch me", 2000)}))
        host.web["https://f95zone.to/watched/threads?page=1"] = [200, '<html data-csrf="1,a"><p>You are not watching any threads.</p></html>']
        host.web["https://f95zone.to/threads/42/watch"] = [200, '{"status":"ok"}']
        self.assertEqual(plugin_on(host).sync_watched(), "Watch list: 1 threads, 1 changes sent to F95zone")
        self.assertIn("POST https://f95zone.to/threads/42/watch", host.requested)


class Downloads(unittest.TestCase):
    def test_download_needs_session(self):
        host = FakeHost()
        plugin = plugin_on(host)
        host.web[FULL_URL] = [200, json.dumps(FULL)]
        args = {"ref": {"id": "93340"}, "values": {"mirror": fixture_mirror(0)}}
        self.assertIs(plugin.job("library.sources", "acquire", args)["ok"], False)
        host.signed_in = True
        host.web["https://f95zone.to/threads/93340/"] = [200, '<strong>Win/Linux:</strong><a href="https://akirabox.com/f/1">AKIRABOX</a>']
        host.captured = {"url": "https://dl.akirabox.com/1", "fileName": "Eternum-0.9.5-pc.zip", "session": "w-1"}
        result = plugin.job("library.sources", "acquire", args)
        self.assertIs(result["ok"], True)
        self.assertEqual(json.loads(result["values"]["download"]), host.captured)
        self.assertEqual(result["values"]["engine"], "renpy")

    def test_acquire_fallback_after_expiry(self):
        primary, alternate = "https://akirabox.com/f/1", "https://datanodes.to/f/2"
        host = FakeHost()
        host.signed_in = True
        plugin = plugin_on(host)
        host.web[FULL_URL] = [200, json.dumps(FULL)]
        host.web["https://f95zone.to/threads/93340/"] = [200, '<strong>Win/Linux:</strong><a href="%s">AKIRABOX</a><a href="%s">DATANODES</a>' % (primary, alternate)]
        args = {"ref": {"id": "93340"}, "values": {"mirror": fixture_mirror(0)}}
        downloads = [
            {"url": "https://dl.datanodes.to/2", "fileName": "game.001", "session": "w-2"},
            {"url": "https://dl.datanodes.to/3", "fileName": "game.002", "session": "w-3"},
        ]
        host.browser_replies[primary] = [{"captured": False, "expired": True}, {"captured": False, "expired": True}]
        host.browser_replies[alternate] = [{"captured": True, "downloads": downloads}]
        result = plugin.job("library.sources", "acquire", args)
        self.assertIs(result["ok"], True)
        self.assertEqual(host.browser_urls, [primary, primary, alternate])
        self.assertEqual(host.browser_limits, [16, 16, 16])
        self.assertEqual(json.loads(result["values"]["downloads"]), downloads)
        host.browser_urls.clear()
        host.browser_replies[primary] = [{"captured": False}]
        self.assertIs(plugin.job("library.sources", "acquire", args)["ok"], False)
        self.assertEqual(host.browser_urls, [primary])

    def test_open_thread(self):
        host = FakeHost()
        host.signed_in = True
        plugin = plugin_on(host)
        view = p.detail_view(p.ThreadDetail(93340, "Game", engine_id="renpy"), signed_in=True)
        item = next(i for i in view["sections"][0]["items"] if i["id"] == "open-thread")
        action = item["action"]
        self.assertEqual(action["op"], "acquire")
        args = action["args"]
        self.assertEqual(args["ref"], {"id": "93340"})
        self.assertIs(args["openThread"], True)
        self.assertEqual(args["engine"], "renpy")
        closed = plugin.job("library.sources", action["op"], args)
        self.assertEqual(closed, {"ok": False, "error": "The thread closed without a download."})
        host.captured = {"url": "https://dl.akirabox.com/1", "fileName": "game.zip", "session": "w-1"}
        captured = plugin.job("library.sources", action["op"], args)
        self.assertEqual(json.loads(captured["values"]["download"]), host.captured)
        self.assertEqual(captured["values"]["engine"], "renpy")
        host.captured_files = [host.captured, {"url": "https://dl.akirabox.com/2", "fileName": "game-patch.zip", "session": "w-2"}]
        multiple = plugin.job("library.sources", action["op"], args)
        self.assertNotIn("download", multiple["values"])
        self.assertEqual(json.loads(multiple["values"]["downloads"]), host.captured_files)
        self.assertEqual(multiple["values"]["engine"], "renpy")
        self.assertEqual(host.browser_urls, ["https://f95zone.to/threads/93340/"] * 3)
        self.assertEqual(host.browser_limits, [16] * 3)
        host.captured_files = [host.captured, {"url": "https://dl.akirabox.com/missing-handoff"}]
        incomplete = plugin.job("library.sources", action["op"], args)
        self.assertIs(incomplete["ok"], False)
        self.assertIn("incomplete download selection", incomplete["error"])
        self.assertNotIn("values", incomplete)

    def test_record_and_picked_mirror(self):
        host = FakeHost()
        plugin = plugin_on(host)
        host.web[FULL_URL] = [200, json.dumps(dict(FULL, tags="[2, 139, 9999]", votes="310", last_updated="1700000000"))]
        reply = record(plugin)
        self.assertNotIn("record", reply["data"])
        meta = item_facet(reply, "meta")
        self.assertEqual(meta["title"], "Eternum")
        self.assertEqual(meta["tags"], ["2dcg", "voyeurism"])
        self.assertEqual(meta["votes"], 310)
        self.assertEqual(meta["updated"], 1700000000000)
        entries = item_facet(reply, "dl")["entries"]
        self.assertEqual([e["link"] for e in entries], [fixture_mirror(0), fixture_mirror(1)])
        self.assertEqual(entries[0]["section"], "Win/Linux")
        host.signed_in = True
        host.web["https://f95zone.to/threads/93340/"] = [200, '<strong>Win/Linux:</strong><a href="https://datanodes.to/f/2">DATANODES</a>']
        host.captured = {"url": "https://dl.datanodes.to/2", "fileName": "Eternum-0.9.6-pc.zip", "session": "w-2"}
        download = {"source": "f95zone", "id": "93340", "link": fixture_mirror(1), "version": "0.9.5"}
        result = plugin.job("library.updates", "download", download)
        self.assertEqual(json.loads(result["values"]["download"]), host.captured)
        host.captured_files = [host.captured, {"url": "https://dl.datanodes.to/3", "fileName": "Eternum-0.9.6-patch.zip", "session": "w-3"}]
        multiple = plugin.job("library.updates", "download", download)
        self.assertEqual(json.loads(multiple["values"]["downloads"]), host.captured_files)
        self.assertEqual(host.browser_limits, [16, 16])
        moved = plugin.job("library.updates", "download", {"source": "f95zone", "id": "93340", "link": "1:MEGA"})
        self.assertIs(moved["ok"], False)

    def test_guest_page(self):
        self.assertTrue(p.guest_page('<!DOCTYPE html><html id="XF" lang="en-US" data-logged-in="false" class="has-no-js">'))
        self.assertFalse(p.guest_page('<html id="XF" data-logged-in="true">'))
        self.assertFalse(p.guest_page("<html><head><title>Just a moment...</title>"))

    def test_guest_session_cleared(self):
        host = FakeHost()
        plugin = plugin_on(host)
        host.web[FULL_URL] = [200, json.dumps(FULL)]
        host.signed_in = True
        host.web["https://f95zone.to/threads/93340/"] = [200, '<html id="XF" data-logged-in="false"><a href="https://f95zone.to/login/">Log in</a>']
        self.assertTrue(all("url" not in d for d in item_facet(record(plugin), "dl")["entries"]))
        self.assertFalse(host.signed_in)
        host.signed_in = True
        link = {"source": "f95zone", "id": "93340", "link": fixture_mirror(1)}
        self.assertEqual(plugin.job("library.updates", "download", link), {"ok": False, "error": p.SIGN_IN_FOR_LINKS})
        self.assertFalse(host.signed_in)
        self.assertEqual(plugin.job("library.updates", "download", link)["error"], p.SIGN_IN_FOR_LINKS)

    def test_signed_in_record_has_addresses(self):
        host = FakeHost()
        plugin = plugin_on(host)
        host.web[FULL_URL] = [200, json.dumps(FULL)]
        host.signed_in = True
        host.web["https://f95zone.to/threads/93340/"] = [200, '<strong>Win/Linux:</strong><a href="https://datanodes.to/f/2">DATANODES</a>']
        downloads = item_facet(record(plugin), "dl")["entries"]
        self.assertEqual(downloads[1]["url"], "https://datanodes.to/f/2")
        self.assertNotIn("url", downloads[0])
        self.assertEqual(downloads[0]["link"], fixture_mirror(0))

    def test_shared_parser(self):
        host = FakeHost()
        host.signed_in = True
        plugin = plugin_on(host)
        host.web[FULL_URL] = [200, json.dumps(FULL)]
        host.web["https://f95zone.to/threads/93340/"] = [200,
            '<article class="message message-threadStarterPost"><div class="bbWrapper">DOWNLOAD</div></article>'
            '<article class="message"><div class="bbWrapper">Later reply</div></article>']
        host.parsed_downloads = [
            {"section": "Win/Linux", "build": "Steam Build", "host": "PIXELDRAIN", "label": "PIXELDRAIN",
             "url": "https://pixeldrain.com/u/build", "kind": "page", "role": "build", "official": True, "systems": ["windows", "linux"]},
            {"section": "Extras", "host": "GOFILE", "label": "Unofficial port",
             "url": "https://gofile.io/d/extra", "kind": "page", "role": "extra", "official": False},
        ]
        self.assertEqual(item_facet(record(plugin), "dl")["entries"], host.parsed_downloads)
        self.assertIn("DOWNLOAD", host.parsed_posts[0])
        self.assertNotIn("Later reply", host.parsed_posts[0])
        host.web[FULL_URL] = [200, json.dumps(dict(FULL, downloads=[]))]
        self.assertEqual(item_facet(record(plugin), "dl")["entries"], host.parsed_downloads)
        host.parsed_downloads = []
        host.parser_message = "The page has no known layout"
        self.assertEqual(item_facet(record(plugin), "dl-status")["sub"], "The page has no known layout. Open the thread to choose a mirror.")


class Metadata(unittest.TestCase):
    def feed(self, host, query, threads):
        host.web[feed_url({"cmd": "list", "cat": "games", "page": "1", "search": query, "sort": "likes", "rows": "15"})] = [
            200, json.dumps({"status": "ok", "msg": {"data": threads}})]

    def match(self, host, args):
        return data(plugin_on(host).handle({"point": "library.metadata", "op": "match", "args": args}))["candidates"]

    def test_linked_game(self):
        host = FakeHost()
        reply = data(plugin_on(host).handle({"point": "library.metadata", "op": "match",
                                             "args": {"title": "Anything", "sourceLinks": {"f95zone": "93340"}}}))
        self.assertEqual(reply["candidates"], [{"ids": {"thread": "93340"}, "confidence": 1.0}])
        self.assertEqual(host.requested, [])

    def test_one_exact_name(self):
        host = FakeHost()
        self.feed(host, "Eternum", [{"thread_id": 93340, "title": "Eternum"}, {"thread_id": 5, "title": "Eternum Mod"}])
        self.assertEqual(self.match(host, {"title": "Eternum", "folder": {"name": "Eternum-0.9.5-pc"}}),
                         [{"ids": {"thread": "93340"}, "confidence": 0.95, "title": "Eternum"}])
        self.assertEqual(len([r for r in host.requested if "latest_data" in r]), 1)
        host.web[FULL_URL] = [200, json.dumps(FULL)]
        fetched = data(plugin_on(host).handle({"point": "library.metadata", "op": "fetch", "args": {"ids": {"thread": "93340"}}}))
        self.assertEqual(fetched["sourceLinks"], {"f95zone": "93340"})
        self.assertEqual(fetched["cover"], FULL["image_url"])

    def test_scrape_cache(self):
        host = FakeHost()
        self.feed(host, "Eternum", [{"thread_id": 93340, "title": "Eternum"}])
        host.web[FULL_URL] = [200, json.dumps(FULL)]
        for _ in range(2):
            self.match(host, {"title": "Eternum"})
            data(plugin_on(host).handle({"point": "library.metadata", "op": "fetch", "args": {"ids": {"thread": "93340"}}}))
        self.assertEqual(len([r for r in host.requested if "latest_data" in r]), 1)
        self.assertEqual(len([r for r in host.requested if "/full/93340" in r]), 1)

    def test_folder_name_and_tie(self):
        host = FakeHost()
        self.feed(host, "BADIK", [])
        self.feed(host, "BeingADIK", [{"thread_id": 1, "title": "Being a DIK"}, {"thread_id": 2, "title": "BeingADIK"}])
        candidates = self.match(host, {"title": "BADIK", "folder": {"name": "BeingADIK_v0.9.0-pc"}})
        self.assertEqual([c["ids"]["thread"] for c in candidates], ["1", "2"])
        self.assertEqual({c["confidence"] for c in candidates}, {0.6})

    def test_folder_title(self):
        self.assertEqual(p.folder_title("Eternum-0.9.5-pc"), "Eternum")
        self.assertEqual(p.folder_title("Game_Ep3-win"), "Game")
        self.assertEqual(p.folder_title("Love Season 0.8.1a"), "Love Season")
        self.assertEqual(p.folder_title("Fallout 4"), "Fallout 4")


class Sources(unittest.TestCase):
    def test_featured(self):
        host = FakeHost()
        host.web["https://f95zone.to/sam/latest_alpha/latest_data.php?cmd=list&cat=games&page=1&sort=date&rows=2"] = [200, json.dumps({
            "status": "ok", "msg": {"data": [
                {"thread_id": 93340, "title": "Eternum", "creator": "Caribdis", "version": "v0.9.5", "cover": "https://attachments.f95zone.to/eternum.png"},
                {"thread_id": 5, "title": "No Picture", "creator": "Someone"},
            ]}})]
        plugin = plugin_on(host)
        results = data(plugin.handle({"point": "library.sources", "op": "featured", "args": {"limit": 2}}))["results"]
        self.assertEqual([r["title"] for r in results], ["Eternum", "No Picture"])
        self.assertEqual(results[0]["facets"][0]["role"], "cover")
        self.assertEqual(results[0]["facets"][0]["url"], "https://attachments.f95zone.to/eternum.png")
        self.assertNotIn("facets", results[1])
        console = data(plugin.handle({"point": "library.sources", "op": "featured", "args": {"platform": "snes", "limit": 2}}))
        self.assertEqual(console["results"], [])
        self.assertEqual(len(host.requested), 1)

    def test_unsupported(self):
        reply = plugin_on(FakeHost()).handle({"point": "library.artwork", "op": "list", "args": {}})
        self.assertIs(reply["ok"], False)
        self.assertEqual(reply["error"]["code"], "UNSUPPORTED")

    def test_settings_draw_no_account_rows(self):
        host = FakeHost()
        for signed_in in (False, True):
            host.signed_in = signed_in
            reply = data(plugin_on(host).handle({"point": "ui.facets", "op": "get", "args": {"target": "settings.page"}}))
            text = json.dumps(reply)
            self.assertNotIn("signIn", text)
            self.assertNotIn("signOut", text)
            self.assertNotIn('"account"', text)
            facet = reply["facets"][0]
            self.assertEqual(len(reply["facets"]), 1)
            self.assertEqual(facet["id"], "sync" if signed_in else "watched")
            if signed_in:
                self.assertEqual(facet["call"], {"op": "syncWatched", "kind": "job"})

    def test_undeclared_target(self):
        reply = data(plugin_on(FakeHost()).handle({"point": "ui.facets", "op": "get", "args": {"target": "quickmenu"}}))
        self.assertEqual(reply["facets"], [])


class EntryPoints(unittest.TestCase):
    """The module-level functions droidtop's bootstrap calls, as droidtop calls them (JSON text both ways)."""

    def setUp(self):
        self.host = FakeHost()
        p._PLUGIN = p.F95Plugin(self.host, now=lambda: 5000)

    def tearDown(self):
        p._PLUGIN = None

    def test_handle(self):
        reply = json.loads(p.handle(json.dumps({"contract": 3, "point": "library.updates", "op": "resolve",
                                                "args": {"text": "12345"}})))
        self.assertEqual(reply["data"]["found"]["id"], "12345")

    def test_start_job(self):
        reply = json.loads(p.start_job("j1", {"point": "ui.settings", "op": "syncWatched", "args": {}}, lambda *a: None))
        self.assertEqual(reply, {"ok": False, "error": "Sign in to F95zone first"})
        self.assertEqual(json.loads(p.start_job("j2", {}, lambda *a: None)), {"ok": False, "error": "Missing job envelope"})

    def test_on_event(self):
        self.assertEqual(json.loads(p.on_event(json.dumps({"event": "context.received", "args": {}}))), {"ok": True})


class BuiltBundle(unittest.TestCase):
    """build/plugin.py, the one file droidtop runs, loads with gamegrab embedded and answers through droidtop.host."""

    def test_built_plugin(self):
        path = os.path.join(HERE, "build", "plugin.py")
        if not os.path.exists(path):
            self.skipTest("run ./build.sh first")
        import types
        host = FakeHost()
        droidtop = types.ModuleType("droidtop")
        droidtop.host = types.ModuleType("droidtop.host")
        droidtop.host.call = lambda api, op, args=None, version=1: host(api, op, args or {}, version)
        saved = {k: sys.modules.get(k) for k in ("droidtop", "droidtop.host")}
        sys.modules["droidtop"], sys.modules["droidtop.host"] = droidtop, droidtop.host
        try:
            spec = importlib.util.spec_from_file_location("built_f95", path)
            module = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(module)
            self.assertIsNot(sys.modules.get("gamegrab"), module.gg, "the embedded module stays out of sys.modules")
            reply = json.loads(module.handle(json.dumps({"point": "ui.facets", "op": "get", "args": {"target": "settings.page"}})))
            self.assertEqual(reply["data"]["facets"][0]["id"], "watched")
            self.assertEqual(json.loads(module.on_event(json.dumps({"event": "x"}))), {"ok": True})
        finally:
            for k, v in saved.items():
                if v is None:
                    sys.modules.pop(k, None)
                else:
                    sys.modules[k] = v


if __name__ == "__main__":
    unittest.main(verbosity=1)
