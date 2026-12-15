// Plugins that start programs (permissions.process): the desktop's matching
// rule, what the app calls them, how they sort and are labelled in the
// community list, reading their plugin.json from raw.githubusercontent.com,
// pairing links, and the relay settings (token kept out of files and logs).
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mygo_mobile/core/plugin/programs.dart';
import 'package:mygo_mobile/core/storage/store.dart';
import 'package:mygo_mobile/data/plugins/community.dart';
import 'package:mygo_mobile/data/relay/relay_client.dart';
import 'package:mygo_mobile/data/relay/relay_link.dart';
import 'package:mygo_mobile/data/relay/relay_settings.dart';
import 'package:mygo_mobile/features/plugins/programs_ui.dart';
import 'package:mygo_mobile/l10n/strings.dart';

class _MemStore implements Store {
  final files = <String, Uint8List>{};
  @override
  Future<Uint8List?> read(String path) async => files[path];
  @override
  Future<void> write(String path, List<int> bytes) async => files[path] = Uint8List.fromList(bytes);
  @override
  Future<void> delete(String path) async => files.remove(path);
  @override
  Future<List<String>> list(String dir) async => const [];
  @override
  Future<void> move(String from, String to) async {}
  @override
  String? localPath(String path) => null;
}

const ytProcess = ['ffmpeg', 'yt-dlp', '/opt/homebrew/bin/ffmpeg', '/opt/homebrew/bin/yt-dlp', '/usr/local/bin/ffmpeg', '/usr/local/bin/yt-dlp'];

void main() {
  group('programsAllow (the desktop\'s Programs.Allows)', () {
    const dir = '/plugins/x';
    final cases = <(List<String>, String, bool)>[
      (['ffmpeg'], 'ffmpeg', true),
      (['ffmpeg'], 'ffprobe', false),
      (['ffmpeg'], '/usr/bin/ffmpeg', false),
      (['/usr/local/bin/ffmpeg'], '/usr/local/bin/ffmpeg', true),
      (['/usr/local/bin/ffmpeg'], 'ffmpeg', false),
      (['/usr/local/bin/ffmpeg'], '/usr/local/bin/../bin/ffmpeg', true),
      (['bin/helper-*'], '/plugins/x/bin/helper-linux', true),
      (['bin/helper-*'], '/plugins/x/bin/sub/helper-linux', false),
      (['yt-*'], 'yt-dlp', true),
      (['h[a-c]x'], 'hbx', true),
      (['h[^a-c]x'], 'hbx', false),
      (['a.b'], 'axb', false),
      (['*'], 'anything', true),
      ([], 'ffmpeg', false),
    ];
    for (final (declared, command, want) in cases) {
      test('$declared allows $command: $want', () => expect(programsAllow(declared, dir, command), want));
    }
    test('a relative path is from the plugin\'s folder', () {
      expect(resolveSpawnCommand(dir, 'bin/helper'), '/plugins/x/bin/helper');
      expect(resolveSpawnCommand(dir, './bin/../helper'), '/plugins/x/helper');
      expect(resolveSpawnCommand(dir, 'ffmpeg'), 'ffmpeg');
      expect(resolveSpawnCommand(dir, '/usr/bin/ffmpeg'), '/usr/bin/ffmpeg');
    });
  });

  test('programs by name: one for every place a plugin lists', () {
    expect(programNames(ytProcess), ['ffmpeg', 'yt-dlp']);
    expect(programNames(['*']), ['*']);
    expect(programNames(['bin/helper-*', ' ']), ['helper-*']);
    expect(programNames([]), isEmpty);
  });

  group('labels', () {
    final zh = S('zh-CN'), en = S('en');
    test('no programs: no label', () {
      final n = programNeeds(const []);
      expect(n.support, ProgramSupport.none);
      expect(programsLabel(n, zh), isNull);
      expect(programsInstallNote(n, zh), isNull);
    });
    test('no relay: needs desktop programs, and the install review says what may not work', () {
      final n = programNeeds(ytProcess);
      expect(n.support, ProgramSupport.missing);
      expect(n.missing, ['ffmpeg', 'yt-dlp']);
      expect(programsLabel(n, zh), '需要电脑程序');
      expect(programsLabel(n, en), 'Needs desktop programs');
      expect(programsInstallNote(n, zh), allOf(contains('ffmpeg、yt-dlp'), contains('播放'), contains('配对')));
      expect(programsInstallNote(n, en), allOf(contains('ffmpeg, yt-dlp'), contains('may not work')));
    });
    test('a relay that has them: runs via relay', () {
      final n = programNeeds(ytProcess, relayPrograms: {'ffmpeg', 'yt-dlp', 'ffprobe'});
      expect(n.support, ProgramSupport.relay);
      expect(programsLabel(n, zh), '通过中继运行');
      expect(programsLabel(n, en), 'Runs via relay');
      expect(programsInstallNote(n, en, host: 'mg.example.com'), contains('mg.example.com'));
    });
    test('a relay missing one, or a plugin wanting any program: still needs desktop programs', () {
      final n = programNeeds(ytProcess, relayPrograms: {'ffmpeg'});
      expect(n.support, ProgramSupport.missing);
      expect(n.missing, ['yt-dlp']);
      expect(programsInstallNote(n, en, web: true), contains("doesn't have yt-dlp"));
      expect(programNeeds(['*'], relayPrograms: {'ffmpeg', 'yt-dlp'}).support, ProgramSupport.missing);
    });
  });

  group('community list', () {
    const a = CommunityListing(repo: 'a/plain', name: 'plain', owner: 'a', stars: 50);
    const b = CommunityListing(repo: 'b/yt', name: 'yt', owner: 'b', stars: 40, branch: 'main');
    const c = CommunityListing(repo: 'c/unknown', name: 'unknown', owner: 'c', stars: 30);
    const d = CommunityListing(repo: 'd/plain2', name: 'plain2', owner: 'd', stars: 20);
    final process = <String, List<String>?>{'a/plain': const [], 'b/yt': ytProcess, 'c/unknown': null, 'd/plain2': const []};

    test('what works here first, unknown next, programs nothing here runs last; stars within', () {
      final noRelay = orderByUsability([a, b, c, d], (l) => process[l.repo], (p) => programNeeds(p));
      expect(noRelay.map((l) => l.name), ['plain', 'plain2', 'unknown', 'yt']);
      final relay = orderByUsability([a, b, c, d], (l) => process[l.repo], (p) => programNeeds(p, relayPrograms: {'ffmpeg', 'yt-dlp'}));
      expect(relay.map((l) => l.name), ['plain', 'yt', 'plain2', 'unknown']);
    });

    test('plugin.json comes from raw.githubusercontent.com (no API limit), at the default branch', () {
      expect(pluginManifestUrl(b).toString(), 'https://raw.githubusercontent.com/b/yt/main/plugin.json');
      expect(pluginManifestUrl(a).toString(), 'https://raw.githubusercontent.com/a/plain/HEAD/plugin.json');
    });

    test('permissions.process read as the desktop reads it', () {
      expect(processOfManifest('{"permissions":{"process":["ffmpeg"]}}'), ['ffmpeg']);
      expect(processOfManifest('{"permissions":{"process":true}}'), ['*']);
      expect(processOfManifest('{"permissions":{"network":["x.com"]}}'), isEmpty);
      expect(processOfManifest('{"id":"x"}'), isEmpty);
      expect(processOfManifest('<html>'), isNull);
    });

    test('the probe asks once per repository change, a few at a time', () async {
      final asked = <String>[];
      var running = 0, most = 0;
      final probe = ManifestProbe(
        concurrency: 2,
        client: MockClient((r) async {
          asked.add(r.url.path);
          running++;
          most = running > most ? running : most;
          await Future<void>.delayed(const Duration(milliseconds: 5));
          running--;
          if (r.url.path.contains('missing')) return http.Response('404', 404);
          return http.Response(jsonEncode({'permissions': {'process': ['ffmpeg']}}), 200);
        }),
      );
      final ls = [for (var i = 0; i < 5; i++) CommunityListing(repo: 'o/r$i', name: 'r$i', owner: 'o', pushedAt: 't1')];
      final got = await Future.wait([...ls.map(probe.process), probe.process(ls[0])]);
      expect(got.every((p) => p != null && p.single == 'ffmpeg'), isTrue);
      expect(asked, hasLength(5));
      expect(most, lessThanOrEqualTo(2));
      expect(await probe.process(const CommunityListing(repo: 'o/missing', name: 'm', owner: 'o')), isNull);
      // A push later, it's read again.
      await probe.process(CommunityListing(repo: 'o/r0', name: 'r0', owner: 'o', pushedAt: 't2'));
      expect(asked, hasLength(7));
    });

    test('the controller reads plugin.json as pages come, and orders by it', () async {
      final c = CommunityController(
        fetch: (q, page) async => const CommunityPage([b, a], more: false),
        probe: (l) async => process[l.repo],
      );
      c.load();
      await pumpEventQueue();
      expect(c.processOf(b), ytProcess);
      expect(c.processOf(a), isEmpty);
      expect(c.ordered((p) => programNeeds(p)).map((l) => l.name), ['plain', 'yt']);
    });

    test('a page doesn\'t wait long for slow plugin.json reads', () async {
      final c = CommunityController(
        probeWait: const Duration(milliseconds: 20),
        fetch: (q, page) async => const CommunityPage([b], more: false),
        probe: (l) => Future.delayed(const Duration(seconds: 2), () => ytProcess),
      );
      c.load();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(c.loaded, isTrue);
      expect(c.processOf(b), isNull);
    });
  });

  group('pairing links', () {
    test('the web app\'s link round-trips', () {
      final link = relayPairingLink(Uri.parse('https://mg.example.com'), 'mgd1.abc.def');
      expect(link, startsWith('mygo-music://relay?'));
      final p = parseRelayLink(link)!;
      expect(p.url.toString(), 'https://mg.example.com/');
      expect(p.token, 'mgd1.abc.def');
      expect(p.toString(), isNot(contains('mgd1')), reason: 'the token never goes in a log line');
    });
    test('a sub-path is kept; query and fragment dropped', () {
      expect(parseRelayLink('mygo-music://relay?url=https%3A%2F%2Fh.example%3A8443%2Fmygo%3Fx%3D1%23f&token=t')!.url.toString(), 'https://h.example:8443/mygo/');
    });
    test('what isn\'t a pairing link', () {
      for (final bad in [
        'mygo-music://install-plugin?repo=a/b',
        'https://relay?url=https://x.com&token=t',
        'mygo-music://relay?url=https://x.com',
        'mygo-music://relay?url=ftp://x.com&token=t',
        'mygo-music://relay?url=https://user:pw@x.com&token=t',
        'mygo-music://relay?url=https://x.com&token=a%20b',
        'mygo-music://relay?token=t',
        '',
      ]) {
        expect(parseRelayLink(bad), isNull, reason: bad);
      }
    });
    test('typed addresses', () {
      expect(normalizeRelayUrl('mg.example.com')!.toString(), 'https://mg.example.com/');
      expect(normalizeRelayUrl('http://10.0.0.2:18090')!.toString(), 'http://10.0.0.2:18090/');
      expect(normalizeRelayUrl('not a url'), isNull);
    });
  });

  group('relay settings', () {
    MockClient relay({required String token, List<String> programs = const ['ffmpeg', 'yt-dlp'], String version = '0.3.0'}) => MockClient((r) async {
          final authed = r.headers['authorization'] == 'Bearer $token';
          return http.Response(jsonEncode({'version': version, 'tokenRequired': true, 'authenticated': authed, 'plugins': [], 'programs': authed ? programs : []}), 200);
        });

    test('a good token is kept in secure storage, never in the store', () async {
      final store = _MemStore();
      final secrets = MemorySecretStore();
      final r = RelaySettings(store: store, secrets: secrets, client: (u, t) => RelayClient(u, token: t, client: relay(token: 'mgd1.good.x')));
      final url = Uri.parse('https://mg.example.com/');
      expect((await r.check(url, 'nope')).error, 'token');
      final c = await r.check(url, 'mgd1.good.x');
      expect(c.ok, isTrue);
      expect(c.programs, ['ffmpeg', 'yt-dlp']);
      await r.save(RelayPairing(url, 'mgd1.good.x'), programs: c.programs);
      expect(r.paired, isTrue);
      expect(secrets.values.values, ['mgd1.good.x']);
      for (final f in store.files.values) {
        expect(utf8.decode(f), isNot(contains('mgd1')));
      }
      expect(r.execSpec!.token, 'mgd1.good.x');
      expect(r.execSpec.toString(), isNot(contains('mgd1')));
      expect(r.needs(ytProcess).support, ProgramSupport.relay);
      // Read back as the app starts.
      final again = RelaySettings(store: store, secrets: secrets);
      await again.load();
      expect(again.paired, isTrue);
      expect(again.programs, ['ffmpeg', 'yt-dlp']);
      await again.forget();
      expect(again.paired, isFalse);
      expect(secrets.values, isEmpty);
      expect(again.needs(ytProcess).support, ProgramSupport.missing);
    });

    test('an old relay (no programs) is refused for programs', () async {
      final r = RelaySettings(store: _MemStore(), secrets: MemorySecretStore(), client: (u, t) => RelayClient(u, token: t, client: relay(token: 't', programs: const [], version: '0.2.4')));
      final c = await r.check(Uri.parse('https://x.example/'), 't');
      expect(c.ok, isFalse);
      expect(c.error, 'old');
    });

    test('an unreachable relay says so', () async {
      final r = RelaySettings(store: _MemStore(), secrets: MemorySecretStore(), client: (u, t) => RelayClient(u, token: t, client: MockClient((_) async => throw http.ClientException('refused'))));
      expect((await r.check(Uri.parse('https://x.example/'), 't')).error, 'unreachable');
    });

    test('versions compare as numbers', () {
      expect(versionAtLeast('0.3.0', '0.3.0'), isTrue);
      expect(versionAtLeast('0.10.1', '0.3.0'), isTrue);
      expect(versionAtLeast('0.2.4', '0.3.0'), isFalse);
    });
  });
}
