import 'dart:convert';

import 'host.dart';

/// One thread as F95zone's Latest Updates feed lists it.
class ThreadSummary {
  ThreadSummary({required this.id, required this.title, required this.creator, this.version, this.cover});

  final int id;
  final String title;
  final String creator;
  final String? version;
  final String? cover;

  static ThreadSummary? fromFeed(Map<String, dynamic> item) {
    final rawId = item['thread_id'];
    final id = rawId is int ? rawId : int.tryParse(rawId?.toString() ?? '');
    if (id == null || id <= 0) return null;
    return ThreadSummary(
      id: id,
      title: item['title']?.toString() ?? '',
      creator: item['creator']?.toString() ?? '',
      version: _blankToNull(item['version']?.toString()),
      cover: _httpOrNull(item['cover']?.toString()),
    );
  }
}

/// A download mirror as F95Checker's index gives it: a label and an XPath
/// selector for the link on the thread page (`//a[starts-with(@href,'...')][n]`).
class Mirror {
  Mirror(this.section, this.label, this.selector, {this.hasSectionHeading = true, this.groupIndex});
  final String section;
  final bool hasSectionHeading;
  final int? groupIndex;
  final String label;
  final String selector;
}

/// What F95Checker's index says about one thread (api.f95checker.dev/full).
class ThreadDetail {
  ThreadDetail({
    required this.id,
    required this.name,
    this.version,
    this.developer,
    this.engine,
    this.status,
    this.description,
    this.changelog,
    this.score,
    this.image,
    this.mirrors = const [],
    this.lastUpdated,
    this.engineId,
    this.tags = const [],
    this.votes,
  });

  final int id;
  final String? name;
  String get displayName => name ?? 'F95zone thread $id (name unavailable)';
  final String? version;
  final String? developer;
  final String? engine;
  final String? status;
  final String? description;
  final String? changelog;
  final double? score;
  final String? image;
  final List<Mirror> mirrors;
  final int? lastUpdated;

  /// The engines-database id for [engine], when it names one engine.
  final String? engineId;

  /// The thread's tags by name (F95Checker's numbers, [tags] below); a number it does not know is left out.
  final List<String> tags;

  /// How many people rated it, beside [score].
  final int? votes;

  static ThreadDetail parse(int id, Map<String, dynamic> root) {
    final mirrors = <Mirror>[];
    final groups = decodeList(root['downloads']);
    for (var groupIndex = 0; groupIndex < groups.length; groupIndex++) {
      final section = groups[groupIndex];
      if (section is! List || section.isEmpty) continue;
      final heading = _blankToNull(section.first?.toString());
      final name = heading ?? 'Downloads';
      final links = section.length > 1 && section[1] is List ? section[1] as List : const [];
      for (final link in links) {
        if (link is List && link.length >= 2) {
          mirrors.add(Mirror(
            name, link[0]?.toString() ?? 'Download', link[1]?.toString() ?? '',
            hasSectionHeading: heading != null,
            groupIndex: groupIndex,
          ));
        }
      }
    }
    final type = int.tryParse(root['type']?.toString() ?? '');
    return ThreadDetail(
      id: id,
      name: _blankToNull(root['name']?.toString()),
      version: versionOrNull(root['version']?.toString()),
      developer: _blankToNull(root['developer']?.toString()),
      engine: type == null ? null : engines[type],
      status: statuses[root['status']?.toString()],
      description: _blankToNull(root['description']?.toString()),
      changelog: _blankToNull(root['changelog']?.toString()),
      score: double.tryParse(root['score']?.toString() ?? ''),
      image: _httpOrNull(root['image_url']?.toString()),
      mirrors: mirrors,
      lastUpdated: int.tryParse(root['last_updated']?.toString() ?? ''),
      engineId: type == null ? null : engineIds[type],
      tags: [
        for (final tag in decodeList(root['tags']))
          if (tagNames[int.tryParse('$tag')] case final String name) name,
      ],
      votes: int.tryParse(root['votes']?.toString() ?? ''),
    );
  }

  String get url => threadUrl(id);
}

/// F95Checker's own `Type` enum (common/structs.py), the engine or kind of a thread.
const Map<int, String> engines = {
  2: 'ADRIFT',
  4: 'Flash',
  31: 'Godot',
  5: 'HTML',
  6: 'Java',
  9: 'Others',
  10: 'QSP',
  11: 'RAGS',
  14: "Ren'Py",
  13: 'RPG Maker',
  16: 'TADS',
  19: 'Unity',
  20: 'Unreal Engine',
  21: 'WebGL',
  22: 'Wolf RPG',
  25: 'GIF',
  29: 'Video',
  30: 'CG',
  24: 'Comics',
  26: 'Manga',
  27: 'Pinup',
  3: 'Cheat Mod',
  8: 'Mod',
  12: 'README',
  15: 'Request',
  17: 'Tool',
  18: 'Tutorial',
  1: 'Misc',
};

/// droidtop's engines-database ids for the F95Checker types that name one
/// engine (droidtop `EngineRegistryParser.ENGINE_IDS`); the acquire reply's
/// engine hint. RPGM is left out on purpose: it is several engines (MV, MZ,
/// VX Ace, ...), which droidtop tells apart from the files.
const Map<int, String> engineIds = {14: 'renpy', 5: 'html', 31: 'godot', 19: 'unity', 20: 'unreal'};

/// F95Checker's `Status` as the index sends it.
/// A site's HTTP failure in plain words, for the line droidtop shows under the source.
String httpError(String site, int status) {
  if (status == 401 || status == 403) return '$site refused the request. Try again later.';
  if (status == 404 || status == 410) return '$site no longer has that page.';
  if (status == 429) return '$site asks to slow down. Try again in a minute.';
  if (status >= 500 || status == 0) return '$site is not answering right now. Try again later.';
  return '$site sent an error ($status). Try again later.';
}

const Map<String, String> statuses = {'1': 'In development', '2': 'Completed', '3': 'On hold', '4': 'Abandoned'};

/// F95Checker's own `Tag` enum (common/structs.py): the index answers a thread's tags by these numbers.
const Map<int, String> tagNames = {
  1: '2d game',
  2: '2dcg',
  3: '3d game',
  4: '3dcg',
  5: 'adventure',
  6: 'ahegao',
  140: 'ai cg',
  7: 'anal sex',
  8: 'animated',
  9: 'asset-addon',
  10: 'asset-ai-shoujo',
  11: 'asset-animal',
  12: 'asset-animation',
  13: 'asset-audio',
  14: 'asset-bundle',
  15: 'asset-character',
  16: 'asset-clothing',
  151: 'asset-daz-gen1',
  141: 'asset-daz-gen2',
  142: 'asset-daz-gen3',
  143: 'asset-daz-gen8',
  144: 'asset-daz-gen81',
  145: 'asset-daz-gen9',
  152: 'asset-daz-m4',
  153: 'asset-daz-v4',
  17: 'asset-environment',
  18: 'asset-expression',
  146: 'asset-female',
  19: 'asset-hair',
  20: 'asset-hdri',
  21: 'asset-honey-select',
  22: 'asset-honey-select2',
  23: 'asset-koikatu',
  24: 'asset-light',
  147: 'asset-male',
  25: 'asset-morph',
  148: 'asset-nonbinary',
  150: 'asset-playhome',
  26: 'asset-plugin',
  27: 'asset-pose',
  28: 'asset-prop',
  149: 'asset-scene',
  29: 'asset-script',
  30: 'asset-shader',
  31: 'asset-texture',
  32: 'asset-utility',
  33: 'asset-vehicle',
  34: 'bdsm',
  35: 'bestiality',
  36: 'big ass',
  37: 'big tits',
  38: 'blackmail',
  39: 'bukkake',
  40: 'censored',
  41: 'character creation',
  42: 'cheating',
  43: 'combat',
  44: 'corruption',
  45: 'cosplay',
  46: 'creampie',
  47: 'dating sim',
  48: 'dilf',
  49: 'drugs',
  50: 'dystopian setting',
  51: 'exhibitionism',
  52: 'fantasy',
  54: 'female protagonist',
  53: 'female domination',
  55: 'footjob',
  56: 'furry',
  57: 'futa/trans',
  58: 'futa/trans protagonist',
  59: 'gay',
  60: 'graphic violence',
  61: 'groping',
  62: 'group sex',
  63: 'handjob',
  64: 'harem',
  65: 'horror',
  66: 'humiliation',
  67: 'humor',
  68: 'incest',
  69: 'internal view',
  70: 'interracial',
  71: 'japanese game',
  72: 'kinetic novel',
  73: 'lactation',
  74: 'lesbian',
  75: 'loli',
  77: 'male protagonist',
  76: 'male domination',
  78: 'management',
  79: 'masturbation',
  80: 'milf',
  81: 'mind control',
  82: 'mobile game',
  83: 'monster',
  84: 'monster girl',
  85: 'multiple endings',
  86: 'multiple penetration',
  87: 'multiple protagonist',
  88: 'necrophilia',
  89: 'no sexual content',
  90: 'netorare',
  91: 'oral sex',
  92: 'paranormal',
  93: 'parody',
  94: 'platformer',
  95: 'point & click',
  96: 'possession',
  97: 'pov',
  98: 'pregnancy',
  99: 'prostitution',
  100: 'puzzle',
  101: 'rape',
  102: 'real porn',
  103: 'religion',
  104: 'romance',
  105: 'rpg',
  106: 'sandbox',
  107: 'scat',
  108: 'school setting',
  109: 'sci-fi',
  110: 'sex toys',
  111: 'sexual harassment',
  112: 'shooter',
  113: 'shota',
  114: 'side-scroller',
  115: 'simulator',
  116: 'sissification',
  117: 'slave',
  118: 'sleep sex',
  119: 'spanking',
  120: 'strategy',
  121: 'stripping',
  122: 'superpowers',
  123: 'swinging',
  124: 'teasing',
  125: 'tentacles',
  126: 'text based',
  127: 'titfuck',
  128: 'trainer',
  129: 'transformation',
  130: 'trap',
  131: 'turn based combat',
  132: 'twins',
  133: 'urination',
  134: 'vaginal sex',
  135: 'virgin',
  136: 'virtual reality',
  137: 'voiced',
  138: 'vore',
  139: 'voyeurism',
};

String threadUrl(int id) => 'https://f95zone.to/threads/$id/';

String? _blankToNull(String? value) => (value == null || value.trim().isEmpty) ? null : value.trim();

String? _httpOrNull(String? value) => (value != null && value.startsWith('https://')) ? value : null;

/// A version as a thread writes it, or null for none (blank, F95Checker's `N/A`).
String? versionOrNull(String? value) {
  final v = _blankToNull(value);
  return (v == null || v.toUpperCase() == 'N/A') ? null : v;
}

/// The index stores some lists as JSON text inside the JSON.
List<dynamic> decodeList(Object? value) {
  if (value is List) return value;
  if (value is String && value.isNotEmpty) {
    try {
      final decoded = jsonDecode(value);
      return decoded is List ? decoded : const [];
    } on FormatException {
      return const [];
    }
  }
  return const [];
}

const _stopWords = {
  'a', 'is', 'the', 'an', 'and', 'are', 'as', 'at', 'be', 'but', 'by', 'for', 'if', 'in', 'into', 'it', 'no', 'not',
  'of', 'on', 'or', 'such', 'that', 'their', 'then', 'there', 'these', 'they', 'this', 'to', 'was', 'will', 'with',
};

/// A search the Latest Updates feed accepts: adapted from F95Checker's
/// `latest_updates_search_sanitize_query` through f95seeker (30 characters,
/// punctuation and stop words out).
String sanitizeQuery(String input) {
  final normalized = input
      .replaceAll(RegExp(r"[’']s\s+", caseSensitive: false), ' ')
      .replaceAll(RegExp(r"[?&/':;.\-+!~(),*\[\]_]+"), ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  final words = normalized.split(' ').where((w) => w.isNotEmpty && !_stopWords.contains(w.toLowerCase()));
  var result = '';
  for (final word in words) {
    final addition = '${result.isEmpty ? '' : ' '}$word';
    final remaining = 30 - result.length;
    if (remaining <= 0) break;
    result += addition.substring(0, addition.length.clamp(0, remaining));
    if (addition.length > remaining) break;
  }
  return result;
}

/// Two names are the same game when they are equal less case and
/// punctuation (droidtop's own `GameNaming.nameKey` comparison).
String nameKey(String name) => name.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]+'), '');

/// A game folder's name without what a release adds to it: a version (`-0.9.5`, ` v1.2a`, `_Ep3`) and a platform
/// (`-pc`, `-win`, `-linux`, `-mac`, `-android`), so "Eternum-0.9.5-pc" searches as "Eternum" and "Fallout 4" stays.
String folderTitle(String folder) {
  var name = folder.trim();
  final platform = RegExp(r'[-_ .](pc|win|windows|linux|mac|osx|android|market)$', caseSensitive: false);
  // A version is marked (v2, Ep3) or dotted (0.9.5): a bare trailing number may be the name's own ("Fallout 4").
  final version = RegExp(r'[-_ .]+((v|ver|version|ep|episode|ch|chapter)[ ._-]?\d+([._]\d+)*|\d+([._]\d+)+)[a-z]?$', caseSensitive: false);
  for (var i = 0; i < 4; i++) {
    final before = name;
    name = name.replaceFirst(platform, '').replaceFirst(version, '').trim();
    if (name == before) break;
  }
  return name.replaceAll(RegExp(r'[_.]+'), ' ').trim();
}

/// The link a mirror selector picks out of a thread page: the supported form
/// is F95Checker's `//a[starts-with(@href,'PREFIX')][N]` (the Nth link whose
/// address starts with PREFIX). A mirror the index gives as an F95zone address
/// (a masked link, `https://f95zone.to/masked/...`) is its own link, with
/// nothing to look up on the page: droidtop opens it in its view, where the
/// person solves the CAPTCHA and taps the host link (Droidtop/tracker#650).
/// Null when the page has no such link or the selector is another form.
///
/// F95Checker counts N inside the thread's first post, as its index read it (common/parser.py, the post's own tree;
/// modules/webview.py evaluates it under `message-threadStarterPost`). The live page can differ from that read: a
/// thread that changed since (a new build, a mirror dropped) moves or loses the Nth link, which is how a thread that
/// shows a PIXELDRAIN link was reported as having none (Droidtop/tracker#862). So the link is looked for in the first
/// post only, and the mirror's own [label] (the link's text) and [section] (its heading) settle it when N does not:
/// use the indexed link when it matches the filters, or a unique remaining candidate.
String? resolveMirror(String html, String selector, {
  String label = '',
  String section = '',
  Iterable<String> otherSections = const [],
}) {
  return MirrorResolver(html).resolve(selector, label: label, section: section, otherSections: otherSections);
}

/// Reads the starter post once when resolving several mirrors from one page.
class MirrorResolver {
  MirrorResolver(this._html);

  final String _html;
  late final String _post = starterPost(_html);
  late final _links = [
    for (final anchor in _anchors.allMatches(_post))
      if (_linkAddress(anchor.group(1)!) case final String url)
        (url: _unescape(url), text: _text(anchor.group(2)!), at: anchor.start),
  ];
  late final _textRuns = _headingTokens.allMatches(_post)
      .where((token) => !token.group(0)!.startsWith('<'))
      .map((token) {
        final text = _unescape(token.group(0)!).trim().toLowerCase();
        final colon = text.indexOf(':');
        final heading = colon < 0 ? text : text.substring(0, colon).trimRight();
        return (at: token.start, text: text, platformKey: _platformHeadingKey(heading));
      })
      .toList();

  String? resolve(String selector, {
    String label = '',
    String section = '',
    Iterable<String> otherSections = const [],
  }) {
    final given = selector.trim();
    if (given.startsWith('https://f95zone.to/')) return given;
    final match = RegExp(r"""^//a\[starts-with\(@href,\s*['"]([^'"]+)['"]\)\](?:\[(\d+)\])?$""").firstMatch(given);
    if (match == null) return null;
    final prefix = match.group(1)!;
    final index = int.tryParse(match.group(2) ?? '1');
    if (index == null || index < 1) return null;
    final links = _links.where((link) => link.url.startsWith(prefix)).toList();
    if (links.isEmpty) return null;
    final nth = index <= links.length ? links[index - 1] : null;
    final wanted = _key(label);
    final sectionText = section.trim().toLowerCase();
    final currentPlatform = _platformHeadingKey(sectionText);
    final headingNames = {
      sectionText,
      ...otherSections.map((name) => name.trim().toLowerCase()),
    }..remove('');
    final boundaries = [
      for (final run in _textRuns)
        if (run.platformKey != null ||
            headingNames.any((name) => run.text == name || run.text.startsWith('$name:')))
          run,
    ];
    final ranges = <(int, int)>[];
    if (sectionText.isEmpty) {
      ranges.add((-1, _post.length));
    } else {
      for (var i = 0; i < boundaries.length; i++) {
        final run = boundaries[i];
        if (run.text == sectionText || run.text.startsWith('$sectionText:') ||
            (currentPlatform != null && run.platformKey == currentPlatform)) {
          ranges.add((run.at, i + 1 < boundaries.length ? boundaries[i + 1].at : _post.length));
        }
      }
    }
    final candidates = links.where((link) =>
        ranges.any((range) => link.at > range.$1 && link.at < range.$2) &&
        (wanted.isEmpty || _key(link.text) == wanted)).toList();
    if (nth != null && candidates.contains(nth)) return nth.url;
    return candidates.length == 1 ? candidates.single.url : null;
  }
}

// Keep the picker and thread matcher on the same platform vocabulary. The
// picker can find names in descriptive headings, while matching sections
// requires each component of the heading to be a complete platform alias.
const _platformAliases = {
  'windows': r'win(?:dows)?(?:32|64)?|pc',
  'linux': r'linux(?:32|64)?',
  'mac': r'mac(?:\s*os(?:\s*x)?)?|os\s*x|apple',
  'android': r'android|apk',
};
final _platformHeadingSeparator = RegExp(r'\s*,\s*and\s+|\s*[/+&|,]\s*|\s+and\s+', caseSensitive: false);
final _platformWords = _platformAliases.map(
  (platform, aliases) => MapEntry(platform, RegExp(r'\b(?:' + aliases + r')\b', caseSensitive: false)),
);
final _completePlatform = _platformAliases.map(
  (platform, aliases) => MapEntry(platform, RegExp('^(?:' + aliases + r')$', caseSensitive: false)),
);

/// Platforms named by a download heading, in Droidtop's display order.
List<String> systemsOf(String heading) {
  final spaced = heading.replaceAll(RegExp(r'[/_\-&,+|]'), ' ');
  return [
    for (final platform in _platformWords.entries)
      if (platform.value.hasMatch(spaced)) platform.key,
  ];
}

String? _platformHeadingKey(String name) {
  final platforms = <String>{};
  for (final part in name.split(_platformHeadingSeparator)) {
    final match = _completePlatform.entries.where((platform) => platform.value.hasMatch(part.trim())).firstOrNull;
    if (match == null) return null;
    platforms.add(match.key);
  }
  return (platforms.toList()..sort()).join('/');
}

/// The thread's first post in [html] (XenForo marks it `message-threadStarterPost`), up to the next post; the whole
/// page when it has no such mark.
String starterPost(String html) {
  final mark = RegExp(r'''<[a-z]+\b[^>]*\bclass\s*=\s*["'][^"']*\bmessage-threadStarterPost\b''', caseSensitive: false).firstMatch(html);
  if (mark == null) return html;
  // The next post is the next element whose classes include `message` itself (not `message-body`, which posts hold).
  final next = RegExp(r'''<article\b[^>]*\bclass\s*=\s*["'](?:[^"']*\s)?message["'\s]''', caseSensitive: false)
      .allMatches(html, mark.end)
      .firstOrNull;
  return html.substring(mark.start, next?.start ?? html.length);
}

// Consume each complete anchor so its label cannot act as a section heading.
const _anchorPattern = r'''<a(?=\s|>)((?:[^<>"']|"[^"]*"|'[^']*')*)>(.*?)</a\s*>''';
final RegExp _anchors = RegExp(_anchorPattern, caseSensitive: false, dotAll: true);
final RegExp _headingTokens = RegExp('$_anchorPattern|${r'<[^>]*>|[^<]+'}', caseSensitive: false, dotAll: true);

final RegExp _linkAttribute = RegExp(
  r'''"[^"]*"|'[^']*'|\shref\s*=\s*(?:"([^"]+)"|'([^']+)'|([^\s"'=<>`]+)(?=\s|$))''',
  caseSensitive: false,
);

String? _linkAddress(String attributes) {
  for (final match in _linkAttribute.allMatches(attributes)) {
    if ((match.group(1) ?? match.group(2) ?? match.group(3)) case final String address) return address;
  }
  return null;
}

String _text(String inner) => _unescape(inner.replaceAll(RegExp(r'<[^>]*>'), ' ')).replaceAll(RegExp(r'\s+'), ' ').trim();

/// A label as a key: letters and digits only, lower case ("PixelDrain" and "PIXELDRAIN" are one).
String _key(String s) => s.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]'), '');

/// Whether [html] is a thread page F95zone served to a guest (XenForo marks its `<html>` `data-logged-in="false"`):
/// download links are for members, so a guest page has none. A page that is not XenForo's (a browser check) is not one.
bool guestPage(String html) => RegExp(r"""<html\b[^>]*\bdata-logged-in\s*=\s*["']false["']""", caseSensitive: false).hasMatch(html);

String _unescape(String s) => s.replaceAll('&amp;', '&').replaceAll('&quot;', '"').replaceAll('&#039;', "'");

/// A fast check's answer: thread -> last-changed stamp; null when the index
/// refused the batch (it refuses a whole batch for one id it cannot index).
Map<int, int>? parseFastCheck(String body, List<int> asked) {
  Object? parsed;
  try {
    parsed = jsonDecode(body);
  } on FormatException {
    throw HostError('FAILED', indexNotData(body));
  }
  if (parsed is! Map) return null;
  final error = parsed['INDEX_ERROR']?.toString() ?? '';
  if (error.isNotEmpty) throw HostError('FAILED', "F95Checker's index could not answer. Try again later.");
  final out = <int, int>{};
  for (final id in asked) {
    final stamp = int.tryParse(parsed['$id']?.toString() ?? '');
    if (stamp != null && stamp > 0) out[id] = stamp;
  }
  return out;
}

/// The index's own downtime pages come back as HTML with a 200.
bool indexDown(String body) => body.contains('502: Bad gateway') || body.contains('521: Web server is down');

/// Whether [html] is a browser check (Cloudflare's "Just a moment" page) rather than the page or data asked for.
bool checkPage(String html) {
  final lower = html.toLowerCase();
  return lower.contains('just a moment') || lower.contains('challenge-platform') || lower.contains('cf-chl') ||
      lower.contains('checking your browser');
}

/// Why the index's answer is not data, in one plain sentence (Droidtop/tracker#837): a browser check, a web page,
/// or nothing at all.
String indexNotData(String body) {
  if (body.trim().isEmpty) return "F95Checker's index sent nothing back.";
  if (checkPage(body)) return "F95Checker's index answered with a browser check instead of data.";
  return "F95Checker's index answered with a web page instead of data.";
}

/// A thread page's name and version, from its `<title>` ("Name [v0.5.1] [Developer] | F95zone"): the first bracket
/// that reads as a version is the version, and the name is what comes before the brackets. Null when the page has
/// no such title (a browser check, a guest's error page, a layout F95zone changed).
({String name, String? version})? parseThreadTitle(String html) {
  final raw = RegExp(r'<title[^>]*>([^<]*)</title>', caseSensitive: false).firstMatch(html)?.group(1);
  if (raw == null) return null;
  final title = _unescape(raw).replaceFirst(RegExp(r'\s*\|\s*F95zone\s*$', caseSensitive: false), '').trim();
  final brackets = RegExp(r'\[([^\]]*)\]').allMatches(title).map((m) => m.group(1)!.trim()).toList();
  final firstBracket = title.indexOf('[');
  // The name runs to the first bracket.
  var name = (firstBracket < 0 ? title : title.substring(0, firstBracket)).trim();
  // F95zone's prefixes ("VN - Ren'Py - Completed - Name") are taken off one at a time while they are prefixes.
  while (true) {
    final dash = name.indexOf(' - ');
    if (dash < 0 || !_titlePrefixes.contains(name.substring(0, dash).trim().toLowerCase())) break;
    name = name.substring(dash + 3).trim();
  }
  if (name.isEmpty || name.toLowerCase() == 'f95zone') return null;
  final version = brackets.firstWhere(
    (b) => RegExp(r'^(v\s*\d|\d|ep(isode)?\.?\s*\d|ch(apter)?\.?\s*\d|final|season\s*\d)', caseSensitive: false).hasMatch(b),
    orElse: () => '',
  );
  return (name: name, version: versionOrNull(version));
}

/// The words F95zone puts before a thread's name in its title: the kind, the engine and the status.
const Set<String> _titlePrefixes = {
  'vn', 'ren\'py', 'rpgm', 'unity', 'html', 'others', 'completed', 'onhold', 'abandoned', 'unreal engine', 'flash',
  'qsp', 'rags', 'java', 'tads', 'webgl', 'wolf rpg', 'adrift', 'collection', 'mod', 'cheat mod', 'tool', 'godot',
  'ren\'py mod', 'twine', 'siterip', 'manga', 'comics', 'cg', 'animation', 'pinup', 'gif', 'video', 'ai cg', 'renpy',
};

/// [body] decoded, or the plain reason it is not data.
Object? _indexJson(String body) {
  try {
    return jsonDecode(body);
  } on FormatException {
    throw HostError('FAILED', indexNotData(body));
  }
}

/// The client for F95zone's Latest Updates feed and F95Checker's public
/// index, with the pacing F95Checker's own client uses: at most ten threads
/// per fast check, a second between requests.
class F95Client {
  F95Client(this.services, {Future<void> Function(Duration)? pause}) : _pause = pause ?? Future<void>.delayed;

  final Services services;
  final Future<void> Function(Duration) _pause;
  int _requests = 0;

  static const String index = 'https://api.f95checker.dev';
  static const int fastCheckMax = 10;
  static const Duration spacing = Duration(seconds: 1);

  Future<void> _spaced() async {
    if (_requests++ > 0) await _pause(spacing);
  }

  Future<List<ThreadSummary>> search(String query, {int rows = 30}) async {
    final clean = sanitizeQuery(query);
    if (clean.isEmpty) return const [];
    return _feed({'search': clean, 'sort': 'likes'}, rows);
  }

  /// The games F95zone's Latest Updates page lists first: the newest updates, as the site shows them.
  Future<List<ThreadSummary>> latest({int rows = 20}) => _feed({'sort': 'date'}, rows);

  Future<List<ThreadSummary>> _feed(Map<String, String> query, int rows) async {
    final uri = Uri.https('f95zone.to', '/sam/latest_alpha/latest_data.php', {
      'cmd': 'list',
      'cat': 'games',
      'page': '1',
      ...query,
      'rows': '$rows',
    });
    await _spaced();
    final answer = await services.http(uri.toString());
    if (answer.status != 200) throw HostError('FAILED', httpError('F95zone', answer.status));
    final invalidFeed = HostError('FAILED', 'F95Zone returned an unreadable games list. Try again later.');
    final Object? root;
    try {
      root = jsonDecode(answer.body);
    } on FormatException {
      throw invalidFeed;
    }
    if (root is! Map) throw invalidFeed;
    if (root['status']?.toString() != 'ok') {
      throw HostError('FAILED', query.containsKey('search') ? 'F95zone refused the search. Try again later.' : 'F95zone did not list its latest updates. Try again later.');
    }
    final message = root['msg'];
    final data = message is Map ? message['data'] : null;
    if (data is! List) throw invalidFeed;
    final threads = data.whereType<Map<String, dynamic>>().map(ThreadSummary.fromFeed).whereType<ThreadSummary>().toList();
    if (data.isNotEmpty && threads.isEmpty) throw invalidFeed;
    return threads;
  }

  /// Last-changed stamps for [threads]; a refused batch is asked again one
  /// thread at a time, so one bad id does not cost the others their answer.
  Future<Map<int, int>> fastCheck(List<int> threads) async {
    final stamps = <int, int>{};
    for (var i = 0; i < threads.length; i += fastCheckMax) {
      final batch = threads.sublist(i, (i + fastCheckMax).clamp(0, threads.length));
      final answered = await _fast(batch);
      if (answered != null) {
        stamps.addAll(answered);
      } else if (batch.length > 1) {
        for (final id in batch) {
          final one = await _fast([id]);
          if (one != null) stamps.addAll(one);
        }
      }
    }
    return stamps;
  }

  Future<Map<int, int>?> _fast(List<int> batch) async {
    await _spaced();
    final answer = await services.http('$index/fast?ids=${batch.join(',')}');
    if (answer.status == 429) throw HostError('RATE_LIMITED', 'The F95Zone update index asked to slow down.');
    if (answer.status != 200 && checkPage(answer.body)) throw HostError('FAILED', indexNotData(answer.body));
    if (answer.status >= 500 || indexDown(answer.body)) throw HostError('FAILED', "F95Checker's index is down.");
    if (answer.status == 400) return null;
    if (answer.status != 200) throw HostError('FAILED', httpError("F95Checker's index", answer.status));
    return parseFastCheck(answer.body, batch);
  }

  /// The thread read from F95zone itself, with the person's session, for when F95Checker's index cannot answer
  /// (Droidtop/tracker#837): its name and version from the page's title. Null when F95zone says the thread is gone.
  /// A browser check or a page with no thread title says so, plainly.
  Future<({String name, String? version})?> fromPage(int id) async {
    await _spaced();
    final answer = await services.http(threadUrl(id), session: true);
    if (answer.status == 429) throw HostError('RATE_LIMITED', 'F95zone asked to slow down.');
    if (checkPage(answer.body)) throw HostError('BROWSER_CHECK_REQUIRED', 'F95zone showed a browser check.');
    if (answer.status == 404) return null;
    if (answer.status == 401) throw HostError('SIGN_IN_REQUIRED', 'Sign in to F95Zone to check this thread.');
    if (answer.status >= 400) throw HostError('FAILED', httpError('F95zone', answer.status));
    final read = parseThreadTitle(answer.body);
    if (read == null) {
      if (guestPage(answer.body)) {
        throw HostError('SIGN_IN_REQUIRED', 'F95Zone showed this thread only to members. Sign in to check it.');
      }
      throw HostError('FAILED', "F95zone's thread page has no title this plugin can read; its layout may have changed.");
    }
    return read;
  }

  /// The thread's details, or null when the index says it is gone (400, 403, 404).
  Future<ThreadDetail?> full(int id, {int stamp = 0}) async {
    final root = await fullJson(id, stamp: stamp);
    return root == null ? null : ThreadDetail.parse(id, root);
  }

  /// The index's answer for the thread as it came, for a caller that keeps it; null when the thread is gone.
  Future<Map<String, dynamic>?> fullJson(int id, {int stamp = 0}) async {
    await _spaced();
    final answer = await services.http('$index/full/$id?ts=$stamp');
    if (answer.status == 429) throw HostError('RATE_LIMITED', 'The F95Zone update index asked to slow down.');
    if (answer.status != 200 && checkPage(answer.body)) throw HostError('FAILED', indexNotData(answer.body));
    if (answer.status == 400 || answer.status == 403 || answer.status == 404) return null;
    if (answer.status >= 500 || indexDown(answer.body)) throw HostError('FAILED', "F95Checker's index is down.");
    if (answer.status != 200) throw HostError('FAILED', httpError("F95Checker's index", answer.status));
    // What came back is said plainly when it is not data (Droidtop/tracker#837), never "F95zone sent a page".
    final root = _indexJson(answer.body);
    if (root is! Map) throw HostError('FAILED', indexNotData(answer.body));
    final error = root['INDEX_ERROR']?.toString() ?? '';
    if (error.isNotEmpty) throw HostError('FAILED', "F95Checker's index could not answer. Try again later.");
    final name = root['name'];
    if (name is! String || name.trim().isEmpty) {
      throw HostError('FAILED', "F95Checker's index returned incomplete thread details. Try again later.");
    }
    return root.cast<String, dynamic>();
  }
}
