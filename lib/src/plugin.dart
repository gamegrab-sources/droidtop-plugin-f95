import 'dart:convert';

import 'f95.dart';
import 'host.dart';
import 'state.dart';
import 'thread.dart';

/// The source key droidtop stores a person's thread links under: the `id`
/// of this plugin's `library.updates` entry. Never change it: droidtop
/// moved every link made before F95 support left its core to this key.
const String sourceKey = 'f95zone';

/// F95zone's sign-in page, and the cookie XenForo sets once someone is signed in.
const String loginUrl = 'https://f95zone.to/login/';
const String signedInCookie = 'xf_user';

const String _stateFile = 'state.json';
const String _contextFile = 'context.json';

/// The context F95Checker's adapter serves on the person's computers (docs/CONTEXT.md; droidtop docs/plugin-api.md 3
/// F8): the plugin's manifest declares its adapter under `computers.context_adapter`.
const String contextId = 'f95checker';

/// The context's fields as droidtop merges them: what F95Checker's index and the person's renames say comes from
/// the computer; what the person marks travels both ways, the handheld's mark winning a clash, and two different
/// notes are the person's to choose.
const List<Map<String, String>> contextFields = [
  {'name': 'name', 'direction': 'to_device', 'rule': 'computer'},
  {'name': 'url', 'direction': 'to_device', 'rule': 'computer'},
  {'name': 'version', 'direction': 'to_device', 'rule': 'computer'},
  {'name': 'installed', 'direction': 'both', 'rule': 'device'},
  {'name': 'finished', 'direction': 'both', 'rule': 'device'},
  {'name': 'notes', 'direction': 'both', 'rule': 'ask'},
];

/// The plugin's answers to droidtop's calls, by extension point and op
/// (droidtop docs/plugin-api.md 3: A2 sources, A3 metadata, A6 updates, C
/// settings), and the jobs droidtop starts on it. Everything it shows is a
/// view document droidtop draws; it draws nothing itself.
class F95Plugin {
  F95Plugin(this.host, {F95Client? client, int Function()? now})
      : services = Services(host),
        _client = client,
        _now = now ?? (() => DateTime.now().millisecondsSinceEpoch);

  final Host host;
  final Services services;
  final F95Client? _client;
  final int Function() _now;
  Future<void> _updateCheckQueue = Future<void>.value();
  Future<void> _watchListQueue = Future<void>.value();
  Future<String>? _queuedSync;

  // Each watch-list operation reads and writes the same local context.
  Future<T> _withWatchList<T>(Future<T> Function() operation) {
    final result = _watchListQueue.then((_) => operation());
    _watchListQueue = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }

  F95Client get client => _client ?? F95Client(services);

  Future<Map<String, dynamic>> handle(Map<String, dynamic> envelope) async {
    final point = envelope['point'];
    final op = envelope['op'];
    final rawArgs = envelope['args'];
    final surface = envelope['surface'];
    if (point is! String || op is! String ||
        (rawArgs != null && (rawArgs is! Map || rawArgs.keys.any((key) => key is! String))) ||
        (surface != null && surface is! Map)) {
      return Reply.error('INVALID_ARGS', 'Invalid F95Zone action request.');
    }
    final args = (rawArgs as Map?)?.cast<String, dynamic>() ?? const <String, dynamic>{};
    try {
      switch ('$point $op') {
        case 'library.updates resolve':
          return _resolve(args);
        case 'library.updates check':
          // A check reads and writes the same history as every other check.
          final check = _updateCheckQueue.then((_) => _check(args));
          _updateCheckQueue = check.then<void>((_) {}, onError: (Object _, StackTrace _) {});
          return await check;
        case 'library.updates match':
          return await _match(args);
        case 'library.updates record':
          return await _record(args);
        case 'library.sources form':
          return Reply.ok(searchForm());
        case 'library.sources search':
          return await _search(args);
        case 'library.sources featured':
          return await _featured(args);
        case 'library.sources detail':
          return await _detail(args);
        case 'library.metadata match':
          return await _metadataMatch(args, choosing: (surface as Map?)?['place'] == 'pick');
        case 'library.metadata fetch':
          return await _metadataFetch(args);
        case 'ui.facets get':
          return Reply.ok(await _facets('${args['target'] ?? ''}'));
      }
      return Reply.error('UNSUPPORTED', 'not offered: $point $op');
    } on HostError catch (e) {
      // The shared codes pass through as themselves (docs/plugin-api.md 1.11, point 4); anything else is FAILED.
      return Reply.error(sharedCodes.contains(e.code) ? e.code : 'FAILED', e.message);
    } on FormatException {
      return Reply.error('FAILED', unreadablePage);
    }
  }

  /// A job droidtop started: [op] on [point]. The result is `{ok, error?, values?}`; values are strings.
  Future<Map<String, dynamic>> job(String point, String op, Map<String, dynamic> args) async {
    try {
      switch ('$point $op') {
        case 'library.sources signIn':
          // A game page's Sign in: the job asks for the sign-in it needs, in droidtop's same web view and session.
          final ok = await services.signIn(loginUrl, doneCookie: signedInCookie);
          if (!ok) return _done('F95Zone sign-in did not finish. Select Sign in to try again.');
          const syncFailed = 'Signed in to F95zone. The watch list could not sync. Try syncing it from F95zone settings.';
          try {
            final summary = await syncWatched();
            return _done('Signed in to F95Zone. $summary');
          } on HostError catch (error) {
            if (error.code == 'SIGN_IN_REQUIRED') rethrow;
            return _done('Signed in to F95zone. Watch-list sync stopped: ${error.message}');
          } on FormatException {
            return _done(syncFailed);
          }
        // The settings page's "Sync the watch list now" (the manifest's declared settings); ui.facets is the older page's.
        case 'ui.settings syncWatched':
        case 'ui.facets syncWatched':
          return _done(await syncWatched());
        case 'ui.facets setWatched':
          return _done(await setWatched(args));
        case 'library.sources acquire':
          return await _acquire(args);
        case 'library.updates download':
          return await _download(args);
      }
      return {'ok': false, 'error': 'not offered: $point $op'};
    } on HostError catch (e) {
      // Jobs return a message. Keep Droidtop’s recovery action even when
      // the broker supplied a code with no matching phrase in its message.
      final message = switch (e.code) {
        'SIGN_IN_REQUIRED' => signInForLinks,
        'BROWSER_CHECK_REQUIRED' => browserCheckForDownloads,
        'RATE_LIMITED' => rateLimitedForDownloads,
        _ => e.message,
      };
      return {'ok': false, 'error': message};
    } on FormatException {
      return {'ok': false, 'error': unreadablePage};
    }
  }

  /// An event droidtop sent: after the person signed in to F95zone through droidtop, the account's name for its
  /// account row, and the watch list. The answer starts no job.
  Future<Map<String, dynamic>> onEvent(String event) async {
    if (event == 'context.received') {
      try {
        await takeReceived();
      } on HostError {
        // The copy stays droidtop's current one; it is read again at the next event.
      }
      return {'ok': true};
    }
    if (event == 'web.session.signed_in') {
      try {
        await syncWatched();
      } on HostError {
        // Sync updates the settings row before it reports the failure.
      } on FormatException {
        // As above.
      }
    }
    return {'ok': true};
  }

  Future<void> _setWatchSyncStatus(String status) async {
    try {
      await services.setSettingText('sync', sub: status);
    } on HostError {
      // Settings feedback is best effort and does not change the sync outcome.
    }
  }

  Map<String, dynamic> _done(String message, [Map<String, String> more = const {}]) =>
      {'ok': true, 'values': {'message': message, ...more}};

  // ------------------------------------------------------------ updates (A6)

  /// A person's pasted link or number, read without asking the site.
  Map<String, dynamic> _resolve(Map<String, dynamic> args) {
    final thread = F95Thread.parse(args['text'] as String? ?? '');
    if (thread == null) return Reply.ok();
    return Reply.ok({
      'found': {'id': '$thread', 'url': F95Thread.url(thread)},
    });
  }

  /// droidtop's update round for the threads people linked: a fast check of
  /// all, a full check only of the ones whose stamp moved (F95Checker's own
  /// way), and one notification for new versions found.
  Future<Map<String, dynamic>> _check(Map<String, dynamic> args) async {
    final requested = args['ids'];
    if (requested != null && requested is! List) return Reply.error('INVALID_ARGS', 'Expected a list of thread IDs');
    final ids = <int>{
      for (final value in (requested as List? ?? const []))
        if (_threadId(value) case final int id) id,
    }.toList();
    if (ids.isEmpty) return Reply.ok({'answers': <Object>[]});
    final PluginState state;
    try {
      final saved = await services.readJson(_stateFile, preserveOnError: true);
      state = PluginState.fromJson(saved);
    } on HostError {
      throw HostError('FAILED', 'Could not read saved F95Zone update history. Try again later.');
    } on FormatException {
      throw HostError('FAILED', 'Saved F95Zone update history is incomplete. The file was kept.');
    }
    final f95 = client;
    // F95Checker's index first; when it cannot answer (down, a browser check, a web page instead of data), each thread
    // is read from F95zone itself (Droidtop/tracker#837). A failure reading one
    // changed thread only falls back for that thread.
    Map<int, int>? stamps;
    try {
      stamps = await f95.fastCheck(ids);
    } on HostError catch (error) {
      if (error.code == 'RATE_LIMITED') rethrow;
      stamps = null;
    }
    final answers = <Map<String, dynamic>>[];
    final news = <String>[];
    HostError? threadFailure;
    for (final id in ids) {
      final last = state.checks[id];
      final previous = last?.version;
      var check = last ?? ThreadCheck(id: id);
      // An omitted stamp can also mean the index could not answer for this ID.
      final stamp = stamps?[id];
      var useIndex = stamp != null;
      if (stamp != null) {
        if (last == null || last.version == null || stamp > last.stamp) {
          ThreadDetail? detail;
          try {
            detail = await f95.full(id, stamp: stamp);
          } on HostError catch (error) {
            if (error.code == 'RATE_LIMITED') rethrow;
            detail = null;
          }
          if (detail == null) {
            useIndex = false;
          } else {
            check
              ..stamp = stamp
              ..version = detail.version
              ..title = detail.name;
          }
        }
      }
      if (!useIndex) {
        final ({String name, String? version})? page;
        try {
          page = await f95.fromPage(id);
        } on HostError catch (error) {
          if (error.code != 'FAILED') rethrow;
          threadFailure ??= error;
          continue;
        }
        if (page == null) {
          answers.add({'id': '$id', 'gone': true});
          continue;
        }
        check
          // A thread title can omit its version even when the index knew it.
          ..version = page.version ?? check.version
          ..title = page.name;
      }
      state.checks[id] = check;
      final version = check.version;
      if (version != null && previous != null && version != previous && check.notified != version) {
        news.add('${check.title ?? 'F95zone thread $id (name not given)'}: $version');
        check.notified = version;
      }
      answers.add({'id': '$id', 'version': version, 'url': threadUrl(id)});
    }
    if (answers.isEmpty && threadFailure != null) throw threadFailure;
    await services.writeJson(_stateFile, state.toJson(), atomic: true);
    if (news.isNotEmpty) {
      await services.notify(
        news.length == 1 ? 'New version on F95zone' : '${news.length} new versions on F95zone',
        news.take(8).join('\n'),
      );
    }
    return Reply.ok({'answers': answers});
  }

  /// Threads that may be the game called `title`: the person's own watched
  /// threads with that name first, then F95zone's search.
  Future<Map<String, dynamic>> _match(Map<String, dynamic> args) async {
    final title = args['title'] as String? ?? '';
    final key = nameKey(title);
    final context = Context.fromJson(await services.readJson(_contextFile));
    final candidates = <Map<String, dynamic>>[];
    final seen = <int>{};
    for (final w in context.active) {
      if (key.isNotEmpty && nameKey(w.name) == key && seen.add(w.id)) {
        candidates.add({
          'id': '${w.id}',
          'title': w.name,
          if (w.version != null) 'version': w.version,
          'url': threadUrl(w.id),
          'note': w.installed == null ? 'On your watch list' : 'On your watch list, ${w.installed} installed',
        });
      }
    }
    for (final t in await client.search(title, rows: 15)) {
      if (!seen.add(t.id)) continue;
      final watched = context.watched[t.id]?.watched == true;
      candidates.add({
        'id': '${t.id}',
        'title': t.title,
        if (t.version != null) 'version': t.version,
        'url': threadUrl(t.id),
        'note': [if (t.creator.isNotEmpty) 'by ${t.creator}', if (watched) 'on your watch list'].join(', '),
      });
    }
    return Reply.ok({'candidates': candidates.take(20).toList()});
  }

  // ------------------------------------------------------------ sources (A2)

  Future<Map<String, dynamic>> _search(Map<String, dynamic> args) async {
    final values = (args['values'] as Map?)?.cast<String, dynamic>() ?? const {};
    final query = (args['query'] as String?) ?? values['query'] as String? ?? '';
    if (sanitizeQuery(query).isEmpty) return Reply.ok({'results': <Object>[]});
    final results = await client.search(query);
    return Reply.ok({'results': results.map(searchResult).toList()});
  }

  /// `library.sources` `featured` (droidtop docs/plugin-api.md 1.8, Droidtop/tracker#612): F95zone's Latest Updates,
  /// newest first, for droidtop's Get new games page. Only PC games are listed, so a console's page gets none.
  Future<Map<String, dynamic>> _featured(Map<String, dynamic> args) async {
    final platform = (args['platform'] as String?)?.trim() ?? '';
    if (!featuredPlatforms.contains(platform)) return Reply.ok({'results': <Object>[]});
    final limit = ((args['limit'] as num?)?.toInt() ?? 20).clamp(1, 60);
    final results = await client.latest(rows: limit);
    return Reply.ok({'results': results.take(limit).map(searchResult).toList()});
  }

  Future<Map<String, dynamic>> _detail(Map<String, dynamic> args) async {
    final id = _threadId(_field(args['ref'], 'id'));
    if (id == null) return Reply.error('INVALID_ARGS', 'Missing thread');
    final detail = await client.full(id);
    if (detail == null) return Reply.error('NOT_FOUND', 'That thread is private, moved or deleted');
    return Reply.ok(detailView(detail, signedIn: await _signInStatus()));
  }

  /// `library.updates` `record`: the thread as droidtop's record page shows it (droidtop docs/plugin-api.md 3 A6;
  /// F95Checker's Overview, Changelog, Downloads and Info, as f95seeker draws them). Each download's `link` is the
  /// mirror's place and label, which `download` checks against the thread as it is then.
  Future<Map<String, dynamic>> _record(Map<String, dynamic> args) async {
    final id = _threadId(args['id']);
    if (id == null) return Reply.error('INVALID_ARGS', 'Missing thread');
    final detail = await client.full(id);
    if (detail == null) return Reply.error('NOT_FOUND', 'That thread is private, moved or deleted');
    // Each mirror's address, read once from the thread page now (links are for members), so droidtop keeps it with the
    // record and opens it itself in its web view; nothing is fetched again to download (droidtop Droidtop/tracker#599).
    Map<int, String> addresses = const {};
    List<Map<String, dynamic>>? parsedDownloads;
    final signIn = detail.mirrors.isEmpty ? false : await _signInStatus();
    String? downloadStatus;
    if (detail.mirrors.isNotEmpty && signIn != true) {
      downloadStatus = signIn == false
          ? signInForLinks
          : 'Could not check the account. Open F95zone settings and check your sign-in.';
    }
    if (signIn == true) {
      try {
        final page = await services.http(detail.url, session: true);
        final browserCheck = checkPage(page.body);
        if (!browserCheck && _signedOutPage(page)) {
          // F95zone no longer honours the session droidtop keeps: say so by clearing it, so droidtop shows the account
          // signed out and offers its sign-in, instead of links that cannot be had (droidtop Droidtop/tracker#599).
          await _endSession();
          downloadStatus = signInForLinks;
        } else if (browserCheck) {
          downloadStatus = browserCheckForDownloads;
        } else if (page.status == 429) {
          downloadStatus = rateLimitedForDownloads;
        } else if (page.status == 200) {
          final parsed = await services.parseThreadDownloads(starterPost(page.body));
          parsedDownloads = parsed.entries;
          if (parsedDownloads == null) {
            addresses = mirrorAddresses(detail, page.body);
            if (addresses.isEmpty && parsed.message != null) {
              downloadStatus = '${parsed.message!.replaceFirst(RegExp(r'[.!?]$'), '')}. Open the thread to choose a mirror.';
            }
          }
        }
      } on HostError catch (error) {
        // The broker can report the same conditions without returning the page.
        downloadStatus = switch (error.code) {
          'SIGN_IN_REQUIRED' => signInForLinks,
          'BROWSER_CHECK_REQUIRED' => browserCheckForDownloads,
          'RATE_LIMITED' => rateLimitedForDownloads,
          _ => downloadStatus,
        };
      }
    }
    // Contract 3's item.page bundles only, which droidtop draws through its guards (Droidtop/tracker#602), with the
    // watch switch: is this thread on the person's watch list.
    bool? watched;
    var watchPending = false;
    try {
      final context = await _readWatchContext();
      final entry = context.watched[id];
      watched = entry?.watched == true;
      watchPending = entry != null && context.needsWatchSync(entry);
    } on HostError {
      // The game page still works when the plugin cannot establish its watch state.
    }
    final item = itemPageOf(
      detail,
      addresses: addresses,
      parsedDownloads: parsedDownloads,
      downloadStatus: downloadStatus,
      watched: watched,
      watchPending: watchPending,
      watchUnavailable: watched == null,
    );
    final mirrorLookupIncomplete = parsedDownloads == null && addresses.length < detail.mirrors.length;
    if (watched == null || watchPending || mirrorLookupIncomplete) item['ttl'] = 60;
    return Reply.ok({'items': [item]});
  }

  /// The session F95zone answered as a guest is over: cleared, so droidtop shows the account signed out.
  Future<void> _endSession() async {
    try {
      await services.signOut();
      await _setWatchSyncStatus('Sign in to sync your watch list');
    } on HostError {
      // An older droidtop, or web.session turned off: the next page read says the same.
    }
  }

  /// `library.updates` `download`, a job: the mirror the person picked on droidtop's record page, opened the way the
  /// game page's Download is ([_acquire]). droidtop places the file as a new version folder of the linked game.
  Future<Map<String, dynamic>> _download(Map<String, dynamic> args) async {
    final id = _threadId(args['id']);
    if (id == null) return {'ok': false, 'error': 'Missing thread'};
    return _acquireMirror(id, args['link']);
  }

  /// The person's Download: the thread page (signed in, links are for
  /// members) gives the chosen mirror's link, droidtop's web view opens it
  /// with the session, and the file the page starts is handed back as the
  /// acquire reply's download, which droidtop runs in its Downloads place.
  Future<Map<String, dynamic>> _acquire(Map<String, dynamic> args) async {
    final id = _threadId(_field(args['ref'], 'id'));
    if (id == null) return {'ok': false, 'error': 'Missing thread'};
    if (args['openThread'] == true) {
      final opened = await services.openInSession(threadUrl(id), max: 16);
      if (opened.downloads.isNotEmpty) {
        final engine = args['engine'];
        return _done('Downloading from F95Zone', {
          ..._downloadFields(opened.downloads),
          if (engine is String && engineIds.containsValue(engine)) 'engine': engine,
        });
      }
      return {
        'ok': false,
        'error': opened.expired
            ? 'That link expired. Open the thread and choose a current mirror.'
            : 'The thread closed without a download.',
      };
    }
    return _acquireMirror(id, _field(args['values'], 'mirror'));
  }

  Future<Map<String, dynamic>> _acquireMirror(int id, Object? choice, {bool refreshExpired = true}) async {
    if (choice is! String || choice.trim().isEmpty) {
      return {'ok': false, 'error': 'Choose a download mirror on the F95Zone thread page.'};
    }
    if (_mirrorIndex(choice) == null) {
      return {'ok': false, 'error': 'That download choice is no longer available. Reopen the thread page and choose a current mirror.'};
    }
    final signedIn = await _signInStatus();
    if (signedIn == null) {
      return {
        'ok': false,
        'error': 'Droidtop couldn’t check your F95Zone sign-in. Check the account in F95Zone settings, then retry the download.',
      };
    }
    if (!signedIn) {
      throw HostError('SIGN_IN_REQUIRED', signInForLinks);
    }
    final detail = await client.full(id);
    if (detail == null) return {'ok': false, 'error': 'That thread is private, moved or deleted'};
    final index = mirrorFor(detail, choice);
    if (index == null) {
      return {'ok': false, 'error': 'That download choice is no longer available. Reopen the thread page and choose a current mirror.'};
    }
    final page = await services.http(detail.url, session: true);
    if (checkPage(page.body)) {
      throw HostError('BROWSER_CHECK_REQUIRED',
          'F95zone showed a browser check. Open the thread in Droidtop’s browser, complete the check, then retry the download.');
    }
    if (page.status == 429) {
      throw HostError('RATE_LIMITED', 'F95zone asked to slow down. Try again later.');
    }
    if (_signedOutPage(page)) {
      await _endSession();
      throw HostError('SIGN_IN_REQUIRED', signInForLinks);
    }
    if (page.status != 200) {
      return {'ok': false, 'error': httpError('F95zone', page.status)};
    }
    final initial = mirrorForDownload(detail, page.body, index);
    if (initial == null) {
      return {'ok': false, 'error': 'The selected mirror is unavailable. Open the thread to choose a current mirror.'};
    }
    var route = initial;
    var opened = await services.openInSession(route.url, max: 16);
    if (opened.downloads.isEmpty && opened.expired) {
      if (refreshExpired) return _acquireMirror(id, choice, refreshExpired: false);
      final alternate = mirrorForDownload(detail, page.body, index, skipUrl: route.url);
      if (alternate != null) {
        route = alternate;
        opened = await services.openInSession(route.url, max: 16);
      }
    }
    if (opened.downloads.isEmpty) {
      return {
        'ok': false,
        'error': opened.expired
            ? 'That link expired. Reopen the thread and choose a current mirror.'
            : 'No download was captured. Retry the mirror, or choose another one from the thread.',
      };
    }
    final title = detail.name ?? 'F95zone thread $id';
    return _done('Downloading $title from ${route.mirror.label}', {
      ..._downloadFields(opened.downloads),
      // droidtop pins the placed game to this engine's player (plugin-api 1.6, engine hint).
      'engine': ?detail.engineId,
    });
  }

  Map<String, String> _downloadFields(List<Map<String, dynamic>> files) => files.length == 1
      ? {'download': jsonEncode(files.single)}
      : {'downloads': jsonEncode(files)};

  // ----------------------------------------------------------- metadata (A3)

  Future<Map<String, dynamic>> _metadataMatch(Map<String, dynamic> args, {required bool choosing}) async {
    final linked = _threadId(_field(args['sourceLinks'], sourceKey));
    if (linked != null) {
      ThreadDetail? detail;
      if (choosing) {
        try {
          detail = await _scrapeThread(linked);
        } on HostError {
          // Keep the existing link visible even when its name cannot be loaded.
        } on FormatException {
          // A malformed index entry also leaves the link intact.
        }
      }
      // Droidtop asks separately without sourceLinks for alternatives.
      return Reply.ok({
        'candidates': [
          {
            'ids': {'thread': '$linked'},
            'confidence': 1.0,
            if (detail?.name case final String name) 'title': name,
            if (detail?.developer case final String developer) 'developer': developer,
          },
        ],
      });
    }
    // An unlinked game is searched by its title and by its folder's name, and only exact names count, as droidtop's
    // own sources match (droidtop docs/SPEC.md 7h, "A source's own match"). One thread is the game; several with the
    // same name tie, and droidtop asks the person to pick.
    final folder = (args['folder'] as Map?)?['name'] as String? ?? args['fileName'] as String? ?? '';
    final queries = <String, String>{};
    for (final query in [args['title'] as String? ?? '', folderTitle(folder)]) {
      final key = nameKey(query);
      if (key.isNotEmpty) queries.putIfAbsent(key, () => query);
    }
    final found = <int, String>{};
    Object? searchFailure;
    for (final entry in queries.entries) {
      try {
        for (final t in await _scrapeSearch(entry.key, entry.value)) {
          if (nameKey(t.key) == entry.key) found.putIfAbsent(t.value, () => t.key);
        }
      } on FormatException catch (error) {
        // The other query can still produce candidates for a manual picker.
        // An automatic match needs every query before it can decide uniqueness.
        if (!choosing) rethrow;
        searchFailure ??= error;
      } on HostError catch (error) {
        if (!choosing || found.isEmpty) rethrow;
        // Keep matches already found. A host refusal can also apply to
        // subsequent queries, so stop rather than issuing another request.
        searchFailure = error;
        break;
      }
    }
    if (found.isEmpty && searchFailure != null) throw searchFailure;
    return Reply.ok({
      'candidates': [
        for (final t in found.entries) {'ids': {'thread': '${t.key}'}, 'confidence': searchFailure == null && found.length == 1 ? 0.95 : 0.6, 'title': t.value},
      ],
    });
  }

  Future<Map<String, dynamic>> _metadataFetch(Map<String, dynamic> args) async {
    final id = _threadId(_field(args['ids'], 'thread'));
    if (id == null) return Reply.error('INVALID_ARGS', 'Missing thread');
    final detail = await _scrapeThread(id);
    if (detail == null) return Reply.error('NOT_FOUND', 'That thread is private, moved or deleted');
    return Reply.ok({
      // The thread this game is, so droidtop links the game to it: the next scrape and the update checks find it.
      'sourceLinks': {sourceKey: '$id'},
      if (detail.name case final String name) 'title': name,
      // The thread's banner, the picture people know a game by: droidtop fetches it itself as the cover.
      if (detail.image != null) 'cover': detail.image,
      if (detail.description != null) 'description': detail.description,
      if (detail.developer != null) 'developer': detail.developer,
      if (detail.engine != null) 'genre': detail.engine,
      if (detail.score != null && detail.score! > 0) 'rating': (detail.score! / 5).clamp(0.0, 1.0),
    });
  }

  /// How long the scrape keeps what F95zone and F95Checker told it: a game's name, banner and text rarely change, and
  /// a library of hundreds of games re-scraped each week would otherwise ask both sites for every one again. Game
  /// pages and update checks always ask anew.
  static const int scrapeCacheMs = 7 * 24 * 60 * 60 * 1000;

  Future<Map<String, dynamic>?> _fresh(String name) async {
    final Object? kept;
    try {
      kept = await services.readJson(name);
    } on HostError {
      return null;
    } on FormatException {
      return null;
    }
    if (kept is! Map<String, dynamic>) return null;
    final timestamp = kept['at'];
    if (timestamp is! int) return null;
    final at = timestamp;
    final age = _now() - at;
    return age >= 0 && age < scrapeCacheMs ? kept : null;
  }

  Future<void> _keep(String name, Map<String, dynamic> value) async {
    try {
      await services.writeJson(name, {'at': _now(), ...value}, atomic: true);
    } on HostError {
      // Over the data quota: this answer is still good, it is only not kept.
    }
  }

  /// A scrape search's threads as (title, id), from the cache when it is under a week old.
  Future<List<MapEntry<String, int>>> _scrapeSearch(String key, String query) async {
    final name = 'cache/search-$key.json';
    final kept = await _fresh(name);
    final threads = kept?['threads'];
    if (threads is List && threads.every((row) =>
        row is Map && row['id'] is int && (row['id'] as int) > 0 &&
        row['title'] is String && (row['title'] as String).trim().isNotEmpty)) {
      return [for (final t in threads.cast<Map>()) MapEntry(t['title'] as String, t['id'] as int)];
    }
    final found = [for (final t in await client.search(query, rows: 15)) MapEntry(t.title, t.id)];
    await _keep(name, {'threads': [for (final t in found) {'id': t.value, 'title': t.key}]});
    return found;
  }

  /// A thread's details for the scrape, from the cache when it is under a week old. A gone thread is not kept.
  Future<ThreadDetail?> _scrapeThread(int id) async {
    final name = 'cache/full-$id.json';
    final kept = await _fresh(name);
    final root = kept?['index'];
    if (root is Map) return ThreadDetail.parse(id, root.cast<String, dynamic>());
    final fresh = await client.fullJson(id);
    if (fresh == null) return null;
    final detail = ThreadDetail.parse(id, fresh);
    await _keep(name, {'index': fresh});
    return detail;
  }

  // ----------------------------------------------------------- settings (C)

  Future<bool?> _signInStatus() async {
    try {
      return await services.signedIn();
    } on HostError {
      return null;
    }
  }

  /// `ui.facets` `get`: the plugin's settings page (droidtop docs/plugin-api.md 1.10); no other target is declared.
  Future<Map<String, dynamic>> _facets(String target) async {
    if (target != settingsTarget) return {'facets': <Map<String, dynamic>>[]};
    bool? signedIn;
    var sessionDenied = false;
    try {
      signedIn = await services.signedIn();
    } on HostError catch (error) {
      sessionDenied = error.code == 'PERMISSION_DENIED';
    }
    Context? context;
    try {
      context = await _readWatchContext();
    } on HostError {
      // Keep settings visible so the person can retry or sign in.
    }
    return settingsFacets(
      signedIn: signedIn,
      sessionDenied: sessionDenied,
      watched: context?.active.length,
      syncedAt: context?.siteSyncedAt ?? 0,
      pending: context == null ? 0 : context.watched.values.where(context.needsWatchSync).length,
    );
  }

  /// The record page's watch switch, a job (droidtop docs/plugin-api.md 1.10, item.page `toggle`): the thread is
  /// watched or unwatched here at once, then the watch list is synced, which sends the change to F95zone.
  Future<String> setWatched(Map<String, dynamic> args) {
    _queuedSync = null;
    return _withWatchList(() => _setWatched(args));
  }

  Future<String> _setWatched(Map<String, dynamic> args) async {
    final id = _threadId(args['id']);
    if (id == null) throw HostError('INVALID_ARGS', 'Missing thread');
    final value = args['value'];
    if (value != true && value != false && value != 'true' && value != 'false') {
      throw HostError('INVALID_ARGS', 'Choose whether to watch this thread.');
    }
    final on = value == true || value == 'true';
    final context = await _readWatchContext();
    final now = context.nextWatchTimestamp(_now());
    final known = context.watched[id];
    final name = args['name'] is String ? (args['name'] as String).trim() : '';
    if (known == null) {
      context.watched[id] = WatchedThread(id: id, name: name, changedAt: now, watched: on);
    } else {
      if (known.name.trim().isEmpty && name.isNotEmpty) {
        known.name = name;
        known.fieldAt['name'] = now;
      }
      // The cached value can already match even if the actual site has changed.
      known
        ..watched = on
        ..changedAt = now
        ..fieldAt['watched'] = now;
    }
    await _saveAndPublishContext(context);
    try {
      await _syncWatched();
      return on ? 'Watching this thread on F95Zone.' : 'Stopped watching this thread on F95Zone.';
    } on HostError catch (error) {
      if (error.code == 'SIGN_IN_REQUIRED') {
        return on
            ? 'On your watch list here. Sign in to F95zone to send it there'
            : 'Off your watch list here. Sign in to F95zone to send it there';
      }
      return 'Watch-list change saved here. F95zone sync stopped: ${error.message}';
    } on FormatException {
      return 'Watch-list change saved here. F95zone sent an unreadable response. Try syncing again.';
    }
  }

  /// Keep local changes before publishing them to paired devices. Only record the new copy keys after publication.
  Future<void> _saveAndPublishContext(Context context) async {
    await services.writeJson(_contextFile, context.toJson(), atomic: true);
    try {
      await services.contextOpen(contextId, contextFields);
      await services.contextPublish(contextId, context.toCopy());
      final keys = context.active.map((w) => w.id).toSet();
      if (keys.length == context.copyKeys.length && keys.containsAll(context.copyKeys)) return;
      context.copyKeys = keys;
      await services.writeJson(_contextFile, context.toJson(), atomic: true);
    } on HostError {
      // Publication and its bookkeeping can be retried after the local watch change is saved.
    }
  }

  /// The `context.received` event: droidtop made a merged copy current; it is brought into the watch list here. A
  /// thread watched or unwatched by it is sent to F95zone at the next watch-list sync.
  Future<bool> takeReceived() {
    _queuedSync = null;
    return _withWatchList(_takeReceived);
  }

  Future<bool> _takeReceived() async {
    final copy = await services.contextCopy(contextId);
    final records = copy['records'];
    if (records is! Map || records.entries.any((entry) {
      final key = entry.key;
      final row = entry.value;
      if (key is! String || (int.tryParse(key) ?? 0) <= 0 || row is! Map) return true;
      return const ['name', 'version', 'installed', 'finished', 'notes'].any((field) {
        final value = row[field];
        return value != null && value is! String;
      });
    })) {
      throw HostError('FAILED', 'The paired device sent an unreadable watch list.');
    }
    final context = await _readWatchContext();
    final changed = context.takeCopy(records.cast<String, dynamic>(), context.nextWatchTimestamp(_now()));
    if (changed) await services.writeJson(_contextFile, context.toJson(), atomic: true);
    return changed;
  }

  /// Reads the watch list from F95zone, sends it what was changed here, and
  /// keeps the result as the plugin's context (docs/CONTEXT.md).
  Future<String> syncWatched() {
    final queued = _queuedSync;
    if (queued != null) return queued;
    late final Future<String> sync;
    sync = _withWatchList(_syncWatched).whenComplete(() {
      if (identical(_queuedSync, sync)) _queuedSync = null;
    });
    _queuedSync = sync;
    return sync;
  }

  Future<String> _syncWatched() async {
    try {
      return await _syncWatchedOnce();
    } on HostError catch (error) {
      if (error.code == 'SIGN_IN_STATUS_UNAVAILABLE') {
        await _setWatchSyncStatus('Could not check sign-in. Sync to try again.');
      } else if (error.code == 'PERMISSION_DENIED') {
        await _setWatchSyncStatus('Allow sign-in access in F95zone Permissions to sync your watch list.');
      } else if (error.code == 'BROWSER_CHECK_REQUIRED') {
        await _setWatchSyncStatus(error.message);
      } else if (error.code != 'SIGN_IN_REQUIRED') {
        await _setWatchSyncStatus('Watch-list sync stopped. Try syncing again.');
      }
      rethrow;
    } on FormatException {
      await _setWatchSyncStatus('Watch-list sync stopped. Try syncing again.');
      rethrow;
    }
  }

  Future<String> _syncWatchedOnce() async {
    final bool signedIn;
    try {
      signedIn = await services.signedIn();
    } on HostError catch (error) {
      if (error.code == 'PERMISSION_DENIED') {
        throw HostError('PERMISSION_DENIED', 'Allow sign-in access in F95zone Permissions to sync your watch list.');
      }
      throw HostError('SIGN_IN_STATUS_UNAVAILABLE', 'Droidtop couldn’t check your F95Zone sign-in. Check the account in F95Zone settings, then sync again.');
    }
    if (!signedIn) {
      await _setWatchSyncStatus('Sign in to sync your watch list');
      throw HostError('SIGN_IN_REQUIRED', 'Sign in to F95zone first');
    }
    final context = await _readWatchContext();
    final site = <int, String>{};
    String? csrf;
    for (var page = 1; page <= 50; page++) {
      final answer = await services.http('https://f95zone.to/watched/threads?page=$page', session: true);
      await _requireWatchPage(answer);
      final token = csrfToken(answer.body);
      if (token == null) throw HostError('FAILED', 'F95zone sent a page without its watch-list form. Try again later.');
      csrf ??= token;
      if (page == 1) {
        final name = accountName(answer.body);
        if (name != null) await services.setAccount(name);
      }
      final found = watchedThreads(answer.body);
      final hasNext = _hasNextWatchPage(answer.body);
      if (found.isEmpty && (page > 1 || hasNext || !_emptyWatchList.hasMatch(answer.body))) {
        throw HostError('FAILED', 'F95zone did not send the complete watch list. Try again later.');
      }
      if (found.keys.any(site.containsKey)) {
        throw HostError('FAILED', 'F95zone showed the same thread on more than one watch-list page. Try syncing again later.');
      }
      site.addAll(found);
      if (!hasNext) break;
      if (page == 50) {
        throw HostError('FAILED', 'F95zone did not send the complete watch list. Try again later.');
      }
    }
    final pending = context.pendingForSite(site);
    var sent = 0;
    try {
      for (final change in pending.entries) {
        if (csrf == null) throw HostError('SIGN_IN_REQUIRED', 'Sign in to F95zone again before syncing changes.');
        final answer = await services.http(
          'https://f95zone.to/threads/${change.key}/watch',
          method: 'POST',
          session: true,
          headers: {'Content-Type': 'application/x-www-form-urlencoded'},
          body: '_xfToken=${Uri.encodeQueryComponent(csrf)}&_xfResponseType=json&_xfWithData=1${change.value ? '' : '&stop=1'}',
        );
        await _requireWatchPage(answer);
        Object? result;
        try {
          result = jsonDecode(answer.body);
        } on FormatException {
          throw HostError('FAILED', 'F95zone did not confirm the watch-list change. Try again later.');
        }
        if (result is! Map || result['status'] != 'ok') {
          throw HostError('FAILED', 'F95zone did not confirm the watch-list change. Try again later.');
        }
        sent++;
        if (change.value) {
          site[change.key] = context.watched[change.key]?.name ?? '';
        } else {
          site.remove(change.key);
        }
      }
      context.mergeSite(site, context.nextWatchTimestamp(_now()));
      await _saveAndPublishContext(context);
    } on HostError catch (error) {
      if (sent == 0) rethrow;
      throw HostError(error.code, 'F95zone confirmed $sent watch-list changes before sync stopped. ${error.message}');
    }
    await _setWatchSyncStatus('${context.active.length} watched threads');
    return 'Watch list: ${context.active.length} threads${sent > 0 ? ', $sent changes sent to F95zone' : ''}';
  }

  Future<Context> _readWatchContext() async {
    final saved = await services.readJson(_contextFile, preserveOnError: true);
    if (saved == null) return Context();
    const message = 'Saved watch data could not be read. Try again later.';
    final watched = saved is Map ? saved['watched'] : null;
    if (watched is! List) throw HostError('FAILED', message);
    final ids = <int>{};
    for (final row in watched) {
      final id = row is Map ? row['id'] : null;
      if (id is! num || !id.isFinite || id <= 0 || id != id.toInt() || !ids.add(id.toInt())) {
        throw HostError('FAILED', message);
      }
    }
    try {
      return Context.fromJson(saved);
    } on TypeError {
      throw HostError('FAILED', message);
    }
  }

  // An incomplete snapshot must never turn missing pages into remote removals.
  Future<void> _requireWatchPage(HttpAnswer answer) async {
    if (checkPage(answer.body)) {
      throw HostError('BROWSER_CHECK_REQUIRED',
          'F95zone needs a browser check. Open F95zone in Droidtop’s browser, complete the check yourself, then sync again.');
    }
    if (_signedOutPage(answer)) {
      await _endSession();
      throw HostError('SIGN_IN_REQUIRED', 'Sign in to F95zone again before syncing the watch list.');
    }
    if (answer.status == 429) throw HostError('RATE_LIMITED', 'F95zone asked to slow down.');
    if (answer.status != 200) throw HostError('FAILED', httpError('F95zone', answer.status));
  }
}

// A guest marker on an error page does not prove the saved session has ended.
bool _signedOutPage(HttpAnswer answer) =>
    answer.status == 401 || (answer.status == 200 && guestPage(answer.body));

/// The signed-in member's name from a XenForo page's navigation, or null.
String? accountName(String html) {
  final raw = RegExp(r'class="p-navgroup-user-linkText"[^>]*>([^<]{1,64})<').firstMatch(html)?.group(1)?.trim();
  if (raw == null || raw.isEmpty) return null;
  return raw.replaceAll('&lt;', '<').replaceAll('&gt;', '>').replaceAll('&quot;', '"').replaceAll('&#039;', "'").replaceAll('&amp;', '&');
}

/// XenForo's CSRF token, which every form post carries (`data-csrf` on the page's root element).
String? csrfToken(String html) => RegExp(r'''data-csrf\s*=\s*["']([^"']+)["']''').firstMatch(html)?.group(1);

final _emptyWatchList = RegExp(r'>\s*You are not watching any threads[.]?\s*<', caseSensitive: false);

final _primaryWatchLink = RegExp(
    r'''<a(?=\s)([^>]*\sdata-tp-primary\s*=\s*(?:"on"|'on')[^>]*)>(.*?)</a>''',
    caseSensitive: false,
    dotAll: true,
);

/// The threads a watched-threads page lists: thread id -> title, from the
/// list's primary thread links (`data-tp-primary="on"`).
Map<int, String> watchedThreads(String html) {
  final out = <int, String>{};
  final forum = Uri.https('f95zone.to', '/');
  for (final m in _primaryWatchLink.allMatches(html)) {
    final href = RegExp(r'''\shref\s*=\s*(["'])(.*?)\1''', caseSensitive: false).firstMatch(m.group(1)!)?.group(2) ?? '';
    final link = Uri.tryParse(href.trim());
    final id = link == null ? null : F95Thread.parse(forum.resolveUri(link).toString());
    if (id == null) {
      throw HostError('FAILED', 'F95zone sent a watch-list entry the plugin could not read. Try syncing again later.');
    }
    final name = m.group(2)!.replaceAll(RegExp(r'<[^>]+>'), '').replaceAll('&amp;', '&').replaceAll(RegExp(r'\s+'), ' ').trim();
    final previous = out[id];
    if (previous != null && previous.isNotEmpty && name.isNotEmpty && previous != name) {
      throw HostError('FAILED', 'F95zone sent conflicting entries for one watched thread. Try syncing again later.');
    }
    if (previous == null || previous.isEmpty) out[id] = name;
  }
  return out;
}

bool _hasNextWatchPage(String html) {
  final linkClass = RegExp(r'''<a(?=\s)[^>]*\sclass\s*=\s*(["'])(.*?)\1''', caseSensitive: false, dotAll: true);
  if (linkClass.allMatches(html).any(
    (match) => match.group(2)!.split(RegExp(r'\s+')).contains('pageNav-jump--next'),
  )) {
    return true;
  }
  // A compact pager can expose the next page only as a link relation.
  final nextRelation = RegExp(r'''<(?:a|link)(?=\s)[^>]*\srel\s*=\s*(["'])(.*?)\1''',
      caseSensitive: false, dotAll: true);
  return nextRelation.allMatches(html).any(
    (match) => match.group(2)!.toLowerCase().split(RegExp(r'\s+')).contains('next'),
  );
}

// --------------------------------------------------------------- views

/// A page the plugin could not read, in plain words; what the parser said stays off the screen.
const String unreadablePage = 'F95zone sent a page this plugin could not read.';

/// The error codes droidtop draws in its own words (docs/plugin-api.md 1.11, point 4), passed through as they are.
const Set<String> sharedCodes = {'PERMISSION_DENIED', 'SIGN_IN_REQUIRED', 'BROWSER_CHECK_REQUIRED', 'RATE_LIMITED', 'NOT_FOUND'};

Map<String, dynamic> _view(String title, List<Map<String, dynamic>> items, {String? subtitle}) => {
      'view': 1,
      'title': title,
      'subtitle': ?subtitle,
      'sections': [
        {'id': 'main', 'items': items},
      ],
    };

/// What a download needs from a person F95zone does not know as a member: download links are for members only.
const signInForLinks = 'Sign in to F95zone to get download links';
const browserCheckForDownloads = 'Open the thread in Droidtop’s browser and complete the browser check before downloading.';
const rateLimitedForDownloads = 'F95Zone asked to slow down. Try downloading again later.';

/// A download choice identifies its section, label and selector as well as its position.
String mirrorLink(int index, Mirror mirror) =>
    '$index:${jsonEncode([mirror.section, mirror.label, mirror.selector, mirror.hasSectionHeading])}';

// Droidtop drops record link tokens longer than this in its download contract.
const _maxMirrorLinkLength = 2048;

int? _mirrorIndex(String link) {
  if (link.length > _maxMirrorLinkLength) return null;
  final colon = link.indexOf(':');
  if (colon <= 0 || colon == link.length - 1) return null;
  final index = int.tryParse(link.substring(0, colon));
  return index != null && index >= 0 ? index : null;
}

/// The mirror a record page's [link] names, if the thread still lists it at that place under that label.
int? mirrorFor(ThreadDetail detail, String link) {
  final index = _mirrorIndex(link);
  if (index == null) return null;
  // The thread may have inserted or reordered mirrors since the picker opened.
  // Use the original slot only to compare the token. Reject ambiguous matches
  // even when one of the duplicates still occupies the original slot.
  int? current;
  for (var slot = 0; slot < detail.mirrors.length; slot++) {
    final mirror = detail.mirrors[slot];
    // Older structured tokens used the display heading for unheaded groups.
    // If such a token could name either group, keep the ambiguity check.
    final oldToken = '$index:${jsonEncode([mirror.section, mirror.label, mirror.selector])}' == link;
    if (mirrorLink(index, mirror) != link && !oldToken) continue;
    if (current != null) return null;
    current = slot;
  }
  if (current != null) return current;

  // Older cached pages used just the slot and label. Keep that choice only if the label still
  // identifies one mirror on the whole thread and it has not moved.
  if (index >= detail.mirrors.length) return null;
  final legacyLabel = link.substring(link.indexOf(':') + 1);
  if (detail.mirrors[index].label != legacyLabel) return null;
  return detail.mirrors.where((mirror) => mirror.label == legacyLabel).length == 1 ? index : null;
}

/// Each mirror's https address on the thread page [html], by the mirror's place; a mirror the page has no link for is
/// left out.
Map<int, String> mirrorAddresses(ThreadDetail detail, String html) {
  final resolver = MirrorResolver(html);
  final sections = _mirrorSectionHeadings(detail);
  return {
    for (var i = 0; i < detail.mirrors.length; i++)
      if (_mirrorAddress(resolver, detail.mirrors[i], sections) case final String url) i: url,
  };
}

/// Find the selected mirror, or another mirror in the same named download section.
({Mirror mirror, String url})? mirrorForDownload(ThreadDetail detail, String html, int index, {String? skipUrl}) {
  final selected = detail.mirrors[index];
  final resolver = MirrorResolver(html);
  final sections = _mirrorSectionHeadings(detail);
  final selectedUrl = _mirrorAddress(resolver, selected, sections);
  if (selectedUrl != null && selectedUrl != skipUrl) return (mirror: selected, url: selectedUrl);
  if (!selected.hasSectionHeading) return null;

  for (final mirror in detail.mirrors) {
    if (identical(mirror, selected) || !mirror.hasSectionHeading ||
        mirror.section != selected.section || mirror.groupIndex != selected.groupIndex) continue;
    final url = _mirrorAddress(resolver, mirror, sections);
    if (url != null && url != skipUrl) return (mirror: mirror, url: url);
  }
  return null;
}

Set<String> _mirrorSectionHeadings(ThreadDetail detail) => {
  for (final mirror in detail.mirrors)
    if (mirror.hasSectionHeading) mirror.section,
};

String _mirrorSectionLabel(Set<String> headings, Mirror mirror) {
  if (!mirror.hasSectionHeading && headings.contains(mirror.section)) {
    return 'Unlabeled downloads';
  }
  return mirror.section;
}

String? _mirrorAddress(MirrorResolver resolver, Mirror mirror, Set<String> sections) {
  final address = resolver.resolve(
    mirror.selector, label: mirror.label,
    section: mirror.hasSectionHeading ? mirror.section : '', otherSections: sections,
  );
  if (address == null || address.length > 2048) return null;
  final uri = Uri.tryParse(address);
  return uri != null && uri.scheme == 'https' && uri.host.isNotEmpty && uri.userInfo.isEmpty ? address : null;
}

/// The `metadata` bundle's status for each of F95Checker's words ([statuses]).
const Map<String, String> metadataStatus = {
  'In development': 'ongoing',
  'Completed': 'completed',
  'On hold': 'onhold',
  'Abandoned': 'abandoned',
};

/// The thread as one item of droidtop's item page (droidtop docs/plugin-api.md 1.10, contract 3): its metadata,
/// description, cover, mirrors and thread link as bundles, kept by droidtop for a day.
Map<String, dynamic> itemPageOf(
  ThreadDetail d, {
  Map<int, String> addresses = const {},
  List<Map<String, dynamic>>? parsedDownloads,
  String? downloadStatus,
  bool? watched,
  bool watchPending = false,
  bool watchUnavailable = false,
}) {
  final headings = _mirrorSectionHeadings(d);
  return {
      'source': 'f95zone',
      'id': '${d.id}',
      'ttl': 86400,
      'facets': [
        {
          'id': 'meta',
          'kind': 'metadata',
          'v': 1,
          'title': d.displayName,
          'version': ?d.version,
          'developer': ?d.developer,
          'engine': ?d.engine,
          'status': ?metadataStatus[d.status],
          if (d.score != null && d.score! > 0) 'rating': (d.score! / 5).clamp(0.0, 1.0),
          'votes': ?d.votes,
          if (d.tags.isNotEmpty) 'tags': d.tags,
          if (d.lastUpdated != null && d.lastUpdated! > 0) 'updated': d.lastUpdated! * 1000,
        },
        if (d.description != null || d.changelog != null)
          {'id': 'about', 'kind': 'description', 'v': 1, 'overview': ?d.description, 'changelog': ?d.changelog},
        if (d.image case final String image when image.startsWith('https://'))
          {'id': 'cover', 'kind': 'image', 'v': 1, 'role': 'cover', 'url': image, 'alt': d.displayName},
        if (downloadStatus != null)
          {'id': 'dl-status', 'kind': 'info', 'v': 1, 'label': 'Downloads', 'sub': downloadStatus},
        if (d.mirrors.isNotEmpty || parsedDownloads != null)
          {
            'id': 'dl',
            'kind': 'download',
            'v': 1,
            'entries': parsedDownloads ?? [
              for (var i = 0; i < d.mirrors.length; i++)
                if (mirrorLink(i, d.mirrors[i]) case final link
                    when link.length <= _maxMirrorLinkLength || addresses.containsKey(i))
                  {
                  'section': _mirrorSectionLabel(headings, d.mirrors[i]),
                  'host': d.mirrors[i].label,
                  'label': d.mirrors[i].label,
                  if (link.length <= _maxMirrorLinkLength) 'link': link,
                  if (addresses[i] case final String url) ...{'url': url, 'kind': 'page'},
                  if (systemsOf(d.mirrors[i].section) case final systems when systems.isNotEmpty) 'systems': systems,
                },
            ],
          },
        {
          'id': 'links',
          'kind': 'links',
          'v': 1,
          'entries': [
            {'kind': 'source', 'label': 'F95zone thread', 'url': d.url},
          ],
        },
        if (watchUnavailable)
          {
            'id': 'watch',
            'kind': 'info',
            'v': 1,
            'label': 'Watch list',
            'sub': 'Could not read the saved watch list. Try reopening the game page.',
          }
        else if (watched != null)
          {
            'id': 'watch',
            'kind': 'toggle',
            'v': 1,
            'label': 'On my watch list',
            'sub': watchPending ? 'Saved here, waiting to sync with F95zone' : 'Your F95zone watch list',
            'value': watched,
            'call': {
              'op': 'setWatched',
              'kind': 'job',
              'args': {'id': '${d.id}', 'name': d.name},
            },
          },
      ],
  };
}

/// `library.sources` `form`: one search field.
Map<String, dynamic> searchForm() => _view('Search F95zone', [
      {'type': 'text', 'id': 'query', 'title': 'Search', 'value': ''},
    ]);

/// One `library.sources` `search` result; `ref` is only the thread id.
/// The platforms `featured` lists for: any (none named), and the PC ones F95zone's games are for.
const featuredPlatforms = {'', 'pc', 'windows', 'linux'};

/// A result of `search` or `featured`. Its banner is its box art (contract 3 facets, droidtop docs/plugin-api.md 1.8),
/// first among its facets.
Map<String, dynamic> searchResult(ThreadSummary t) => {
      'id': '${t.id}',
      'title': t.title,
      'subtitle': t.creator,
      'columns': [?t.version],
      'ref': {'id': '${t.id}'},
      if (t.cover != null)
        'facets': [
          {'id': 'cover', 'kind': 'image', 'v': 1, 'role': 'cover', 'url': t.cover, 'alt': t.title},
        ],
    };

/// `library.sources` `detail`: what the thread is, a picker over its
/// mirrors, and the one Download job.
Map<String, dynamic> detailView(ThreadDetail d, {required bool? signedIn}) {
  final headings = _mirrorSectionHeadings(d);
  final options = [
    for (var i = 0; i < d.mirrors.length; i++)
      if (mirrorLink(i, d.mirrors[i]) case final link when link.length <= _maxMirrorLinkLength)
        {'value': link, 'label': '${_mirrorSectionLabel(headings, d.mirrors[i])} · ${d.mirrors[i].label}'},
  ];
  return _view(d.displayName, [
    if (d.version != null) {'type': 'info', 'id': 'version', 'title': 'Version', 'value': d.version},
    if (d.developer != null) {'type': 'info', 'id': 'developer', 'title': 'Developer', 'value': d.developer},
    if (d.engine != null) {'type': 'info', 'id': 'engine', 'title': 'Engine', 'value': d.engine},
    if (d.status != null) {'type': 'info', 'id': 'status', 'title': 'Status', 'value': d.status},
    if (d.description != null)
      {'type': 'info', 'id': 'about', 'title': 'About', 'subtitle': d.description!.length > 600 ? '${d.description!.substring(0, 600)}…' : d.description},
    if (signedIn != true)
      {
        'type': 'info',
        'id': 'signin',
        'title': signedIn == null ? 'Could not check sign-in' : 'Sign in to download',
        'subtitle': signedIn == null
            ? 'Open this result again to retry, or sign in to F95Zone.'
            : 'F95zone shows download links to members.',
      },
    if (signedIn != true)
      {
        'type': 'button',
        'id': 'signin-button',
        'title': 'Sign in to F95zone',
        'action': {'kind': 'job', 'op': 'signIn', 'title': 'Sign in to F95zone'},
      }
    else if (options.isEmpty)
      {
        'type': 'info',
        'id': 'none',
        'title': 'No download links available here',
        'subtitle': d.mirrors.isEmpty
            ? 'Open the thread to see the links it lists.'
            : 'These links are too long for the download picker. Open the thread to choose a mirror.',
      }
    else ...[
      {'type': 'choice', 'id': 'mirror', 'title': 'Download from', 'options': options, 'value': options.first['value']},
      {
        'type': 'button',
        'id': 'acquire',
        'title': 'Download',
        'action': {
          'kind': 'job',
          'op': 'acquire',
          'title': 'Download ${d.displayName}',
          'args': {
            'ref': {'id': '${d.id}'},
          },
        },
      },
    ],
    if (signedIn == true)
      {
        'type': 'button',
        'id': 'open-thread',
        'title': 'Open thread',
        'action': {
          'kind': 'job',
          'op': 'acquire',
          'title': 'Open F95Zone thread',
          'args': {
            'ref': {'id': '${d.id}'},
            'openThread': true,
            'engine': ?d.engineId,
          },
        },
      },
  ]);
}

/// The settings page's target (droidtop docs/plugin-api.md 1.10).
const String settingsTarget = 'settings.page';

/// `ui.facets` on the settings page: the watch list. The F95zone account is droidtop's own account row on this
/// plugin's page (droidtop docs/SPEC.md 12a, "A plugin's site account"), so no facet signs in, names the account or
/// signs out.
Map<String, dynamic> settingsFacets({
  required bool? signedIn,
  required int? watched,
  required int syncedAt,
  bool sessionDenied = false,
  int pending = 0,
}) => {
      'facets': [
        if (!sessionDenied && signedIn != false)
          {
            'id': 'sync',
            'kind': 'action',
            'v': 1,
            'targets': [settingsTarget],
            'label': 'Sync the watch list now',
            'sub': signedIn == null
                ? 'Could not check sign-in. Sync to try again.'
                : watched == null
                ? 'Could not read the saved watch list.'
                : pending > 0
                ? '$watched watched threads, $pending waiting to sync'
                : '$watched watched threads${syncedAt > 0 ? '' : ', never synced'}',
            'call': {'op': 'syncWatched', 'kind': 'job'},
          }
        else
          {
            'id': 'watched',
            'kind': 'info',
            'v': 1,
            'targets': [settingsTarget],
            'label': 'Watch list',
            if (watched != null) 'value': '$watched threads',
            'sub': sessionDenied
                ? 'Allow sign-in access in F95zone Permissions to sync the watch list.'
                : watched == null
                ? 'Could not read the saved watch list.'
                : pending > 0
                ? '$pending waiting to sync. Sign in to F95Zone to send them.'
                : 'Sign in to F95Zone on this plugin page to sync.',
          },
      ],
    };

Object? _field(Object? value, String key) => value is Map ? value[key] : null;

int? _threadId(Object? value) {
  final id = int.tryParse('$value', radix: 10);
  return id != null && id > 0 ? id : null;
}
