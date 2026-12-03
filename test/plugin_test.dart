import 'dart:convert';

import 'package:droidtop_plugin_f95/src/f95.dart';
import 'package:droidtop_plugin_f95/src/host.dart';
import 'package:droidtop_plugin_f95/src/plugin.dart';
import 'package:droidtop_plugin_f95/src/state.dart';
import 'package:droidtop_plugin_f95/src/thread.dart';
import 'package:flutter_test/flutter_test.dart';

/// droidtop's side in memory: canned answers per address, the plugin's data files, the session, notifications.
class FakeHost implements Host {
  final Map<String, List<Object>> web = {}; // url -> [status, body]
  final Map<String, List<int>> files = {};
  final List<String> requested = [];
  final List<String> browserUrls = [];
  final List<String> parsedPosts = [];
  List<Map<String, dynamic>>? parsedDownloads;
  String? parserMessage;
  final List<int> browserLimits = [];
  final Map<String, List<Map<String, dynamic>>> browserReplies = {};
  final List<List<String>> notified = [];
  bool signedIn = false;
  String? account;
  Map<String, dynamic>? captured;
  List<Map<String, dynamic>>? capturedFiles;
  // Context sync (docs/plugin-api.md 3 F8): off for a droidtop without it.
  bool contexts = true;
  Map<String, dynamic>? opened;
  Map<String, dynamic>? published;
  Map<String, dynamic> copy = {};

  @override
  Future<Map<String, dynamic>> call(String api, int version, String op, Map<String, dynamic> args) async {
    switch ('$api $op') {
      case 'sources parse_thread':
        parsedPosts.add(args['html'] as String);
        final entries = parsedDownloads;
        return entries == null
            ? Reply.error('UNSUPPORTED', 'No shared parser')
            : Reply.ok({'entries': entries, 'message': ?parserMessage});
      case 'net request':
      case 'web.session fetch':
        final url = args['url'] as String;
        requested.add('${args['method'] ?? 'GET'} $url');
        final answer = web[url] ?? [404, ''];
        return Reply.ok({'status': answer[0], 'url': url, 'body': answer[1]});
      case 'data read':
        final bytes = files[args['name']];
        if (bytes == null) return Reply.error('NOT_FOUND', 'no file');
        final offset = args['offset'] as int;
        final end = (offset + (args['length'] as int)).clamp(0, bytes.length);
        return Reply.ok({'base64': base64Encode(bytes.sublist(offset, end)), 'size': bytes.length, 'eof': end >= bytes.length});
      case 'data write':
        final chunk = base64Decode(args['base64'] as String);
        final name = args['name'] as String;
        files[name] = args['append'] == true ? [...?files[name], ...chunk] : chunk;
        return Reply.ok({'size': files[name]!.length});
      case 'data move':
        final bytes = files.remove(args['from']);
        if (bytes == null) return Reply.error('NOT_FOUND', 'no file');
        files[args['to'] as String] = bytes;
        return Reply.ok({'moved': true});
      case 'notify post':
        notified.add([args['title'] as String, args['text'] as String]);
        return Reply.ok({'posted': true});
      case 'web.session get_status':
        return Reply.ok({'signedIn': signedIn, 'account': account});
      case 'web.session set_account':
        account = args['name'] as String;
        return Reply.ok({'saved': signedIn});
      case 'web.session clear':
        signedIn = false;
        return Reply.ok({'cleared': true});
      case 'web.session open_in_session':
        final url = args['url'] as String;
        browserUrls.add(url);
        browserLimits.add(args['max'] as int? ?? 1);
        final replies = browserReplies[url];
        if (replies != null && replies.isNotEmpty) return Reply.ok(replies.removeAt(0));
        return Reply.ok({
          'captured': captured != null || capturedFiles?.isNotEmpty == true,
          if (captured != null) 'download': captured,
          if (capturedFiles != null) 'downloads': capturedFiles,
        });
      case 'context open':
        if (!contexts) break;
        opened = args;
        return Reply.ok({'records': 0, 'conflicts': []});
      case 'context publish':
        if (!contexts) break;
        published = (args['records'] as Map).cast<String, dynamic>();
        return Reply.ok({'published': 1, 'generation': 1, 'lines': [], 'conflicts': []});
      case 'context copy':
        if (!contexts) break;
        return Reply.ok({'generation': 2, 'records': copy});
    }
    return Reply.error('UNSUPPORTED', '$api $op');
  }
}

F95Plugin pluginOn(FakeHost host) => F95Plugin(host, client: F95Client(Services(host), pause: (_) async {}), now: () => 5000);

Map<String, dynamic> data(Map<String, dynamic> reply) {
  expect(reply['ok'], isTrue, reason: '$reply');
  return (reply['data'] as Map).cast<String, dynamic>();
}

/// One facet of the record reply's item.page bundles.
Map itemFacet(Map reply, String id) =>
    ((((reply['data'] as Map)['items'] as List).first as Map)['facets'] as List).cast<Map>().firstWhere((f) => f['id'] == id);

void main() {
  test('a thread is read from the link a browser shows, the short form and the bare number', () {
    expect(F95Thread.parse('https://f95zone.to/threads/star-harbor-v0-9-5-somedev.12345/'), 12345);
    expect(F95Thread.parse('https://f95zone.to/threads/star-harbor-v0.9.5.12345/post-6789'), 12345);
    expect(F95Thread.parse('f95zone.to/threads/12345'), 12345);
    expect(F95Thread.parse('  12345 '), 12345);
    expect(F95Thread.parse('https://example.com/threads/12345'), isNull);
    expect(F95Thread.parse('star harbor'), isNull);
    expect(F95Thread.parse('0'), isNull);
  });

  test('resolve answers a pasted link with the thread, and nothing for other text', () async {
    final plugin = pluginOn(FakeHost());
    final found = data(await plugin.handle({
      'point': 'library.updates',
      'op': 'resolve',
      'args': {'source': sourceKey, 'text': 'https://f95zone.to/threads/x.42/'},
    }));
    expect(found['found'], {'id': '42', 'url': 'https://f95zone.to/threads/42/'});
    expect(data(await plugin.handle({'point': 'library.updates', 'op': 'resolve', 'args': {'text': 'not a link'}})), isEmpty);
  });

  test('the declared settings row runs the sync on ui.settings, and asks for a sign-in first', () async {
    final reply = await pluginOn(FakeHost()).job('ui.settings', 'syncWatched', {});
    expect(reply['ok'], isFalse, reason: '$reply');
    expect(reply['error'], 'Sign in to F95zone first');
  });

  test('a search is cut the way F95Checker cuts it', () {
    expect(sanitizeQuery("The Witch's Curse: Part 2 (v0.3)"), 'Witch Curse Part 2 v0 3');
    expect(sanitizeQuery('a an the'), '');
    expect(sanitizeQuery('Supercalifragilistic expialidocious game'), 'Supercalifragilistic expialido');
  });

  // The shape of api.f95checker.dev/full/{id} as it answered on 2026-10-09 (thread 93340), trimmed.
  final fullAnswer = {
    'type': '14',
    'name': 'Eternum',
    'version': 'v0.9.5 Public',
    'developer': 'Caribdis',
    'status': '1',
    'score': '4.8',
    'description': 'You are moving with your best friend to the city of Kredon.',
    'downloads': jsonEncode([
      [
        'Win/Linux',
        [
          ['AKIRABOX', "//a[starts-with(@href,'https://akirabox.com/')][1]"],
          ['DATANODES', "//a[starts-with(@href,'https://datanodes.to/')][1]"],
        ],
      ],
    ]),
    'image_url': 'https://attachments.f95zone.to/2023/10/3018543_f95zone_banner.png',
    'INDEX_ERROR': '',
  };
  String fixtureMirror(int index) => mirrorLink(index, ThreadDetail.parse(93340, fullAnswer).mirrors[index]);

  test('a mirror token survives reordering but a duplicate cannot take its place', () {
    final first = Mirror('Windows', 'First host', 'https://f95zone.to/link/one');
    final chosen = Mirror('Windows', 'Chosen host', 'https://f95zone.to/link/two');
    final token = mirrorLink(1, chosen);
    final reordered = ThreadDetail(id: 1, name: 'Game', mirrors: [chosen, first]);
    expect(mirrorFor(reordered, token), 0);

    final ambiguous = ThreadDetail(id: 1, name: 'Game', mirrors: [chosen, first, chosen]);
    expect(mirrorFor(ambiguous, token), isNull);
  });

  test('a missing mirror can fall back only within its named download section', () {
    final chosen = Mirror('Windows', 'Primary', "//a[starts-with(@href,'https://primary.example/')][1]");
    final linux = Mirror('Linux', 'Linux only', "//a[starts-with(@href,'https://linux.example/')][1]");
    final fallback = Mirror('Windows', 'Backup', "//a[starts-with(@href,'https://backup.example/')][1]");
    final detail = ThreadDetail(id: 1, name: 'Game', mirrors: [chosen, linux, fallback]);
    const linuxPage = '<strong>Linux:</strong><a href="https://linux.example/file">Linux only</a>';
    const backupPage = '<strong>Windows:</strong><a href="https://backup.example/file">Backup</a>';
    const primaryPage = '<strong>Windows:</strong><a href="https://primary.example/file">Primary</a>';

    expect(mirrorForDownload(detail, linuxPage, 0), isNull);
    expect(mirrorForDownload(detail, linuxPage + backupPage, 0)?.mirror, same(fallback));
    expect(mirrorForDownload(detail, primaryPage + backupPage, 0)?.mirror, same(chosen));
    expect(mirrorForDownload(detail, primaryPage + backupPage, 0, skipUrl: 'https://primary.example/file')?.mirror, same(fallback));
    expect(mirrorForDownload(detail, primaryPage + linuxPage, 0, skipUrl: 'https://primary.example/file'), isNull);
  });

  test('mirror fallback does not cross between named and unlabeled Downloads', () {
    final named = Mirror('Downloads', 'Named', "//a[starts-with(@href,'https://named.example/')][1]");
    final unlabeled = Mirror(
      'Downloads', 'Unlabeled', "//a[starts-with(@href,'https://unlabeled.example/')][1]",
      hasSectionHeading: false,
    );
    final detail = ThreadDetail(id: 1, name: 'Game', mirrors: [named, unlabeled]);
    const namedPage = '<strong>Downloads:</strong><a href="https://named.example/file">Named</a>';
    const unlabeledPage = '<a href="https://unlabeled.example/file">Unlabeled</a>';

    expect(mirrorForDownload(detail, namedPage, 0)?.mirror, same(named));
    expect(mirrorForDownload(detail, unlabeledPage, 1)?.mirror, same(unlabeled));
    expect(mirrorForDownload(detail, unlabeledPage, 0), isNull);
    expect(mirrorForDownload(detail, namedPage, 1), isNull);
  });

  test('mirror fallback stays in its indexed group when two builds share a heading', () {
    final detail = ThreadDetail.parse(1, {
      'downloads': [
        ['Windows', [
          ['Primary', "//a[starts-with(@href,'https://primary.example/')]"],
          ['Backup', "//a[starts-with(@href,'https://backup.example/')]"],
        ]],
        ['Windows', [
          ['Other build', "//a[starts-with(@href,'https://other.example/')]"],
        ]],
      ],
    });
    const otherPage = '<strong>Windows:</strong><a href="https://other.example/file">Other build</a>';
    const backupPage = '<strong>Windows:</strong><a href="https://backup.example/file">Backup</a>';

    expect(mirrorForDownload(detail, otherPage, 0), isNull);
    expect(mirrorForDownload(detail, otherPage + backupPage, 0)?.mirror, same(detail.mirrors[1]));
  });

  test('mirror matching uses href and ignores lookalike attributes', () {
    const page = '''
      <strong>Windows:</strong>
      <a data-href="https://mirror.example/no-link">Linux</a>
      <a title='text with href="https://mirror.example/title"'
         href="https://mirror.example/real" data-href="https://mirror.example/preview">Mirror</a>
    ''';
    expect(
      resolveMirror(page, "//a[starts-with(@href,'https://mirror.example/')][1]", label: 'Mirror', section: 'Windows'),
      'https://mirror.example/real',
    );
  });

  test('repeated platform headings keep each matching section in scope', () {
    const page = """
      <strong>Windows:</strong><a href="https://mirror.example/first">Other</a>
      <strong>Linux:</strong><a href="https://mirror.example/linux">Selected</a>
      <strong>Win:</strong><a href="https://mirror.example/later">Selected</a>
    """;
    const selector = "//a[starts-with(@href,'https://mirror.example/')][2]";
    expect(resolveMirror(page, selector, section: 'Windows', label: 'Selected'), 'https://mirror.example/later');
    expect(resolveMirror(page, selector, section: 'Linux', label: 'Selected'), 'https://mirror.example/linux');
    expect(resolveMirror(page, selector, section: 'Mac', label: 'Selected'), isNull);
  });

  test('named and unheaded Downloads mirrors survive reordering independently', () {
    const label = 'Mirror host';
    const selector = "//a[contains(@href,'mirror.example')]";
    final detail = ThreadDetail.parse(1, {
      'downloads': [
        ['Downloads', [[label, selector]]],
        ['  ', [[label, selector]]],
      ],
    });
    final named = detail.mirrors[0];
    final unheaded = detail.mirrors[1];
    expect(named.section, unheaded.section);
    expect(named.hasSectionHeading, isTrue);
    expect(unheaded.hasSectionHeading, isFalse);

    final reordered = ThreadDetail(id: 1, name: 'Game', mirrors: [unheaded, named]);
    expect(mirrorFor(reordered, mirrorLink(0, named)), 1);
    expect(mirrorFor(reordered, mirrorLink(1, unheaded)), 0);

    final oldToken = '0:${jsonEncode(['Downloads', label, selector])}';
    expect(mirrorFor(reordered, oldToken), isNull);
    expect(mirrorFor(ThreadDetail(id: 1, name: 'Game', mirrors: [named]), oldToken), 0);
  });

  test("a thread's details are read from F95Checker's index, engine included", () {
    final d = ThreadDetail.parse(93340, fullAnswer);
    expect(d.name, 'Eternum');
    expect(d.version, 'v0.9.5 Public');
    expect(d.engine, "Ren'Py");
    expect(d.status, 'In development');
    expect(d.mirrors.map((m) => m.label), ['AKIRABOX', 'DATANODES']);
    expect(versionOrNull('N/A'), isNull);
  });

  test("the record is also the item page's bundles, with the mirrors' addresses", () {
    final d = ThreadDetail.parse(93340, fullAnswer);
    final item = itemPageOf(d, addresses: {1: 'https://datanodes.to/f/2'});
    expect(item['id'], '93340');
    final facets = {for (final f in item['facets'] as List) (f as Map)['kind']: f};
    expect(facets.keys, containsAll(['metadata', 'image', 'download', 'links']));
    expect(facets['metadata']!['title'], 'Eternum');
    expect(facets['metadata']!['status'], 'ongoing', reason: "droidtop's word for In development");
    expect(facets['image']!['url'], 'https://attachments.f95zone.to/2023/10/3018543_f95zone_banner.png');
    final entries = (facets['download']!['entries'] as List).cast<Map>();
    expect(entries.map((e) => e['host']), ['AKIRABOX', 'DATANODES']);
    expect(entries[0].containsKey('url'), isFalse, reason: 'a mirror without its address is the token alone');
    expect(entries[1]['url'], 'https://datanodes.to/f/2');
    expect(entries.every((e) => e['link'] != null), isTrue);
    expect((facets['links']!['entries'] as List).single['url'], 'https://f95zone.to/threads/93340/');
  });

  test("each mirror names the systems its heading does, for droidtop's system picker", () {
    expect(systemsOf('Win/Linux'), ['windows', 'linux']);
    expect(systemsOf('PC'), ['windows']);
    expect(systemsOf('MAC'), ['mac']);
    expect(systemsOf('Android (APK)'), ['android']);
    expect(systemsOf('Linux x64'), ['linux']);
    expect(systemsOf('Extras'), isEmpty);
    final d = ThreadDetail.parse(93340, fullAnswer);
    final item = itemPageOf(d);
    final download = (item['facets'] as List).cast<Map>().firstWhere((f) => f['kind'] == 'download');
    final entries = (download['entries'] as List).cast<Map>();
    expect(entries.every((e) => (e['systems'] as List).join(',') == 'windows,linux'), isTrue);
  });

  test("a mirror selector picks its link out of the thread page", () {
    const html = '<a href="https://datanodes.to/a">x</a> <a class="link" href="https://akirabox.com/one">1</a>'
        '<a href="https://akirabox.com/two">2</a>';
    expect(resolveMirror(html, "//a[starts-with(@href,'https://akirabox.com/')][1]"), 'https://akirabox.com/one');
    expect(resolveMirror(html, "//a[starts-with(@href,'https://akirabox.com/')][2]"), 'https://akirabox.com/two');
    expect(resolveMirror(html, "//a[starts-with(@href,'https://mega.nz/')][1]"), isNull);
    expect(resolveMirror(html, '//div[@id="x"]'), isNull);
    // A masked link is the mirror's own address (Droidtop/tracker#650).
    expect(resolveMirror(html, 'https://f95zone.to/masked/abc/1/2'), 'https://f95zone.to/masked/abc/1/2');
  });

  test("a mirror is found in the first post, by its label when the index's count is stale (Droidtop/tracker#862)", () {
    // The thread changed since the index read it: the index's second PIXELDRAIN link is now the only one, and a
    // reply below quotes another PIXELDRAIN link that is no mirror of this thread.
    const page = '<html data-logged-in="true"><body>'
        '<a href="https://pixeldrain.com/u/sig">sig</a>'
        '<article class="message message--post message-threadStarterPost"><article class="message-body">'
        '<b>vSteam Build</b>: <a class="link link--external" href="https://mega.nz/file/m">MEGA</a> - '
        '<a class="link link--external" href="https://pixeldrain.com/u/steam"><span>PIXELDRAIN</span></a>'
        '</article></article>'
        '<article class="message message--post"><a href="https://pixeldrain.com/u/reply">PIXELDRAIN</a></article>'
        '</body></html>';
    const sel = "//a[starts-with(@href,'https://pixeldrain.com/')][2]";
    expect(resolveMirror(page, sel, label: 'PIXELDRAIN', section: 'vSteam Build'), 'https://pixeldrain.com/u/steam');
    // Without a label, the only link with the prefix in the first post.
    expect(resolveMirror(page, sel), 'https://pixeldrain.com/u/steam');
    expect(resolveMirror(page, "//a[starts-with(@href,'https://mega.nz/')][1]", label: 'MEGA'), 'https://mega.nz/file/m');
    expect(resolveMirror(page, "//a[starts-with(@href,'https://gofile.io/')][1]", label: 'GOFILE'), isNull);
    expect(starterPost(page), isNot(contains('u/reply')));
    expect(starterPost(page), isNot(contains('u/sig')));
  });

  test("of two links with the label, the one under the mirror's heading is taken", () {
    const page = '<article class="message message-threadStarterPost">'
        'Win: <a href="https://pixeldrain.com/u/w">PIXELDRAIN</a> '
        'Linux: <a href="https://pixeldrain.com/u/l">PIXELDRAIN</a></article>';
    const sel = "//a[starts-with(@href,'https://pixeldrain.com/')][5]";
    expect(resolveMirror(page, sel, label: 'PIXELDRAIN', section: 'Linux'), 'https://pixeldrain.com/u/l');
    expect(resolveMirror(page, sel, label: 'PIXELDRAIN', section: 'Win'), 'https://pixeldrain.com/u/w');
  });

  test('a fast check reads stamps, and a refused batch is null', () {
    expect(parseFastCheck('{"93340":1791409117}', [93340, 1]), {93340: 1791409117});
    expect(parseFastCheck('"Invalid thread IDs"', [1]), isNull);
    expect(() => parseFastCheck('{"INDEX_ERROR":"busy"}', [1]), throwsA(isA<HostError>()));
  });

  test('a check asks for details only of changed threads and says a new version once', () async {
    final host = FakeHost();
    final plugin = pluginOn(host);
    host.web['https://api.f95checker.dev/fast?ids=93340'] = [200, '{"93340":100}'];
    host.web['https://api.f95checker.dev/full/93340?ts=100'] = [200, jsonEncode(fullAnswer)];
    final first = data(await plugin.handle({'point': 'library.updates', 'op': 'check', 'args': {'ids': ['93340']}}));
    expect(first['answers'], [
      {'id': '93340', 'version': 'v0.9.5 Public', 'url': 'https://f95zone.to/threads/93340/'},
    ]);
    expect(host.notified, isEmpty, reason: 'the first answer is not news');

    host.requested.clear();
    await plugin.handle({'point': 'library.updates', 'op': 'check', 'args': {'ids': ['93340']}});
    expect(host.requested, ['GET https://api.f95checker.dev/fast?ids=93340'], reason: 'an unchanged stamp needs no full check');

    host.web['https://api.f95checker.dev/fast?ids=93340'] = [200, '{"93340":200}'];
    host.web['https://api.f95checker.dev/full/93340?ts=200'] = [200, jsonEncode({...fullAnswer, 'version': 'v0.9.6 Public'})];
    await plugin.handle({'point': 'library.updates', 'op': 'check', 'args': {'ids': ['93340']}});
    expect(host.notified.single[1], 'Eternum: v0.9.6 Public');
    await plugin.handle({'point': 'library.updates', 'op': 'check', 'args': {'ids': ['93340']}});
    expect(host.notified.length, 1);
  });

  test("when F95Checker's index answers with a page, the threads are read from F95zone (tracker 837)", () async {
    final host = FakeHost();
    host.web['https://api.f95checker.dev/fast?ids=93340'] = [200, '<html><title>Just a moment...</title></html>'];
    host.web['https://f95zone.to/threads/93340/'] = [200, '<html data-logged-in="true"><title>VN - Ren&#039;Py - Eternum [v0.9.6 Public] [Caribdis] | F95zone</title></html>'];
    final reply = data(await pluginOn(host).handle({'point': 'library.updates', 'op': 'check', 'args': {'ids': ['93340']}}));
    expect(reply['answers'], [
      {'id': '93340', 'version': 'v0.9.6 Public', 'url': 'https://f95zone.to/threads/93340/'},
    ]);
  });

  test('a thread page that cannot be read says why, plainly (tracker 837)', () async {
    final host = FakeHost();
    host.web['https://api.f95checker.dev/fast?ids=5'] = [200, 'not json'];
    host.web['https://f95zone.to/threads/5/'] = [200, '<html><title>Just a moment...</title></html>'];
    final check = await pluginOn(host).handle({'point': 'library.updates', 'op': 'check', 'args': {'ids': ['5']}});
    expect((check['error'] as Map)['code'], 'BROWSER_CHECK_REQUIRED');

    host.web['https://f95zone.to/threads/5/'] = [200, '<html data-logged-in="true"><body>new layout</body></html>'];
    final layout = await pluginOn(host).handle({'point': 'library.updates', 'op': 'check', 'args': {'ids': ['5']}});
    expect((layout['error'] as Map)['message'], contains('layout may have changed'));
  });

  test("a thread page's title gives its name and version", () {
    expect(parseThreadTitle('<title>Eternum [v0.9.6 Public] [Caribdis] | F95zone</title>'), (name: 'Eternum', version: 'v0.9.6 Public'));
    expect(parseThreadTitle('<title>Thief of Hearts [Ep. 3] [Dev] | F95zone</title>')?.name, 'Thief of Hearts');
    expect(parseThreadTitle('<title>Game [Final] [Dev] | F95zone</title>')?.version, 'Final');
    expect(parseThreadTitle('<title>VN - Ren&#039;Py - Completed - Being a DIK - Season 2 [v0.8] [DrPinkCake] | F95zone</title>')?.name, 'Being a DIK - Season 2');
    expect(parseThreadTitle('<title>Thief of Hearts [Ep. 3] [Dev] | F95zone</title>')?.version, 'Ep. 3');
    expect(parseThreadTitle('<title>F95zone</title>'), isNull);
    expect(parseThreadTitle('<html></html>'), isNull);
    expect(indexNotData('<html><title>Just a moment...</title></html>'), contains('browser check'));
    expect(indexNotData('<html>error</html>'), contains('web page instead of data'));
  });

  test('a thread the index does not know is gone', () async {
    final host = FakeHost();
    host.web['https://api.f95checker.dev/fast?ids=7'] = [200, '{}'];
    final reply = data(await pluginOn(host).handle({'point': 'library.updates', 'op': 'check', 'args': {'ids': ['7']}}));
    expect(reply['answers'], [
      {'id': '7', 'gone': true},
    ]);
  });

  test('matches offer the watch list first, then the search', () async {
    final host = FakeHost();
    final context = Context(watched: {93340: WatchedThread(id: 93340, name: 'Eternum', installed: 'v0.9.4', changedAt: 1)});
    host.files['context.json'] = utf8.encode(jsonEncode(context.toJson()));
    host.web[Uri.https('f95zone.to', '/sam/latest_alpha/latest_data.php', {
      'cmd': 'list', 'cat': 'games', 'page': '1', 'search': 'Eternum', 'sort': 'likes', 'rows': '15',
    }).toString()] = [
      200,
      jsonEncode({
        'status': 'ok',
        'msg': {
          'data': [
            {'thread_id': 93340, 'title': 'Eternum', 'creator': 'Caribdis', 'version': 'v0.9.5 Public'},
            {'thread_id': 5, 'title': 'Eternum Mod', 'creator': 'someone'},
          ],
        },
      }),
    ];
    final candidates = data(await pluginOn(host).handle({
      'point': 'library.updates',
      'op': 'match',
      'args': {'title': 'Eternum', 'versions': ['0.9.4']},
    }))['candidates'] as List;
    expect(candidates.map((c) => c['id']), ['93340', '5']);
    expect(candidates.first['note'], 'On your watch list, v0.9.4 installed');
  });

  test('the watch list merges with F95zone both ways', () {
    final context = Context(siteSyncedAt: 100, watched: {
      1: WatchedThread(id: 1, name: 'Kept', changedAt: 50),
      2: WatchedThread(id: 2, name: 'Unwatched on the site', changedAt: 50),
      3: WatchedThread(id: 3, name: 'Watched here since', changedAt: 150),
      4: WatchedThread(id: 4, name: 'Unwatched here since', changedAt: 150, watched: false),
    });
    final site = {1: 'Kept', 4: 'Unwatched here since', 9: 'New on the site'};
    expect(context.pendingForSite(site), {3: true, 4: false});
    site.remove(4); // sent
    site[3] = 'Watched here since'; // sent
    context.mergeSite(site, 200);
    expect(context.active.map((w) => w.id).toSet(), {1, 3, 9});
    expect(context.watched[2]!.watched, isFalse);
    expect(context.siteSyncedAt, 200);
  });

  test('watched threads and the form token are read from the page', () {
    // A minimal stand-in for XenForo's watched-threads list markup.
    const html = '<html data-csrf="123,abc"><div class="structItem"><a href="/threads/eternum.93340/" '
        'data-tp-primary="on" data-xf-init="preview-tooltip">Eternum</a></div>'
        '<a href="/threads/other.5/unread">not primary</a></html>';
    expect(watchedThreads(html), {93340: 'Eternum'});
    expect(csrfToken(html), '123,abc');
  });

  test('a download needs a session, and goes through droidtop\'s web view to the acquire reply', () async {
    final host = FakeHost();
    final plugin = pluginOn(host);
    host.web['https://api.f95checker.dev/full/93340?ts=0'] = [200, jsonEncode(fullAnswer)];
    final args = {
      'ref': {'id': '93340'},
      'values': {'mirror': fixtureMirror(0)},
    };
    expect((await plugin.job('library.sources', 'acquire', args))['ok'], isFalse);
    host.signedIn = true;
    host.web['https://f95zone.to/threads/93340/'] = [200, '<a href="https://akirabox.com/f/1">AKIRABOX</a>'];
    host.captured = {'url': 'https://dl.akirabox.com/1', 'fileName': 'Eternum-0.9.5-pc.zip', 'session': 'w-1'};
    final result = await plugin.job('library.sources', 'acquire', args);
    expect(result['ok'], isTrue);
    expect(jsonDecode((result['values'] as Map)['download'] as String), host.captured);
    expect((result['values'] as Map)['engine'], 'renpy', reason: "F95Checker's type 14 is Ren'Py");
  });

  test('acquire falls back after repeated expiry but stops after the Browser is closed', () async {
    const primary = 'https://akirabox.com/f/1';
    const alternate = 'https://datanodes.to/f/2';
    final host = FakeHost()..signedIn = true;
    final plugin = pluginOn(host);
    host.web['https://api.f95checker.dev/full/93340?ts=0'] = [200, jsonEncode(fullAnswer)];
    host.web['https://f95zone.to/threads/93340/'] = [
      200,
      '<strong>Win/Linux:</strong><a href="$primary">AKIRABOX</a><a href="$alternate">DATANODES</a>',
    ];
    final args = {
      'ref': {'id': '93340'},
      'values': {'mirror': fixtureMirror(0)},
    };
    final downloads = [
      {'url': 'https://dl.datanodes.to/2', 'fileName': 'game.001', 'session': 'w-2'},
      {'url': 'https://dl.datanodes.to/3', 'fileName': 'game.002', 'session': 'w-3'},
    ];
    host.browserReplies[primary] = [
      {'captured': false, 'expired': true},
      {'captured': false, 'expired': true},
    ];
    host.browserReplies[alternate] = [
      {'captured': true, 'downloads': downloads},
    ];

    final result = await plugin.job('library.sources', 'acquire', args);
    expect(result['ok'], isTrue);
    expect(host.browserUrls, [primary, primary, alternate]);
    expect(host.browserLimits, [16, 16, 16]);
    expect(jsonDecode((result['values'] as Map)['downloads'] as String), downloads);

    host.browserUrls.clear();
    host.browserReplies[primary] = [{'captured': false}];
    expect((await plugin.job('library.sources', 'acquire', args))['ok'], isFalse);
    expect(host.browserUrls, [primary]);
  });

  test('opening a thread uses acquisition to hand captured downloads to Droidtop', () async {
    final host = FakeHost()..signedIn = true;
    final plugin = pluginOn(host);
    final detail = ThreadDetail(id: 93340, name: 'Game', engineId: 'renpy');
    final view = detailView(detail, signedIn: true);
    final section = (view['sections'] as List).single as Map;
    final item = (section['items'] as List).cast<Map>().singleWhere((item) => item['id'] == 'open-thread');
    final action = item['action'] as Map;
    expect(action['op'], 'acquire');
    final args = (action['args'] as Map).cast<String, dynamic>();
    expect(args['ref'], {'id': '93340'});
    expect(args['openThread'], isTrue);
    expect(args['engine'], 'renpy');

    final closed = await plugin.job('library.sources', action['op'] as String, args);
    expect(closed['ok'], isFalse);
    expect(closed['error'], 'The thread closed without a download.');

    host.captured = {'url': 'https://dl.akirabox.com/1', 'fileName': 'game.zip', 'session': 'w-1'};
    final captured = await plugin.job('library.sources', action['op'] as String, args);
    expect(captured['ok'], isTrue);
    expect(jsonDecode((captured['values'] as Map)['download'] as String), host.captured);
    expect((captured['values'] as Map)['engine'], 'renpy');
    host.capturedFiles = [
      host.captured!,
      {'url': 'https://dl.akirabox.com/2', 'fileName': 'game-patch.zip', 'session': 'w-2'},
    ];
    final multiple = await plugin.job('library.sources', action['op'] as String, args);
    expect(multiple['ok'], isTrue);
    final values = multiple['values'] as Map;
    expect(values.containsKey('download'), isFalse);
    expect(jsonDecode(values['downloads'] as String), host.capturedFiles);
    expect(values['engine'], 'renpy');
    expect(host.browserUrls, List.filled(3, 'https://f95zone.to/threads/93340/'));
    expect(host.browserLimits, List.filled(3, 16));

    host.capturedFiles = [host.captured!, {'url': 'https://dl.akirabox.com/missing-handoff'}];
    final incomplete = await plugin.job('library.sources', action['op'] as String, args);
    expect(incomplete['ok'], isFalse);
    expect(incomplete['error'], contains('incomplete download selection'));
    expect(incomplete.containsKey('values'), isFalse);
  });

  test("droidtop's record page gets the thread, and a picked mirror downloads it", () async {
    final host = FakeHost();
    final plugin = pluginOn(host);
    host.web['https://api.f95checker.dev/full/93340?ts=0'] = [
      200,
      jsonEncode({...fullAnswer, 'tags': '[2, 139, 9999]', 'votes': '310', 'last_updated': '1700000000'}),
    ];
    final reply = await plugin.handle({'point': 'library.updates', 'op': 'record', 'args': {'source': 'f95zone', 'id': '93340'}});
    expect((reply['data'] as Map).containsKey('record'), isFalse, reason: 'contract 3: the item.page bundles only');
    final meta = itemFacet(reply, 'meta');
    expect(meta['title'], 'Eternum');
    expect(meta['tags'], ['2dcg', 'voyeurism'], reason: 'a number F95Checker does not name is left out');
    expect(meta['votes'], 310);
    expect(meta['updated'], 1700000000000);
    final entries = itemFacet(reply, 'dl')['entries'] as List;
    expect(entries.map((d) => (d as Map)['link']), [fixtureMirror(0), fixtureMirror(1)]);
    expect(entries.first, containsPair('section', 'Win/Linux'));

    host.signedIn = true;
    host.web['https://f95zone.to/threads/93340/'] = [200, '<a href="https://datanodes.to/f/2">DATANODES</a>'];
    host.captured = {'url': 'https://dl.datanodes.to/2', 'fileName': 'Eternum-0.9.6-pc.zip', 'session': 'w-2'};
    final result = await plugin.job('library.updates', 'download', {'source': 'f95zone', 'id': '93340', 'link': fixtureMirror(1), 'version': '0.9.5'});
    expect(result['ok'], isTrue);
    expect(jsonDecode((result['values'] as Map)['download'] as String), host.captured);
    host.capturedFiles = [
      host.captured!,
      {'url': 'https://dl.datanodes.to/3', 'fileName': 'Eternum-0.9.6-patch.zip', 'session': 'w-3'},
    ];
    final multiple = await plugin.job('library.updates', 'download', {'source': 'f95zone', 'id': '93340', 'link': fixtureMirror(1), 'version': '0.9.5'});
    expect(multiple['ok'], isTrue);
    expect(jsonDecode((multiple['values'] as Map)['downloads'] as String), host.capturedFiles);
    expect(host.browserLimits, [16, 16]);
    final moved = await plugin.job('library.updates', 'download', {'source': 'f95zone', 'id': '93340', 'link': '1:MEGA'});
    expect(moved['ok'], isFalse, reason: 'a link the thread no longer lists at that place is refused');
  });

  test("the record page's watch switch watches the thread here and sends it to F95zone", () async {
    final host = FakeHost();
    final plugin = pluginOn(host);
    host.web['https://api.f95checker.dev/full/93340?ts=0'] = [200, jsonEncode(fullAnswer)];
    Future<Map> watch() async =>
        itemFacet(await plugin.handle({'point': 'library.updates', 'op': 'record', 'args': {'source': 'f95zone', 'id': '93340'}}), 'watch');
    final off = await watch();
    expect(off['kind'], 'toggle');
    expect(off['value'], isFalse);
    expect(off['call'], containsPair('kind', 'job'));
    // Signed out: kept here, and said so.
    final kept = await plugin.job('ui.facets', 'setWatched', {...(off['call'] as Map)['args'] as Map<String, dynamic>, 'value': true});
    expect((kept['values'] as Map)['message'], contains('Sign in to F95zone'));
    expect((await watch())['value'], isTrue);
    final context = Context.fromJson(jsonDecode(utf8.decode(host.files['context.json']!)) as Map<String, dynamic>);
    expect(context.watched[93340]?.name, 'Eternum');
  });

  test('a thread page served to a guest is told from a member\'s and from a browser check', () {
    expect(guestPage('<!DOCTYPE html><html id="XF" lang="en-US" data-logged-in="false" class="has-no-js">'), isTrue);
    expect(guestPage('<html id="XF" data-logged-in="true">'), isFalse);
    expect(guestPage('<html><head><title>Just a moment...</title>'), isFalse, reason: 'not XenForo: not a guest page');
  });

  test('a session F95zone answers as a guest is cleared, and the download asks for a sign-in (droidtop #599)', () async {
    final host = FakeHost();
    final plugin = pluginOn(host);
    host.web['https://api.f95checker.dev/full/93340?ts=0'] = [200, jsonEncode(fullAnswer)];
    host.signedIn = true;
    host.web['https://f95zone.to/threads/93340/'] = [200, '<html id="XF" data-logged-in="false"><a href="https://f95zone.to/login/">Log in</a>'];
    final reply = await plugin.handle({'point': 'library.updates', 'op': 'record', 'args': {'source': 'f95zone', 'id': '93340'}});
    final downloads = itemFacet(reply, 'dl')['entries'] as List;
    expect(downloads.every((d) => !(d as Map).containsKey('url')), isTrue);
    expect(host.signedIn, isFalse, reason: 'the dead session is cleared, so droidtop shows the account signed out');

    host.signedIn = true;
    final result = await plugin.job('library.updates', 'download', {'source': 'f95zone', 'id': '93340', 'link': fixtureMirror(1)});
    expect(result, {'ok': false, 'error': signInForLinks});
    expect(host.signedIn, isFalse);
    final signedOut = await plugin.job('library.updates', 'download', {'source': 'f95zone', 'id': '93340', 'link': fixtureMirror(1)});
    expect(signedOut['error'], signInForLinks, reason: 'never "no link now" for a guest');
  });

  test("signed in, the record carries each mirror's address for droidtop to open (droidtop #599)", () async {
    final host = FakeHost();
    final plugin = pluginOn(host);
    host.web['https://api.f95checker.dev/full/93340?ts=0'] = [200, jsonEncode(fullAnswer)];
    host.signedIn = true;
    host.web['https://f95zone.to/threads/93340/'] = [200, '<a href="https://datanodes.to/f/2">DATANODES</a>'];
    final reply = await plugin.handle({'point': 'library.updates', 'op': 'record', 'args': {'source': 'f95zone', 'id': '93340'}});
    final downloads = itemFacet(reply, 'dl')['entries'] as List;
    expect((downloads[1] as Map)['url'], 'https://datanodes.to/f/2');
    expect((downloads[0] as Map).containsKey('url'), isFalse, reason: 'the page has no AKIRABOX link: that mirror stays a token');
    expect((downloads[0] as Map)['link'], fixtureMirror(0));
  });

  test('the signed-in record uses shared thread entries without sending later posts', () async {
    final host = FakeHost()..signedIn = true;
    final plugin = pluginOn(host);
    host.web['https://api.f95checker.dev/full/93340?ts=0'] = [200, jsonEncode(fullAnswer)];
    host.web['https://f95zone.to/threads/93340/'] = [
      200,
      '<article class="message message-threadStarterPost"><div class="bbWrapper">DOWNLOAD</div></article>'
      '<article class="message"><div class="bbWrapper">Later reply</div></article>',
    ];
    host.parsedDownloads = [
      {'section': 'Win/Linux', 'build': 'Steam Build', 'host': 'PIXELDRAIN', 'label': 'PIXELDRAIN',
        'url': 'https://pixeldrain.com/u/build', 'kind': 'page', 'role': 'build', 'official': true, 'systems': ['windows', 'linux']},
      {'section': 'Extras', 'host': 'GOFILE', 'label': 'Unofficial port',
        'url': 'https://gofile.io/d/extra', 'kind': 'page', 'role': 'extra', 'official': false},
    ];
    final reply = await plugin.handle({'point': 'library.updates', 'op': 'record', 'args': {'source': 'f95zone', 'id': '93340'}});
    expect(itemFacet(reply, 'dl')['entries'], host.parsedDownloads);
    expect(host.parsedPosts.single, contains('DOWNLOAD'));
    expect(host.parsedPosts.single, isNot(contains('Later reply')));

    host.web['https://api.f95checker.dev/full/93340?ts=0'] = [200, jsonEncode({...fullAnswer, 'downloads': []})];
    final unindexed = await plugin.handle({'point': 'library.updates', 'op': 'record', 'args': {'source': 'f95zone', 'id': '93340'}});
    expect(itemFacet(unindexed, 'dl')['entries'], host.parsedDownloads);

    host.parsedDownloads = [];
    host.parserMessage = 'The page has no known layout';
    final fallback = await plugin.handle({'point': 'library.updates', 'op': 'record', 'args': {'source': 'f95zone', 'id': '93340'}});
    expect(itemFacet(fallback, 'dl-status')['sub'], 'The page has no known layout. Open the thread to choose a mirror.');
  });

  test('a game linked to its thread is that thread for the scraper, no search', () async {
    final host = FakeHost();
    final reply = data(await pluginOn(host).handle({
      'point': 'library.metadata',
      'op': 'match',
      'args': {'title': 'Anything', 'sourceLinks': {'f95zone': '93340'}},
    }));
    expect(reply['candidates'], [
      {'ids': {'thread': '93340'}, 'confidence': 1.0},
    ]);
    expect(host.requested, isEmpty);
  });

  test('a change to the watch list publishes it as the context copy (docs/CONTEXT.md)', () async {
    final host = FakeHost();
    final plugin = pluginOn(host);
    await plugin.job('ui.facets', 'setWatched', {'id': '93340', 'name': 'Eternum', 'value': true});
    expect(host.opened, isNotNull, reason: 'the context is declared before it is published');
    expect((host.opened!['fields'] as List).map((f) => (f as Map)['name']), containsAll(['installed', 'notes']));
    expect(host.published!['93340'], containsPair('name', 'Eternum'));
    expect(host.published!['93340'], containsPair('installed', ''));
    final context = Context.fromJson(jsonDecode(utf8.decode(host.files['context.json']!)) as Map<String, dynamic>);
    expect(context.copyKeys, {93340});
  });

  test('a received copy is brought in, and unwatches only what the last shared copy had', () async {
    final host = FakeHost();
    final plugin = pluginOn(host);
    await plugin.job('ui.facets', 'setWatched', {'id': '1', 'name': 'One', 'value': true});
    await plugin.job('ui.facets', 'setWatched', {'id': '2', 'name': 'Two', 'value': true});
    // Watched here after that copy was shared, and not yet in any copy.
    final before = Context.fromJson(jsonDecode(utf8.decode(host.files['context.json']!)) as Map<String, dynamic>);
    before.watched[3] = WatchedThread(id: 3, name: 'Three', changedAt: 1);
    host.files['context.json'] = utf8.encode(jsonEncode(before.toJson()));
    // The computer installed 0.2 of thread 1, unwatched thread 2 and watched thread 4.
    host.copy = {
      '1': {'name': 'One', 'version': '0.3', 'installed': '0.2', 'finished': '', 'notes': ''},
      '4': {'name': 'Four', 'version': '1.0', 'installed': '', 'finished': '', 'notes': 'from the PC'},
    };
    expect(await plugin.onEvent('context.received'), {'ok': true});
    final after = Context.fromJson(jsonDecode(utf8.decode(host.files['context.json']!)) as Map<String, dynamic>);
    expect(after.watched[1]!.installed, '0.2');
    expect(after.watched[1]!.version, '0.3');
    expect(after.watched[1]!.finished, isNull, reason: 'empty text is not set');
    expect(after.watched[2]!.watched, isFalse);
    expect(after.watched[3]!.watched, isTrue, reason: 'not in the last shared copy, so not unwatched by this one');
    expect(after.watched[4]!.notes, 'from the PC');
    expect(after.copyKeys, {1, 4});
  });

  test('without context sync in droidtop, the watch list still changes', () async {
    final host = FakeHost()..contexts = false;
    final kept = await pluginOn(host).job('ui.facets', 'setWatched', {'id': '7', 'name': 'Seven', 'value': true});
    expect(kept['ok'], isTrue);
    final context = Context.fromJson(jsonDecode(utf8.decode(host.files['context.json']!)) as Map<String, dynamic>);
    expect(context.watched[7]!.watched, isTrue);
    expect(context.copyKeys, isEmpty);
  });

  test('featured lists the Latest Updates newest first, banner as box art, and nothing for a console (droidtop #612)', () async {
    final host = FakeHost();
    host.web['https://f95zone.to/sam/latest_alpha/latest_data.php?cmd=list&cat=games&page=1&sort=date&rows=2'] = [
      200,
      jsonEncode({
        'status': 'ok',
        'msg': {
          'data': [
            {'thread_id': 93340, 'title': 'Eternum', 'creator': 'Caribdis', 'version': 'v0.9.5', 'cover': 'https://attachments.f95zone.to/eternum.png'},
            {'thread_id': 5, 'title': 'No Picture', 'creator': 'Someone'},
          ],
        },
      }),
    ];
    final plugin = pluginOn(host);
    final results = data(await plugin.handle({'point': 'library.sources', 'op': 'featured', 'args': {'limit': 2}}))['results'] as List;
    expect(results.map((r) => (r as Map)['title']), ['Eternum', 'No Picture']);
    final art = ((results.first as Map)['facets'] as List).first as Map;
    expect(art['role'], 'cover');
    expect(art['url'], 'https://attachments.f95zone.to/eternum.png');
    expect((results.last as Map).containsKey('facets'), isFalse);

    final console = data(await plugin.handle({'point': 'library.sources', 'op': 'featured', 'args': {'platform': 'snes', 'limit': 2}}));
    expect(console['results'], isEmpty);
    expect(host.requested.length, 1, reason: 'a console page asks F95zone nothing');
  });

  test('an op that is not offered says so with droidtop\'s own error code', () async {
    final reply = await pluginOn(FakeHost()).handle({'point': 'library.artwork', 'op': 'list', 'args': {}});
    expect(reply['ok'], isFalse);
    expect((reply['error'] as Map)['code'], 'UNSUPPORTED');
  });

  test("the settings draw no sign-in, account or sign-out row: droidtop's account row is the one way in", () async {
    final host = FakeHost();
    for (final signedIn in [false, true]) {
      host.signedIn = signedIn;
      final reply = data(await pluginOn(host).handle({'point': 'ui.facets', 'op': 'get', 'args': {'target': 'settings.page'}}));
      final view = jsonEncode(reply);
      expect(view.contains('signIn'), isFalse, reason: view);
      expect(view.contains('signOut'), isFalse, reason: view);
      expect(view.contains('"account"'), isFalse, reason: view);
      final facet = (reply['facets'] as List).single as Map;
      expect(facet['id'], signedIn ? 'sync' : 'watched');
      if (signedIn) expect(facet['call'], {'op': 'syncWatched', 'kind': 'job'});
    }
  });

  test('a target it does not declare gets no facets', () async {
    final reply = data(await pluginOn(FakeHost()).handle({'point': 'ui.facets', 'op': 'get', 'args': {'target': 'quickmenu'}}));
    expect(reply['facets'], isEmpty);
  });

  for (final failure in [
    (status: 503, body: 'unavailable', code: 'FAILED'),
    (status: 200, body: '<title>Just a moment</title>', code: 'BROWSER_CHECK_REQUIRED'),
    (status: 200, body: '<html data-logged-in="false">sign in</html>', code: 'SIGN_IN_REQUIRED'),
    (status: 429, body: 'slow down', code: 'RATE_LIMITED'),
  ]) {
    test('an incomplete watch list preserves local state: ${failure.code}', () async {
      final host = FakeHost()..signedIn = true;
      final original = utf8.encode(jsonEncode(Context(siteSyncedAt: 1000, watched: {
        42: WatchedThread(id: 42, name: 'Keep me', changedAt: 100),
      }).toJson()));
      host.files['context.json'] = original;
      host.web['https://f95zone.to/watched/threads?page=1'] = [
        200, '<html data-csrf="token"><a data-tp-primary="on" href="/threads/one.1/">One</a><a class="pageNav-jump--next">Next</a></html>',
      ];
      host.web['https://f95zone.to/watched/threads?page=2'] = [failure.status, failure.body];
      await expectLater(pluginOn(host).syncWatched(), throwsA(isA<HostError>().having((e) => e.code, 'code', failure.code)));
      expect(host.files['context.json'], original);
      expect(host.published, isNull);
      expect(host.requested.where((r) => r.startsWith('POST')), isEmpty);
    });
  }

  for (final response in ['<html>unexpected page</html>', '{"status":"error"}']) {
    test('an unconfirmed watch change stays pending: $response', () async {
      final host = FakeHost()..signedIn = true;
      final original = utf8.encode(jsonEncode(Context(siteSyncedAt: 1000, watched: {
        42: WatchedThread(id: 42, name: 'Pending', changedAt: 2000),
      }).toJson()));
      host.files['context.json'] = original;
      host.web['https://f95zone.to/watched/threads?page=1'] = [200, '<html data-csrf="token"><p>You are not watching any threads.</p></html>'];
      host.web['https://f95zone.to/threads/42/watch'] = [200, response];
      await expectLater(pluginOn(host).syncWatched(), throwsA(isA<HostError>().having((e) => e.code, 'code', 'FAILED')));
      expect(host.files['context.json'], original);
      expect(host.published, isNull);
    });
  }

  test('a complete empty watch list still removes previously synced threads', () async {
    final host = FakeHost()..signedIn = true;
    host.files['context.json'] = utf8.encode(jsonEncode(Context(siteSyncedAt: 1000, watched: {
      42: WatchedThread(id: 42, name: 'Removed on site', changedAt: 100),
    }).toJson()));
    host.web['https://f95zone.to/watched/threads?page=1'] = [200, '<html data-csrf="token"><p>You are not watching any threads.</p></html>'];
    await pluginOn(host).syncWatched();
    final saved = Context.fromJson(jsonDecode(utf8.decode(host.files['context.json']!)));
    expect(saved.watched[42]!.watched, isFalse);
    expect(saved.siteSyncedAt, 5000);
  });

  test('after a sign-in through droidtop, the account name goes to droidtop and the watch list syncs', () async {
    final host = FakeHost()..signedIn = true;
    host.web['https://f95zone.to/watched/threads?page=1'] = [
      200,
      '<html data-csrf="1,a"><span class="p-navgroup-user-linkText">Reader &amp; Co</span><a href="/threads/x.93340/">x</a></html>',
    ];
    expect(await pluginOn(host).onEvent('web.session.signed_in'), {'ok': true});
    expect(host.account, 'Reader & Co');
    expect(host.requested, contains('GET https://f95zone.to/watched/threads?page=1'));
    expect(accountName('<p>no navigation</p>'), isNull);
  });

  group('an unlinked game is found by its title and its folder name (droidtop #575)', () {
    void feed(FakeHost host, String query, List<Map<String, Object>> threads) {
      host.web[Uri.https('f95zone.to', '/sam/latest_alpha/latest_data.php', {
        'cmd': 'list', 'cat': 'games', 'page': '1', 'search': query, 'sort': 'likes', 'rows': '15',
      }).toString()] = [200, jsonEncode({'status': 'ok', 'msg': {'data': threads}})];
    }

    Future<List> match(FakeHost host, Map<String, dynamic> args) async =>
        data(await pluginOn(host).handle({'point': 'library.metadata', 'op': 'match', 'args': args}))['candidates'] as List;

    test('one exact name is the game, and its fetch links it', () async {
      final host = FakeHost();
      feed(host, 'Eternum', [
        {'thread_id': 93340, 'title': 'Eternum'},
        {'thread_id': 5, 'title': 'Eternum Mod'},
      ]);
      final candidates = await match(host, {'title': 'Eternum', 'folder': {'name': 'Eternum-0.9.5-pc'}});
      expect(candidates, [
        {'ids': {'thread': '93340'}, 'confidence': 0.95, 'title': 'Eternum'},
      ]);
      // The folder's name searched as "Eternum" too, so it was asked once.
      expect(host.requested.where((r) => r.contains('latest_data')).length, 1);
      host.web['https://api.f95checker.dev/full/93340?ts=0'] = [200, jsonEncode(fullAnswer)];
      final fetched = data(await pluginOn(host).handle({'point': 'library.metadata', 'op': 'fetch', 'args': {'ids': {'thread': '93340'}}}));
      expect(fetched['sourceLinks'], {'f95zone': '93340'});
      expect(fetched['cover'], 'https://attachments.f95zone.to/2023/10/3018543_f95zone_banner.png');
    });

    test('a second scrape within the week asks neither site again', () async {
      final host = FakeHost();
      feed(host, 'Eternum', [
        {'thread_id': 93340, 'title': 'Eternum'},
      ]);
      host.web['https://api.f95checker.dev/full/93340?ts=0'] = [200, jsonEncode(fullAnswer)];
      for (var pass = 0; pass < 2; pass++) {
        await match(host, {'title': 'Eternum'});
        data(await pluginOn(host).handle({'point': 'library.metadata', 'op': 'fetch', 'args': {'ids': {'thread': '93340'}}}));
      }
      expect(host.requested.where((r) => r.contains('latest_data')).length, 1);
      expect(host.requested.where((r) => r.contains('/full/93340')).length, 1);
    });

    test('the folder name finds what the title does not, and two exact names tie', () async {
      final host = FakeHost();
      feed(host, 'BADIK', []);
      feed(host, 'BeingADIK', [
        {'thread_id': 1, 'title': 'Being a DIK'},
        {'thread_id': 2, 'title': 'BeingADIK'},
      ]);
      final candidates = await match(host, {'title': 'BADIK', 'folder': {'name': 'BeingADIK_v0.9.0-pc'}});
      expect(candidates.map((c) => c['ids']['thread']), ['1', '2']);
      expect(candidates.map((c) => c['confidence']).toSet(), {0.6});
    });

    test('a release folder name loses its version and platform, a name ending in a number keeps it', () {
      expect(folderTitle('Eternum-0.9.5-pc'), 'Eternum');
      expect(folderTitle('Game_Ep3-win'), 'Game');
      expect(folderTitle('Love Season 0.8.1a'), 'Love Season');
      expect(folderTitle('Fallout 4'), 'Fallout 4');
    });
  });
}
