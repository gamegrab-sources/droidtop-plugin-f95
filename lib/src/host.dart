import 'dart:convert';
import 'dart:math';

import 'package:flutter/services.dart';

/// A contract 2 reply (droidtop docs/plugin-api.md 1.3): `{ok, data}` or
/// `{ok: false, error: {code, message}}`, with droidtop's closed set of codes.
class Reply {
  static Map<String, dynamic> ok([Map<String, dynamic> data = const {}]) => {'ok': true, 'data': data};

  static Map<String, dynamic> error(String code, String message) => {
        'ok': false,
        'error': {'code': code, 'message': message},
      };
}

/// What the plugin asks of droidtop: a host call through the broker
/// (`net.http`, `web.session`, `data`, `notify`). An interface so the
/// plugin's logic is tested without an engine.
abstract class Host {
  /// Calls [api]@[version] [op] with [args]; the reply envelope as droidtop sent it.
  Future<Map<String, dynamic>> call(String api, int version, String op, Map<String, dynamic> args);
}

/// The real host: the `hostCall` method on the plugin's own channel.
class ChannelHost implements Host {
  ChannelHost(this._channel);
  final MethodChannel _channel;

  @override
  Future<Map<String, dynamic>> call(String api, int version, String op, Map<String, dynamic> args) async {
    final raw = await _channel.invokeMethod<String>(
      'hostCall',
      jsonEncode({'api': api, 'version': version, 'op': op, 'args': args}),
    );
    if (raw == null) return Reply.error('FAILED', 'the host returned nothing');
    return jsonDecode(raw) as Map<String, dynamic>;
  }
}

/// A host call droidtop refused or that failed.
class HostError implements Exception {
  HostError(this.code, this.message);
  final String code;
  final String message;

  @override
  String toString() => message;
}

/// An HTTP answer through droidtop's broker.
class HttpAnswer {
  HttpAnswer(this.status, this.url, this.body);
  final int status;
  final String url;
  final String body;
}

/// The host calls the plugin uses, as plain Dart. It runs contained
/// (docs/plugin-api.md 5.3): no sockets and no files of its own, so every
/// request goes through `net.http` or `web.session fetch` and every byte it
/// keeps through the `data` API.
class Services {
  Services(this.host);
  final Host host;

  Future<Map<String, dynamic>> _data(String api, String op, Map<String, dynamic> args) async {
    final reply = await host.call(api, 1, op, args);
    if (reply['ok'] != true) {
      final error = (reply['error'] as Map?) ?? const {};
      throw HostError(error['code']?.toString() ?? 'FAILED', error['message']?.toString() ?? '$api $op failed');
    }
    return ((reply['data'] as Map?) ?? const {}).cast<String, dynamic>();
  }

  /// Use Droidtop's shared parser when the complete starter post fits the broker call.
  Future<({List<Map<String, dynamic>>? entries, String? message})> parseThreadDownloads(String post) async {
    if (post.isEmpty || post.length > 48 * 1024) return (entries: null, message: null);
    try {
      final reply = await _data('sources', 'parse_thread', {'html': post});
      final entries = reply['entries'];
      if (entries is List && entries.isNotEmpty && entries.every((entry) => entry is Map<String, dynamic>)) {
        return (entries: entries.cast<Map<String, dynamic>>(), message: null);
      }
      final message = reply['message'];
      return (entries: null, message: message is String && message.trim().isNotEmpty ? message.trim() : null);
    } on HostError {
      return (entries: null, message: null);
    }
  }

  /// One GET (or [method]) request; [session] sends it with the person's
  /// F95zone session, which droidtop adds itself (`web.session fetch`).
  Future<HttpAnswer> http(String url,
      {String method = 'GET', Map<String, String>? headers, String? body, bool session = false, int timeoutMs = 30000}) async {
    final data = await _data(session ? 'web.session' : 'net', session ? 'fetch' : 'request', {
      'url': url,
      'method': method,
      'headers': ?headers,
      'body': ?body,
      'as': 'text',
      'timeoutMs': timeoutMs,
    });
    return HttpAnswer((data['status'] as num?)?.toInt() ?? 0, data['url']?.toString() ?? url, data['body']?.toString() ?? '');
  }

  /// Declares the plugin's context to droidtop (droidtop docs/plugin-api.md 3 F8, `context.open`): its fields, each
  /// with a direction and a rule for a conflict, and which way whole records travel.
  Future<void> contextOpen(String context, List<Map<String, String>> fields, {String presence = 'both'}) async {
    await _data('context', 'open', {'context': context, 'fields': fields, 'presence': presence});
  }

  /// Publishes the context's whole copy (`context.publish`, protocol 2): droidtop makes it current in one step and
  /// syncs it with the paired computers.
  Future<Map<String, dynamic>> contextPublish(String context, Map<String, dynamic> records) =>
      _data('context', 'publish', {'context': context, 'records': records});

  /// The context's current copy (`context.copy`): `{generation, records}`.
  Future<Map<String, dynamic>> contextCopy(String context) => _data('context', 'copy', {'context': context});

  /// The plugin's own file [name] as JSON, or null when there is none.
  Future<Object?> readJson(String name, {bool preserveOnError = false}) async {
    final bytes = <int>[];
    int? expectedSize;
    try {
      while (true) {
        final data = await _data('data', 'read', {'name': name, 'offset': bytes.length, 'length': _chunk, 'as': 'base64'});
        final chunk = base64Decode(data['base64']?.toString() ?? '');
        final eof = data['eof'] == true;
        if (preserveOnError) {
          final size = data['size'];
          final end = bytes.length + chunk.length;
          if (size is! int || (expectedSize != null && size != expectedSize) ||
              end > size || eof != (end == size)) {
            throw const FormatException('Inconsistent data size');
          }
          expectedSize = size;
        }
        bytes.addAll(chunk);
        if (eof) break;
        if (chunk.isEmpty) throw const FormatException('Incomplete data');
      }
      if (bytes.isEmpty && !preserveOnError) return null;
      final value = jsonDecode(utf8.decode(bytes));
      if (value == null && preserveOnError) throw const FormatException('Missing data');
      return value;
    } on HostError catch (error) {
      if (preserveOnError && (error.code != 'NOT_FOUND' || bytes.isNotEmpty)) rethrow;
      return null;
    } on FormatException {
      if (preserveOnError) throw HostError('FAILED', 'Saved watch data could not be read. Try again later.');
      return null;
    }
  }

  /// Writes [value] as JSON to the plugin's own file [name], in chunks the data API takes.
  Future<void> writeJson(String name, Object? value, {bool atomic = false}) async {
    final destination = atomic ? '$name.${Random.secure().nextInt(1 << 32)}.pending' : name;
    final bytes = utf8.encode(jsonEncode(value));
    try {
      var offset = 0;
      while (offset < bytes.length) {
        final end = (offset + _chunk) < bytes.length ? offset + _chunk : bytes.length;
        final written = await _data('data', 'write', {
          'name': destination,
          'base64': base64Encode(bytes.sublist(offset, end)),
          'append': offset != 0,
        });
        if (atomic && written['size'] != end) {
          throw HostError('FAILED', 'Droidtop did not confirm the full data write.');
        }
        offset = end;
      }
      if (atomic) {
        final result = await _data('data', 'move', {'from': destination, 'to': name});
        if (result['moved'] != true) {
          throw HostError('FAILED', 'Could not save the plugin data. The previous copy was kept.');
        }
      }
    } on HostError {
      if (atomic) {
        try {
          await _data('data', 'delete', {'name': destination});
        } on HostError {
          // Cleanup is best effort; the destination has not changed.
        }
      }
      rethrow;
    }
  }

  Future<void> notify(String title, String text) async {
    try {
      await _data('notify', 'post', {'title': title, 'text': text});
    } on HostError {
      // A notification the person turned off, or the hourly limit: the update is still on the game's page.
    }
  }

  Future<bool> signedIn() async => (await _data('web.session', 'get_status', {}))['signedIn'] == true;

  Future<bool> signIn(String url, {String? doneCookie}) async =>
      (await _data('web.session', 'sign_in', {'url': url, 'doneCookie': ?doneCookie}))['signedIn'] == true;

  Future<void> signOut() => _data('web.session', 'clear', {});

  /// Tells droidtop the signed-in account's name, for its account row. An older droidtop has no such op: ignored.
  Future<void> setAccount(String name) async {
    try {
      await _data('web.session', 'set_account', {'name': name});
    } on HostError {
      // Not this droidtop's op yet, or no one is signed in any more.
    }
  }

  /// Pushes the text a declared settings row shows (`settings.set_text`, docs/plugin-api.md 1.10, "Declared settings").
  /// An older droidtop has no such op: ignored.
  Future<void> setSettingText(String id, {String? value, String? sub}) async {
    try {
      await _data('settings', 'set_text', {'id': id, 'value': ?value, 'sub': ?sub});
    } on HostError {
      // Not this droidtop's op yet: the row shows its declared label alone.
    }
  }

  /// Opens [url] with the account session and preserves the host's captured files in order.
  Future<({List<Map<String, dynamic>> downloads, bool expired})> openInSession(String url, {int max = 1}) async {
    final data = await _data('web.session', 'open_in_session', {'url': url, if (max > 1) 'max': max});
    final expired = data['expired'] == true;
    if (data['captured'] != true) return (downloads: [], expired: expired);
    final files = data['downloads'] ?? [data['download']];
    if (files is! List || files.isEmpty || files.length > max || !files.every(_isCapturedDownload)) {
      throw HostError('FAILED', 'Droidtop returned an incomplete download selection. Open the page and select the files again.');
    }
    return (downloads: files.cast<Map<String, dynamic>>(), expired: expired);
  }

  static bool _isCapturedDownload(Object? item) {
    if (item is! Map<String, dynamic>) return false;
    final url = item['url'];
    final fileName = item['fileName'];
    final session = item['session'];
    return url is String && url.isNotEmpty &&
        fileName is String && fileName.trim().isNotEmpty &&
        session is String && session.trim().isNotEmpty;
  }

  // data.read answers in base64 inside a JSON string, which crosses droidtop's broker as UTF-16: 120 KiB came back
  // as 320 KB binder replies (logcat, BlueStacks, 2026-10-14). 48 KiB keeps a reply near 128 KB.
  static const int _chunk = 48 * 1024;
}
