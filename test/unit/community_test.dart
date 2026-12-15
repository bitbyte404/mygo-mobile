// The plugins others published: what GitHub's search is asked, how its answer
// is read (as the desktop's community_test.go), its rate limit, and the
// list a page at a time.
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mygo_mobile/data/plugins/community.dart';
import 'package:mygo_mobile/features/plugins/plugins_page.dart' show communityErrorText;
import 'package:mygo_mobile/l10n/strings.dart';

String _answer(int total, String items) => '{"total_count":$total,"items":[$items]}';

void main() {
  test('asks for the topic, not archived, the most starred first', () {
    final u = communitySearchUrl('', 1);
    expect(u.host, 'api.github.com');
    expect(u.path, '/search/repositories');
    expect(u.queryParameters['q'], 'topic:$kPluginTopic archived:false');
    expect(u.queryParameters['sort'], 'stars');
    expect(u.queryParameters['per_page'], '$communityPerPage');
    expect(u.queryParameters['page'], '1');
    expect(communityQuery(' radio '), 'radio topic:mygo-music-plugin archived:false');
    expect(communitySearchUrl('x', 0).queryParameters['page'], '1');
  });

  test('lists them by the names they are known by, without the app\'s in front', () {
    final page = parseCommunityPage(jsonDecode(_answer(3, '''
      {"full_name":"a/mygo-music-plugin-radio","name":"mygo-music-plugin-radio","description":null,"html_url":"https://github.com/a/mygo-music-plugin-radio","stargazers_count":7,"owner":{"login":"a","avatar_url":"https://avatars/a"}},
      {"full_name":"b/MyGo-Music-podcasts","name":"MyGo-Music-podcasts","description":"Podcasts","stargazers_count":2,"owner":{"login":"b"}},
      {"full_name":"c/mygo-music-","name":"mygo-music-","owner":{"login":"c"}}''')), 1);
    final list = page.listings;
    expect(list, hasLength(3));
    expect(page.more, isFalse);
    final a = list[0];
    expect([a.repo, a.name, a.owner, a.avatar, a.stars, a.description, a.url], ['a/mygo-music-plugin-radio', 'radio', 'a', 'https://avatars/a', 7, '', 'https://github.com/a/mygo-music-plugin-radio']);
    expect(list[1].name, 'podcasts');
    expect(list[1].description, 'Podcasts');
    expect(list[1].url, 'https://github.com/b/MyGo-Music-podcasts');
    expect(list[2].name, 'mygo-music-', reason: 'a name that is only the app\'s stays');
  });

  test('the kugou-lite repository reads as kugou-lite', () {
    final page = parseCommunityPage(jsonDecode(_answer(1, '''
      {"full_name":"bitbyte404/mygo-music-kugou-lite","name":"mygo-music-kugou-lite","description":"Kugou","stargazers_count":3,"owner":{"login":"bitbyte404","avatar_url":"https://avatars.githubusercontent.com/u/78521364?v=4"}}''')), 1);
    expect(page.listings.single.name, 'kugou-lite');
    expect(page.listings.single.owner, 'bitbyte404');
  });

  test('a full page has more after it while GitHub found more, up to its thousand', () {
    const item = '{"full_name":"a/p","name":"p","owner":{"login":"a"}}';
    final full = List.filled(communityPerPage, item).join(',');
    for (final (total, page, more) in [
      (communityPerPage + 1, 1, true),
      (communityPerPage, 1, false),
      (5000, 1000 ~/ communityPerPage, true),
      (5000, 1000 ~/ communityPerPage + 1, false),
    ]) {
      expect(parseCommunityPage(jsonDecode(_answer(total, full)), page).more, more, reason: 'page $page of $total');
    }
    expect(parseCommunityPage(jsonDecode(_answer(100, item)), 1).more, isFalse, reason: 'a short page is the last');
  });

  test('skips what isn\'t a repository, refuses what isn\'t an answer', () {
    expect(parseCommunityPage(jsonDecode(_answer(2, '{"name":"x"}, 5')), 1).listings, isEmpty);
    expect(() => parseCommunityPage([], 1), throwsFormatException);
  });

  group('errors', () {
    test('the rate limit, with when it lifts', () {
      final now = DateTime(2026, 12, 15, 12);
      final reset = now.add(const Duration(seconds: 42));
      final e = communityHttpError(403, {'X-RateLimit-Remaining': '0', 'X-RateLimit-Reset': '${reset.millisecondsSinceEpoch ~/ 1000}'}, '{"message":"API rate limit exceeded for 1.2.3.4."}');
      expect(e.kind, CommunityErrorKind.rateLimited);
      expect(e.resetAt, reset);
      expect(communityErrorText(e, S('en'), now: now), contains('Try again in 42 s'));
      expect(communityErrorText(e, S('zh-CN'), now: now), contains('42 秒后'));
      final secondary = communityHttpError(403, {'retry-after': '60'}, '{"message":"You have exceeded a secondary rate limit."}', now: now);
      expect(secondary.kind, CommunityErrorKind.rateLimited);
      expect(secondary.resetAt, now.add(const Duration(seconds: 60)));
    });

    test('another status is said as it is', () {
      final e = communityHttpError(422, const {}, '{"message":"Validation Failed"}');
      expect(e.kind, CommunityErrorKind.http);
      expect(e.status, 422);
      expect(communityErrorText(e, S('en')), contains('422'));
      expect(communityHttpError(403, const {}, 'forbidden').kind, CommunityErrorKind.http);
    });

    test('the client says which', () async {
      Future<CommunityError> fails(MockClient c) async {
        try {
          await CommunityClient(client: c).fetch('', 1);
        } on CommunityError catch (e) {
          return e;
        }
        fail('no error');
      }

      expect((await fails(MockClient((_) async => http.Response('{"message":"API rate limit exceeded"}', 403, headers: {'x-ratelimit-remaining': '0'})))).kind, CommunityErrorKind.rateLimited);
      expect((await fails(MockClient((_) async => throw http.ClientException('no route')))).kind, CommunityErrorKind.network);
      expect((await fails(MockClient((_) async => http.Response('<html>', 200)))).kind, CommunityErrorKind.http);
    });

    test('the client asks GitHub as the search should', () async {
      Uri? asked;
      Map<String, String>? headers;
      final page = await CommunityClient(client: MockClient((req) async {
        asked = req.url;
        headers = req.headers;
        return http.Response(_answer(1, '{"full_name":"a/b","name":"b","owner":{"login":"a"}}'), 200);
      })).fetch('lyrics', 2);
      expect(asked!.queryParameters['q'], 'lyrics topic:mygo-music-plugin archived:false');
      expect(asked!.queryParameters['page'], '2');
      expect(headers!['accept'], 'application/vnd.github+json');
      expect(page.listings.single.repo, 'a/b');
    });
  });

  group('controller', () {
    test('pages, drops one listed twice, and keeps a list for an hour', () async {
      var now = DateTime(2026, 12, 15);
      final asked = <String>[];
      final c = CommunityController(
        probe: (_) async => null,
        clock: () => now,
        fetch: (q, page) async {
          asked.add('$q/$page');
          if (page == 1) return const CommunityPage([CommunityListing(repo: 'a/x', name: 'x', owner: 'a'), CommunityListing(repo: 'b/y', name: 'y', owner: 'b')], more: true);
          return const CommunityPage([CommunityListing(repo: 'B/Y', name: 'y', owner: 'b'), CommunityListing(repo: 'c/z', name: 'z', owner: 'c')], more: false);
        },
      );
      c.load();
      await pumpEventQueue();
      expect(c.loaded, isTrue);
      expect(c.list.map((l) => l.repo), ['a/x', 'b/y']);
      expect(c.more, isTrue);
      await c.loadMore();
      expect(c.list.map((l) => l.repo), ['a/x', 'b/y', 'c/z']);
      expect(c.more, isFalse);
      c.load();
      await pumpEventQueue();
      expect(asked, ['/1', '/2'], reason: 'fresh for an hour');
      now = now.add(const Duration(hours: 2));
      c.load();
      await pumpEventQueue();
      expect(asked.last, '/1');
      c.search(' radio ');
      await pumpEventQueue();
      expect(c.searched, 'radio');
      expect(asked.last, 'radio/1');
    });

    test('an answer for a list asked for before is dropped; an error keeps what came', () async {
      var calls = 0;
      final c = CommunityController(probe: (_) async => null, fetch: (q, page) async {
        calls++;
        if (q == 'slow') {
          await Future<void>.delayed(const Duration(milliseconds: 20));
          return const CommunityPage([CommunityListing(repo: 'old/one', name: 'one', owner: 'old')], more: false);
        }
        if (page == 2) throw const CommunityError(CommunityErrorKind.rateLimited);
        return const CommunityPage([CommunityListing(repo: 'new/one', name: 'one', owner: 'new')], more: true);
      });
      c.search('slow');
      c.search('new');
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(c.list.map((l) => l.repo), ['new/one']);
      await c.loadMore();
      expect(c.error, isA<CommunityError>());
      expect(c.list, hasLength(1));
      expect(c.loading, isFalse);
      expect(calls, 3);
    });
  });
}
