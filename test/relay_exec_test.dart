// host.spawn through a relay, end to end on this machine: a real mygo-relay
// (go build in relay/), a plugin on the app's own runtime (QuickJS via
// libmygojs, host API in Dart), and small stand-in programs. No internet.
// Run: MYGOJS_LIB=native/build/host/libmygojs.so MYGO_RELAY_BIN=/tmp/mygo-relay \
//      flutter test test/relay_exec_test.dart
@Tags(['exec'])
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mygo_mobile/core/runtime/plugin_runtime.dart' show ExecSpec;
import 'package:mygo_mobile/core/runtime/quickjs/plugin_host.dart';

final relayBin = Platform.environment['MYGO_RELAY_BIN'] ?? '/tmp/mygo-relay';

const pluginJs = r'''
async function drain(proc) {
  const lines = [];
  for (let l; (l = await proc.readLine()) !== null; ) lines.push(l);
  return lines;
}
export async function echo({ args }) {
  const p = host.spawn("echoargs", args);
  const lines = await drain(p);
  const code = await p.wait();
  return { lines, code, err: p.errorOutput(), pid: p.pid };
}
export async function cat({ text }) {
  const p = host.spawn("cat2", []);
  p.write(text);
  p.closeStdin();
  const lines = await drain(p);
  return { lines, code: await p.wait() };
}
export async function catLater({ parts }) {
  const p = host.spawn("cat2");
  const got = [];
  for (const x of parts) {
    await new Promise((r) => setTimeout(r, 50));
    p.write(x + "\n");
    got.push(await p.readLine());
  }
  p.closeStdin();
  let closedTwice = "";
  try { p.closeStdin(); } catch (e) { closedTwice = e.message; }
  return { got, end: await p.readLine(), code: await p.wait(), closedTwice };
}
export async function fails() {
  const p = host.spawn("fail3");
  await drain(p);
  return { code: await p.wait(), err: p.errorOutput() };
}
export async function tryspawn({ command }) {
  try {
    host.spawn(command, ["x"]);
    return "started";
  } catch (e) {
    return "threw: " + e.message;
  }
}
export async function kill() {
  const p = host.spawn("sleeper");
  const first = await p.readLine();
  p.kill();
  const code = await p.wait();
  let again = "";
  try { p.kill(); } catch (e) { again = e.message; }
  return { first, code, again };
}
// A program serving on the relay's loopback, as ffmpeg -listen does, and the
// plugin fetching from it: reachable only while it runs.
export async function served({ port }) {
  const p = host.spawn("serve", [String(port)]);
  while (!p.errorOutput().includes("listening")) await new Promise((r) => setTimeout(r, 30));
  const r = await fetch(`http://127.0.0.1:${port}/`);
  const body = await r.text();
  p.kill();
  await p.wait();
  return { status: r.status, body };
}
''';

final programs = {
  'echoargs': "#!/bin/sh\nfor a in \"\$@\"; do printf '%s\\n' \"\$a\"; done\necho done >&2\n",
  'cat2': '#!/bin/sh\nexec cat\n',
  'sleeper': '#!/bin/sh\necho started\nexec sleep 30\n',
  'fail3': "#!/bin/sh\necho 'ERROR: nope' >&2\nexit 3\n",
  'serve': '''#!/bin/sh
exec python3 -c '
import http.server, sys
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200); self.send_header("Content-Type", "text/plain"); self.end_headers(); self.wfile.write(b"from the program")
    def log_message(self, *a): pass
s = http.server.HTTPServer(("127.0.0.1", int(sys.argv[1])), H)
sys.stderr.write("listening\\n"); sys.stderr.flush()
s.serve_forever()
' "\$1"
''',
};

void main() {
  late Directory tmp;
  late Process relay;
  late int port;
  const token = 'test-token-123';
  final logs = <String>[];

  PluginHost makeHost({bool granted = true, bool paired = true, List<String>? relayPrograms}) {
    final h = PluginHost(
      dir: '${tmp.path}/plugin',
      dataRoot: '${tmp.path}/data',
      granted: granted,
      exec: paired ? ExecSpec(relay: 'http://127.0.0.1:$port/', token: token, programs: relayPrograms ?? programs.keys.toList()) : null,
      onEvent: (type, data) => logs.add('$type ${jsonEncode(data)}'),
    );
    h.start();
    return h;
  }

  setUpAll(() async {
    if (!File(relayBin).existsSync()) fail('build the relay first: (cd relay && go build -o $relayBin .)');
    tmp = Directory.systemTemp.createTempSync('mygo-exec-');
    final bin = Directory('${tmp.path}/bin')..createSync();
    programs.forEach((name, src) {
      final f = File('${bin.path}/$name')..writeAsStringSync(src);
      Process.runSync('chmod', ['755', f.path]);
    });
    final manifest = {
      'id': 'exectest',
      'name': 'Exec test',
      'version': '1.0.0',
      'main': 'index.js',
      'permissions': {
        'network': ['example.com'],
        'process': ['echoargs', 'cat2', 'sleeper', 'fail3', 'serve', 'notonrelay'],
      },
    };
    Directory('${tmp.path}/plugin').createSync();
    File('${tmp.path}/plugin/plugin.json').writeAsStringSync(jsonEncode(manifest));
    File('${tmp.path}/plugin/index.js').writeAsStringSync(pluginJs);
    final sock = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    port = sock.port;
    await sock.close();
    relay = await Process.start(relayBin, [], environment: {
      'LISTEN': '127.0.0.1:$port',
      'RELAY_TOKEN': token,
      'RELAY_DATA': '${tmp.path}/relay-data',
      'RELAY_STATIC': '${tmp.path}/none',
      'RELAY_EXEC': programs.keys.join(','),
      'PATH': '${bin.path}:/usr/bin:/bin',
      'RELAY_YTDLP_UPDATE': '0',
    }, includeParentEnvironment: false);
    relay.stderr.transform(utf8.decoder).listen((l) => logs.add('relay: $l'));
    final http = HttpClient();
    for (var i = 0; i < 50; i++) {
      try {
        final r = await (await http.getUrl(Uri.parse('http://127.0.0.1:$port/healthz'))).close();
        await r.drain<void>();
        break;
      } catch (_) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }
    final r = await http.postUrl(Uri.parse('http://127.0.0.1:$port/api/plugins'));
    r.headers.set('authorization', 'Bearer $token');
    r.write(jsonEncode({'kind': 'manifest', 'manifest': manifest}));
    final res = await r.close();
    expect(res.statusCode, 200, reason: await utf8.decodeStream(res));
    PluginHost.preludeSource = File('assets/js/prelude.js').readAsStringSync();
  });

  tearDownAll(() {
    relay.kill();
    tmp.deleteSync(recursive: true);
  });

  test('argv goes as it is, stdout by line, stderr kept, exit code', () async {
    final h = makeHost();
    final args = ['a b', r'; rm -rf / $(id)', "it's", '--x="y"', ''];
    final r = await h.call('echo', {'args': args}) as Map;
    expect(r['lines'], args);
    expect(r['code'], 0);
    expect(r['err'], 'done\n');
    expect(r['pid'], greaterThan(0));
    h.close();
  });

  test('writes before the start go with it; writes after it in order', () async {
    final h = makeHost();
    final r = await h.call('cat', {'text': 'one\ntwo\n'}) as Map;
    expect(r['lines'], ['one', 'two']);
    final r2 = await h.call('catLater', {'parts': ['x', 'y', 'z']}) as Map;
    expect(r2['got'], ['x', 'y', 'z']);
    expect(r2['end'], isNull);
    expect(r2['code'], 0);
    expect(r2['closedTwice'], 'close |1: file already closed');
    h.close();
  });

  test('a failing program: its code and its stderr', () async {
    final h = makeHost();
    final r = await h.call('fails') as Map;
    expect(r['code'], 3);
    expect(r['err'], contains('ERROR: nope'));
    h.close();
  });

  test('kill: wait answers -1, a second kill says it finished', () async {
    final h = makeHost();
    final r = await h.call('kill') as Map;
    expect(r['first'], 'started');
    expect(r['code'], -1);
    expect(r['again'], 'os: process already finished');
    h.close();
  });

  test('the desktop\'s checks, in its words', () async {
    final h = makeHost();
    expect(await h.call('tryspawn', {'command': 'bash'}), "threw: bash isn't one of the programs in the plugin's process permission");
    expect(await h.call('tryspawn', {'command': 'notonrelay'}), contains('executable file not found in \$PATH (the relay doesn\'t have notonrelay)'));
    h.close();
    final ungranted = makeHost(granted: false);
    expect(await ungranted.call('tryspawn', {'command': 'echoargs'}), "threw: the listener hasn't allowed this plugin to start programs");
    ungranted.close();
    final unpaired = makeHost(paired: false);
    expect(await unpaired.call('tryspawn', {'command': 'echoargs'}), allOf(startsWith('threw: exec: "echoargs": executable file not found'), contains('needs a computer')));
    unpaired.close();
  });

  test('what a program serves on the relay is reachable while it runs', () async {
    final sock = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final p = sock.port;
    await sock.close();
    final h = makeHost();
    final r = await h.call('served', {'port': p}) as Map;
    expect(r['status'], 200);
    expect(r['body'], 'from the program');
    h.close();
  }, skip: Process.runSync('which', ['python3']).exitCode != 0 ? 'needs python3' : false);
}
