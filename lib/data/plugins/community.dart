// The plugins others published (MyGo Music 0.1.26 internal/plugin/community.go):
// public GitHub repositories with the plugins' topic, found with GitHub's
// repository search, the most starred first, a page at a time. The phone
// asks api.github.com directly; so does the browser, as the API answers
// cross-origin requests. Without a token GitHub's search allows about ten
// requests a minute, so a list is kept for an hour and a search runs when
// the listener submits it, not on each letter.
import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

/// The topic the plugins' README asks them to have, which is how others find
/// them: the website's plugins page lists them, and the app's.
const kPluginTopic = 'mygo-music-plugin';

/// How many plugins a page of the list has.
const communityPerPage = 30;

/// How far GitHub's search goes: its first thousand results.
const communityLimit = 1000;

/// A plugin someone published: a public repository with the topic.
class CommunityListing {
  const CommunityListing({required this.repo, required this.name, required this.owner, this.avatar = '', this.description = '', this.url = '', this.stars = 0});

  /// owner/repo, to install it from.
  final String repo;

  /// The repository's name, without the app's in front ([shortPluginName]).
  final String name;
  final String owner;

  /// The owner's picture.
  final String avatar;
  final String description;

  /// Its page on GitHub.
  final String url;
  final int stars;
}

/// A page of the list, and whether there are more after it.
class CommunityPage {
  const CommunityPage(this.listings, {required this.more});
  final List<CommunityListing> listings;
  final bool more;
}

final _appPrefix = RegExp(r'^mygo-music-(plugin-)?', caseSensitive: false);

/// A plugin's name without the app's in front, as repositories tend to be
/// named: mygo-music-youtube-music is "youtube-music". A name that is only
/// the app's stays as it is.
String shortPluginName(String name) {
  final s = name.replaceFirst(_appPrefix, '');
  return s.isEmpty ? name : s;
}

/// What GitHub's search is asked for: what the listener searched, in front of
/// the topic, or all of them for "".
String communityQuery(String query) => '${query.trim()} topic:$kPluginTopic archived:false'.trim();

/// The search's address for page [page] (from 1) of [query].
Uri communitySearchUrl(String query, int page, {String api = 'https://api.github.com'}) => Uri.parse('$api/search/repositories').replace(queryParameters: {
      'q': communityQuery(query),
      'sort': 'stars',
      'per_page': '$communityPerPage',
      'page': '${page < 1 ? 1 : page}',
    });

/// Reads GitHub's answer for page [page]: the listings, and whether a full
/// page has more after it while GitHub found more, up to its thousand.
CommunityPage parseCommunityPage(Object? json, int page) {
  if (json is! Map) throw const FormatException('not a search answer');
  final total = (json['total_count'] as num?)?.toInt() ?? 0;
  final items = json['items'] is List ? (json['items'] as List).whereType<Map>() : const <Map>[];
  final list = <CommunityListing>[];
  for (final r in items) {
    final owner = r['owner'] is Map ? r['owner'] as Map : const {};
    final repo = r['full_name'] is String ? r['full_name'] as String : '';
    if (repo.isEmpty) continue;
    final name = r['name'] is String ? r['name'] as String : repo.split('/').last;
    list.add(CommunityListing(
      repo: repo,
      name: shortPluginName(name),
      owner: owner['login'] is String ? owner['login'] as String : repo.split('/').first,
      avatar: owner['avatar_url'] is String ? owner['avatar_url'] as String : '',
      description: r['description'] is String ? (r['description'] as String).trim() : '',
      url: r['html_url'] is String ? r['html_url'] as String : 'https://github.com/$repo',
      stars: (r['stargazers_count'] as num?)?.toInt() ?? 0,
    ));
  }
  final seen = (page < 1 ? 1 : page) * communityPerPage;
  final more = list.length == communityPerPage && seen < (total < communityLimit ? total : communityLimit);
  return CommunityPage(list, more: more);
}

enum CommunityErrorKind {
  /// GitHub's limit for requests without a token was reached.
  rateLimited,

  /// GitHub couldn't be reached.
  network,

  /// GitHub answered with an error ([CommunityError.status]).
  http,
}

class CommunityError implements Exception {
  const CommunityError(this.kind, {this.status = 0, this.resetAt, this.message = ''});
  final CommunityErrorKind kind;
  final int status;

  /// When the limit lifts, if GitHub said.
  final DateTime? resetAt;
  final String message;

  @override
  String toString() => 'CommunityError($kind, $status${message.isEmpty ? '' : ': $message'})';
}

/// The error a failed answer is: the rate limit when GitHub says so (403 or
/// 429 with no requests left, or its message), else the status.
CommunityError communityHttpError(int status, Map<String, String> headers, String body, {DateTime? now}) {
  String message = '';
  try {
    final j = jsonDecode(body);
    if (j is Map && j['message'] is String) message = j['message'] as String;
  } catch (_) {}
  final h = {for (final e in headers.entries) e.key.toLowerCase(): e.value};
  final limited = (status == 403 || status == 429) && (h['x-ratelimit-remaining'] == '0' || h.containsKey('retry-after') || message.toLowerCase().contains('rate limit'));
  if (!limited) return CommunityError(CommunityErrorKind.http, status: status, message: message);
  DateTime? reset;
  final epoch = int.tryParse(h['x-ratelimit-reset'] ?? '');
  final after = int.tryParse(h['retry-after'] ?? '');
  if (after != null) {
    reset = (now ?? DateTime.now()).add(Duration(seconds: after));
  } else if (epoch != null) {
    reset = DateTime.fromMillisecondsSinceEpoch(epoch * 1000);
  }
  return CommunityError(CommunityErrorKind.rateLimited, status: status, resetAt: reset, message: message);
}

/// Asks GitHub's search for a page of the plugins.
class CommunityClient {
  CommunityClient({http.Client? client, this.api = 'https://api.github.com'}) : _http = client ?? http.Client();
  final http.Client _http;
  final String api;

  static const timeout = Duration(seconds: 20);

  Future<CommunityPage> fetch(String query, int page) async {
    final http.Response res;
    try {
      res = await _http.get(communitySearchUrl(query, page, api: api), headers: {
        'accept': 'application/vnd.github+json',
        // A browser sends its own, and refuses a page setting one.
        if (!kIsWeb) 'user-agent': 'mygo-mobile',
      }).timeout(timeout);
    } catch (e) {
      throw CommunityError(CommunityErrorKind.network, message: '$e');
    }
    if (res.statusCode != 200) throw communityHttpError(res.statusCode, res.headers, res.body);
    try {
      return parseCommunityPage(jsonDecode(res.body), page);
    } catch (e) {
      throw CommunityError(CommunityErrorKind.http, status: res.statusCode, message: '$e');
    }
  }
}

/// What the Plugins page has of the plugins on GitHub: those a search found,
/// or all of them, a page at a time (the desktop's communityState).
class CommunityController extends ChangeNotifier {
  CommunityController({Future<CommunityPage> Function(String query, int page)? fetch, DateTime Function()? clock})
      : _fetch = fetch ?? CommunityClient().fetch,
        _clock = clock ?? DateTime.now;

  final Future<CommunityPage> Function(String query, int page) _fetch;
  final DateTime Function() _clock;

  /// How long a list stays good.
  static const fresh = Duration(hours: 1);

  /// What the list is of: "" for all.
  String searched = '';
  final List<CommunityListing> list = [];
  int pages = 0;
  bool loading = false;

  /// Whether its first page came.
  bool loaded = false;
  bool more = false;
  Object? error;
  DateTime? _at;
  int _gen = 0;

  /// The repository being installed from the list, if one is.
  String? installing;

  /// Shows the list, asking GitHub for it anew unless it did a while ago.
  void load() {
    final at = _at;
    if (loading || (at != null && _clock().difference(at) < fresh)) return;
    search(searched);
  }

  /// Lists the plugins [query] finds, all of them for "", from their first page.
  void search(String query) {
    searched = query.trim();
    list.clear();
    pages = 0;
    loaded = false;
    more = false;
    error = null;
    loading = false;
    _at = null;
    _gen++;
    loadMore();
  }

  /// Asks GitHub for the next page of the list.
  Future<void> loadMore() async {
    if (loading) return;
    loading = true;
    error = null;
    notifyListeners();
    final gen = _gen, page = pages + 1, query = searched;
    try {
      final got = await _fetch(query, page);
      if (gen != _gen) return; // a list asked for since takes its place
      if (page == 1) _at = _clock();
      // The stars, which order the list, may have moved one already listed
      // onto this page.
      for (final l in got.listings) {
        if (!list.any((m) => m.repo.toLowerCase() == l.repo.toLowerCase())) list.add(l);
      }
      pages = page;
      loaded = true;
      more = got.more && got.listings.isNotEmpty;
    } catch (e) {
      if (gen != _gen) return;
      debugPrint('listing plugins: $e');
      error = e;
    } finally {
      if (gen == _gen) {
        loading = false;
        notifyListeners();
      }
    }
  }

  void setInstalling(String? repo) {
    installing = repo;
    notifyListeners();
  }
}
