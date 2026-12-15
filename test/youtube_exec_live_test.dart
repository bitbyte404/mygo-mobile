// Live, headless: the unmodified egoist/mygo-music-youtube-music plugin on
// this app's runtime, its programs (yt-dlp, ffmpeg) on a local mygo-relay.
// Needs the network, libmygojs (native/build.sh host), a relay binary, the
// plugin checked out, and yt-dlp + ffmpeg in a folder:
//   MYGOJS_LIB=native/build/host/libmygojs.so MYGO_RELAY_BIN=/tmp/mygo-relay \
//   YT_PLUGIN_DIR=../mygo-music-youtube-music EXEC_BIN=/path/to/bin \
//   flutter test test/youtube_exec_live_test.dart
// Behind a proxy, RELAY_HTTPS_PROXY is given to the relay (and its programs).
// Results: build/youtube_exec_results.json.
@Tags(['live'])
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mygo_mobile/core/runtime/plugin_runtime.dart' show ExecSpec;
import 'package:mygo_mobile/core/runtime/quickjs/plugin_host.dart';

final env = Platform.environment;
final relayBin = env['MYGO_RELAY_BIN'] ?? '/tmp/mygo-relay';
final pluginDir = env['YT_PLUGIN_DIR'] ?? '../yt-plugin';
final execBin = env['EXEC_BIN'] ?? '';

void main() {
  late Directory tmp;
  late Process relay;
  late int port;
  late PluginHost host;
  const token = 'live-token-not-secret';
  final results = <String, Object?>{};
  final logs = <String>[];
  String? trackId;

  setUpAll(() async {
    tmp = Directory.systemTemp.createTempSync('mygo-yt-');
    final sock = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    port = sock.port;
    await sock.close();
    final proxy = env['RELAY_HTTPS_PROXY'] ?? '';
    relay = await Process.start(relayBin, [], environment: {
      'LISTEN': '127.0.0.1:$port',
      'RELAY_TOKEN': token,
      'RELAY_DATA': '${tmp.path}/relay-data',
      'RELAY_STATIC': '${tmp.path}/none',
      'PATH': '$execBin:/usr/bin:/bin',
      'RELAY_YTDLP_UPDATE': '0',
      if (proxy.isNotEmpty) ...{'HTTPS_PROXY': proxy, 'HTTP_PROXY': proxy, 'NO_PROXY': 'localhost,127.0.0.1'},
    }, includeParentEnvironment: false);
    relay.stderr.transform(utf8.decoder).listen((l) => logs.add('relay: ${l.trim()}'));
    final http = HttpClient();
    for (var i = 0; i < 50; i++) {
      try {
        await (await (await http.getUrl(Uri.parse('http://127.0.0.1:$port/healthz'))).close()).drain<void>();
        break;
      } catch (_) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }
    // Registered from GitHub, as the app does: the relay reads plugin.json itself.
    final r = await http.postUrl(Uri.parse('http://127.0.0.1:$port/api/plugins'));
    r.headers.set('authorization', 'Bearer $token');
    r.write(jsonEncode({'kind': 'github', 'repo': 'egoist/mygo-music-youtube-music'}));
    final res = await r.close();
    final reg = await utf8.decodeStream(res);
    results['registered'] = jsonDecode(reg);
    expect(res.statusCode, 200, reason: reg);
    final st = await (await http.getUrl(Uri.parse('http://127.0.0.1:$port/api/exec'))..headers.set('authorization', 'Bearer $token')).close();
    final programs = ((jsonDecode(await utf8.decodeStream(st)) as Map)['programs'] as List).cast<String>();
    results['relayPrograms'] = programs;
    PluginHost.preludeSource = File('assets/js/prelude.js').readAsStringSync();
    host = PluginHost(
      dir: pluginDir,
      dataRoot: '${tmp.path}/data',
      language: 'en',
      platform: 'android',
      arch: 'arm64',
      granted: true,
      exec: ExecSpec(relay: 'http://127.0.0.1:$port/', token: token, programs: programs),
      onEvent: (type, data) => logs.add('$type ${jsonEncode(data)}'),
    );
    host.start();
  });

  tearDownAll(() {
    host.close();
    relay.kill();
    File('build/youtube_exec_results.json')
      ..createSync(recursive: true)
      ..writeAsStringSync(const JsonEncoder.withIndent('  ').convert({'results': results, 'logs': logs}));
    tmp.deleteSync(recursive: true);
  });

  test('search (fetches through the relay)', () async {
    final r = await host.call('search', {'query': 'Daft Punk One More Time', 'kind': 'tracks', 'offset': 0}, const Duration(seconds: 60)) as Map;
    final tracks = (r['tracks'] as List).cast<Map>();
    results['search'] = [for (final t in tracks.take(5)) {'id': t['id'], 'title': t['title']}];
    expect(tracks, isNotEmpty);
    trackId = '${tracks.first['id']}';
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('stream (ffmpeg on the relay, played through its /stream)', () async {
    expect(trackId, isNotNull);
    final t0 = DateTime.now();
    final s = await host.call('stream', {'id': trackId, 'quality': 'high'}, const Duration(seconds: 90)) as Map;
    results['stream'] = {...s, 'took_ms': DateTime.now().difference(t0).inMilliseconds};
    final url = '${s['url']}';
    expect(url, startsWith('http://127.0.0.1:'));
    // What the app's player asks for: the relay's /stream, with its token.
    final http = HttpClient();
    final req = await http.getUrl(Uri.parse('http://127.0.0.1:$port/stream').replace(queryParameters: {'plugin': 'youtube-music', 'url': url}));
    req.headers.set('authorization', 'Bearer $token');
    final res = await req.close();
    final got = <int>[];
    await for (final chunk in res) {
      got.addAll(chunk);
      if (got.length > 256 << 10) break;
    }
    results['audio'] = {'status': res.statusCode, 'type': res.headers.contentType?.toString(), 'bytes': got.length, 'head': got.take(4).map((b) => b.toRadixString(16)).join(' ')};
    expect(res.statusCode, 200);
    expect(got.length, greaterThan(64 << 10));
    // An MP3 frame: 0xFFE sync bits.
    expect(got[0] == 0xff && (got[1] & 0xe0) == 0xe0 || String.fromCharCodes(got.take(3)) == 'ID3', isTrue, reason: 'not MP3: ${results['audio']}');
  }, timeout: const Timeout(Duration(minutes: 3)));

  // Where YouTube turns this machine away, the rest of the path still runs:
  // ffmpeg started on the relay with the plugin's own serve() arguments, a
  // generated tone for input, and its MP3 played through the relay's /stream.
  test('ffmpeg -listen on the relay, played through /stream (tone input)', () async {
    final dir = Directory('${tmp.path}/tone')..createSync();
    final manifest = {'id': 'tone', 'name': 'Tone', 'version': '1.0.0', 'main': 'index.js', 'permissions': {'network': ['example.com'], 'process': ['ffmpeg']}};
    File('${dir.path}/plugin.json').writeAsStringSync(jsonEncode(manifest));
    File('${dir.path}/index.js').writeAsStringSync(r'''
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
export async function stream() {
  const port = 20000 + Math.floor(Math.random() * 40000);
  const proc = host.spawn("ffmpeg", [
    "-nostdin", "-hide_banner", "-nostats",
    "-f", "lavfi", "-i", "sine=frequency=440:duration=20",
    "-vn", "-c:a", "libmp3lame", "-b:a", "192k", "-id3v2_version", "0", "-write_xing", "0",
    "-f", "mp3", "-listen", "1", `http://127.0.0.1:${port}/`,
  ]);
  proc.closeStdin();
  const until = Date.now() + 15000;
  while (!proc.errorOutput().includes("Input #0")) {
    if (Date.now() > until) { proc.kill(); throw new Error("the audio didn't start in time: " + proc.errorOutput()); }
    await sleep(30);
  }
  await sleep(100);
  return { url: `http://127.0.0.1:${port}/`, type: "mp3" };
}
''');
    final http = HttpClient();
    final r = await http.postUrl(Uri.parse('http://127.0.0.1:$port/api/plugins'));
    r.headers.set('authorization', 'Bearer $token');
    r.write(jsonEncode({'kind': 'manifest', 'manifest': manifest}));
    expect((await r.close()).statusCode, 200);
    final tone = PluginHost(
      dir: dir.path,
      dataRoot: '${tmp.path}/data',
      granted: true,
      exec: ExecSpec(relay: 'http://127.0.0.1:$port/', token: token, programs: const ['ffmpeg']),
      onEvent: (type, data) => logs.add('tone $type ${jsonEncode(data)}'),
    )..start();
    final s = await tone.call('stream') as Map;
    final req = await http.getUrl(Uri.parse('http://127.0.0.1:$port/stream').replace(queryParameters: {'plugin': 'tone', 'url': '${s['url']}'}));
    req.headers.set('authorization', 'Bearer $token');
    final res = await req.close();
    final got = <int>[];
    await for (final chunk in res) {
      got.addAll(chunk);
    }
    results['tone'] = {'url': s['url'], 'status': res.statusCode, 'type': res.headers.contentType?.toString(), 'bytes': got.length};
    tone.close();
    expect(res.statusCode, 200);
    expect(got[0] == 0xff && (got[1] & 0xe0) == 0xe0, isTrue);
    expect(got.length, greaterThan(400000)); // 20 s at 192 kb/s ≈ 480 kB
  }, timeout: const Timeout(Duration(minutes: 2)));
}
