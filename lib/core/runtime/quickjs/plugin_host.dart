// Runs one MyGo Music plugin: its module in a JsEngine, and the host API the
// desktop app gives it (internal/plugin/host.go), done in Dart: storage,
// settings, locales, md5/AES, fetch limited to the network permission,
// timers, the sign-in prompt.
//
// A PluginHost belongs to the isolate that made it. The app runs each in a
// background isolate (plugin_worker.dart); tests may use it directly.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:pointycastle/export.dart' as pc;

import 'package:mygo_mobile/core/errors.dart';
import 'package:mygo_mobile/core/plugin/manifest.dart';
import 'package:mygo_mobile/core/plugin/media_request.dart';
import 'package:mygo_mobile/core/plugin/programs.dart';
import 'package:mygo_mobile/core/runtime/plugin_runtime.dart' show ExecSpec;
import 'package:mygo_mobile/core/storage/file_plugin_data.dart';
import 'package:mygo_mobile/core/storage/plugin_data.dart';

import 'js_engine.dart';
import 'relay_exec.dart';

export 'package:mygo_mobile/core/errors.dart';

/// Something the plugin wants the app to do or show.
typedef HostEvent = void Function(String type, Map<String, dynamic> data);

class PluginHost {
  PluginHost({
    required this.dir,
    required this.dataRoot,
    this.language = 'zh-CN',
    this.platform = '',
    this.arch = '',
    this.onEvent,
    this.granted = false,
    this.exec,
    HttpClient? httpClient,
  }) : _http = httpClient ?? _defaultClient();

  /// The plugin's folder (where plugin.json is), and the folder that holds
  /// every plugin's data: this one's is `dataRoot/<id>`, as on desktop.
  final String dir;
  final String dataRoot;
  String language;
  final String platform;
  final String arch;
  final HostEvent? onEvent;
  final HttpClient _http;

  /// Whether the listener let it start programs (the desktop's Grant).
  final bool granted;

  /// The relay its programs run on (host.spawn), if this app is paired with one.
  final ExecSpec? exec;
  RelayEndpoint? _relay;
  final Map<int, RelayProcess> _procs = {};
  int _nextProc = 1;

  /// Whether its programs run on the relay. Then its fetches go through the
  /// relay too, so the program and the plugin reach the internet from one
  /// place, as on the desktop (an address one hands the other often only
  /// works from where it was asked for); and like the desktop, which lets a
  /// plugin with programs reach 127.0.0.1 and localhost, it reaches the
  /// relay's loopback, where its programs serve.
  bool get viaRelay => exec != null && granted && manifest.process.isNotEmpty;

  static const callTimeout = Duration(seconds: 30);
  static const signInTimeout = Duration(minutes: 5);

  late Manifest manifest;
  late String dataDir;
  late PluginDataStore _data;
  JsEngine? _engine;
  Set<String> exports = {};
  Map<String, String> _locales = {};
  Map<String, dynamic> _storage = {};
  Map<String, String> _settings = {};

  /// The storage keys plugin.json's requestHeaders name: their values are
  /// reported as 'storageValue' events as they change, for the app's own
  /// requests (core/plugin/media_request.dart).
  Set<String> _watched = {};
  final Map<int, Timer> _timers = {};
  final Map<int, Completer<Object?>> _calls = {};
  int _nextCall = 1;
  final _rand = Random.secure();

  static HttpClient _defaultClient() {
    final c = HttpClient()
      ..connectionTimeout = const Duration(seconds: 20)
      ..idleTimeout = const Duration(seconds: 15);
    // Tests behind a proxy set MYGO_HTTP_PROXY=host:port.
    final proxy = Platform.environment['MYGO_HTTP_PROXY'];
    if (proxy != null && proxy.isNotEmpty) c.findProxy = (_) => 'PROXY $proxy';
    return c;
  }

  bool get running => _engine != null && !_engine!.closed;

  /// Reads the plugin and runs its module.
  void start() {
    manifest = Manifest.parse(File('$dir/plugin.json').readAsStringSync(), where: '$dir/plugin.json');
    dataDir = '$dataRoot/${manifest.id}';
    _data = FilePluginData(dataDir);
    _storage = _data.loadStorage();
    _settings = _data.loadSettings();
    _watched = MediaRequests.storageKeys(manifest);
    final ex = exec;
    if (ex != null && ex.relay.isNotEmpty) _relay = RelayEndpoint(Uri.parse(ex.relay), ex.token, manifest.id);
    _loadLocales();
    final source = File('$dir/${manifest.main}').readAsStringSync();
    if (manifest.main.endsWith('.ts')) {
      throw PluginError('', 'TypeScript plugins (${manifest.main}) are not supported on mobile yet');
    }
    final engine = JsEngine(onSend: _onSend);
    _engine = engine;
    try {
      engine.evalScript('prelude.js', preludeSource);
      engine.evalModule(manifest.main, source);
      exports = engine.exportNames().toSet();
    } catch (e) {
      close();
      rethrow;
    }
  }

  /// The prelude's text; the app loads it from its assets, tests from disk.
  static String preludeSource = '';

  void _loadLocales() {
    _locales = {};
    if (language == 'en') return;
    final f = File('$dir/locales/$language.json');
    if (!f.existsSync()) return;
    try {
      final m = jsonDecode(f.readAsStringSync());
      if (m is Map) _locales = m.map((k, v) => MapEntry('$k', '$v'));
    } catch (_) {}
  }

  void setLanguage(String lang) {
    language = lang;
    _loadLocales();
  }

  String t(String text) {
    final tr = _locales[text];
    return tr == null || tr.isEmpty ? text : tr;
  }

  String setting(String key) => _settings[key] ?? '';

  /// The current values of the storage keys requestHeaders name.
  Map<String, Object?> get watchedStorage => {for (final k in _watched) k: _storage[k]};

  void _storageChanged(String key) {
    if (_watched.contains(key)) onEvent?.call('storageValue', {'key': key, 'value': _storage[key]});
  }
  Map<String, String> get settings => Map.unmodifiable(_settings);

  /// Keeps the setting, and tells a running plugin through setSetting if it
  /// exports that, as the desktop does.
  Future<void> setSetting(String key, String value) async {
    _settings[key] = value;
    _data.saveSettings(_settings);
    if (running && exports.contains('setSetting')) {
      await call('setSetting', {'key': key, 'value': value});
    }
  }

  /// Calls an export with one object of parameters (or none) and answers
  /// what it returned, decoded from JSON. Throws a [PluginError].
  Future<Object?> call(String method, [Object? params, Duration? timeout]) {
    final engine = _engine;
    if (engine == null || engine.closed) return Future.error(PluginError('', 'the plugin stopped; try again'));
    if (!exports.contains(method)) return Future.error(PluginError(PluginError.unsupported, ''));
    final id = _nextCall++;
    final c = Completer<Object?>();
    _calls[id] = c;
    try {
      engine.callGlobal('__mg_call', jsonEncode({'id': id, 'method': method, 'params': params}));
    } on JsError catch (e) {
      // An interrupt: the plugin ran too long without letting go.
      _calls.remove(id);
      _log('error', '$method: $e');
      if (e.message.contains('interrupted')) _restart();
      return Future.error(PluginError('', e.message));
    }
    final limit = timeout ?? (method == 'signIn' ? signInTimeout : callTimeout);
    return c.future.timeout(limit, onTimeout: () {
      _calls.remove(id);
      throw PluginError('', 'the plugin didn\'t answer $method in time');
    });
  }

  void _restart() {
    _log('warn', 'stuck; restarting it');
    close();
    try {
      start();
    } catch (e) {
      _log('error', 'restart failed: $e');
    }
  }

  void close() {
    for (final p in _procs.values) {
      p.close();
    }
    _procs.clear();
    for (final t in _timers.values) {
      t.cancel();
    }
    _timers.clear();
    for (final c in _calls.values) {
      if (!c.isCompleted) c.completeError(PluginError('', 'the plugin stopped'));
    }
    _calls.clear();
    _engine?.close();
    _engine = null;
  }

  void _log(String level, String msg) {
    onEvent?.call('log', {'level': level, 'msg': msg, 'plugin': _idOrDir});
  }

  String get _idOrDir {
    try {
      return manifest.id;
    } catch (_) {
      return dir;
    }
  }

  // Runs JS from an event (a timer, a fetch's answer), reporting what it throws.
  void _enter(String fn, Map<String, dynamic> msg, [Uint8List? bytes]) {
    final engine = _engine;
    if (engine == null || engine.closed) return;
    try {
      engine.callGlobal(fn, jsonEncode(msg), bytes);
    } on JsError catch (e) {
      _log('error', e.message);
      if (e.message.contains('interrupted')) _restart();
    }
  }

  Object? _onSend(String op, String json, Uint8List? bytes) {
    final Map<String, dynamic> a = json.isEmpty ? const {} : (jsonDecode(json) as Map).cast<String, dynamic>();
    switch (op) {
      case 'result':
        final c = _calls.remove(a['id']);
        if (c != null && !c.isCompleted) {
          if (a['ok'] == true) {
            c.complete(a['value']);
          } else {
            c.completeError(PluginError('${a['code'] ?? ''}', '${a['message'] ?? ''}'));
          }
        }
        return jsUndefined;
      case 'info':
        return {
          'platform': platform.isNotEmpty ? platform : Platform.operatingSystem,
          'arch': arch.isNotEmpty ? arch : _arch(),
          'dir': dir,
          'dataDir': dataDir,
        };
      case 'log':
        _log('${a['level']}', '${a['msg']}');
        return jsUndefined;
      case 'storage.get':
        final k = '${a['key']}';
        return _storage.containsKey(k) ? _storage[k] : jsUndefined;
      case 'storage.set':
        _storage['${a['key']}'] = a['value'];
        _data.saveStorage(_storage);
        _storageChanged('${a['key']}');
        return jsUndefined;
      case 'storage.remove':
        _storage.remove('${a['key']}');
        _data.saveStorage(_storage);
        _storageChanged('${a['key']}');
        return jsUndefined;
      case 'setting':
        return setting('${a['key']}');
      case 't':
        return t('${a['text']}');
      case 'language':
        return language;
      case 'md5':
        return crypto.md5.convert(utf8.encode('${a['text']}')).toString();
      case 'aesEcbEncrypt':
        return _hex(aesEcbPkcs7(utf8.encode('${a['key']}'), utf8.encode('${a['text']}')));
      case 'random':
        final n = (a['n'] as num).toInt();
        if (n > 65536) throw JsError('getRandomValues: at most 65536 bytes');
        return List<int>.generate(n, (_) => _rand.nextInt(256));
      case 'removeDataDir':
        final name = '${a['name']}';
        final norm = Uri.file(name).normalizePath().toFilePath();
        if (name.isEmpty || norm == '.' || norm.startsWith('..') || norm.startsWith('/') || name.contains('..')) {
          throw JsError('not a folder of the plugin\'s data: $name');
        }
        _data.removeDir(norm);
        return jsUndefined;
      case 'openURL':
        final u = Uri.tryParse('${a['url']}');
        if (u == null || (u.scheme != 'http' && u.scheme != 'https')) throw JsError('not a web address: ${a['url']}');
        onEvent?.call('openURL', {'url': '${a['url']}', 'plugin': manifest.id});
        return jsUndefined;
      case 'signInPrompt':
        onEvent?.call('signInPrompt', {'qr': '${a['qr'] ?? ''}', 'text': '${a['text'] ?? ''}', 'plugin': manifest.id});
        return jsUndefined;
      case 'timer':
        final id = (a['id'] as num).toInt();
        final ms = Duration(milliseconds: (a['ms'] as num).toInt());
        _timers[id]?.cancel();
        if (a['repeat'] == true) {
          _timers[id] = Timer.periodic(ms.inMilliseconds < 1 ? const Duration(milliseconds: 1) : ms,
              (_) => _enter('__mg_timer', {'id': id}));
        } else {
          _timers[id] = Timer(ms, () {
            _timers.remove(id);
            _enter('__mg_timer', {'id': id});
          });
        }
        return jsUndefined;
      case 'clearTimer':
        _timers.remove((a['id'] as num).toInt())?.cancel();
        return jsUndefined;
      case 'fetch':
        if (manifest.network.isEmpty && !viaRelay) throw JsError('fetch: the plugin has no network permission');
        final u = Uri.tryParse('${a['url']}');
        if (u == null || (u.scheme != 'http' && u.scheme != 'https')) throw JsError('fetch: not a web address: ${a['url']}');
        if (!_fetchAllowed(u.host)) throw JsError('webapi: host ${u.host.toLowerCase()} is not allowed');
        if (viaRelay && _relay != null) {
          _fetchViaRelay((a['id'] as num).toInt(), u, a, bytes);
        } else {
          _fetch((a['id'] as num).toInt(), a, bytes);
        }
        return jsUndefined;
      case 'spawn':
        return _spawn('${a['command']}', ((a['args'] as List?) ?? const []).map((e) => '$e').toList());
      case 'spawn.err':
        return _proc(a).errorOutput();
      case 'spawn.pid':
        return _proc(a).pid;
      case 'spawn.write':
        _guard(() => _proc(a).write('${a['data']}'));
        return jsUndefined;
      case 'spawn.closeStdin':
        _guard(() => _proc(a).closeStdin());
        return jsUndefined;
      case 'spawn.kill':
        _guard(() => _proc(a).kill());
        return jsUndefined;
      case 'spawn.readLine':
        final id = (a['id'] as num).toInt();
        _proc(a).readLine().then((l) => _settle(id, true, l), onError: (Object e) => _settle(id, false, null, error: _msg(e)));
        return jsUndefined;
      case 'spawn.wait':
        final id = (a['id'] as num).toInt();
        _proc(a).wait().then((code) => _settle(id, true, code), onError: (Object e) => _settle(id, false, null, error: _msg(e)));
        return jsUndefined;
      case 'waitForRedirect':
        _waitForRedirect((a['id'] as num).toInt(), (a['opts'] as Map?)?.cast<String, dynamic>() ?? {});
        return jsUndefined;
      case 'webSignIn':
        final id = (a['id'] as num).toInt();
        scheduleMicrotask(() => _settle(id, false, null, error: 'host.webSignIn isn\'t available in the mobile app yet'));
        return jsUndefined;
    }
    throw JsError('unknown host call: $op');
  }

  bool _fetchAllowed(String host) {
    if (hostAllowed(manifest.network, host)) return true;
    final h = host.toLowerCase();
    return viaRelay && (h == '127.0.0.1' || h == 'localhost' || h == '::1' || h == '[::1]');
  }

  RelayProcess _proc(Map<String, dynamic> a) {
    final p = _procs[(a['proc'] as num?)?.toInt()];
    if (p == null) throw JsError('os: process already finished');
    return p;
  }

  static String _msg(Object e) => e is StateError ? e.message : '$e';

  static void _guard(void Function() f) {
    try {
      f();
    } on StateError catch (e) {
      throw JsError(e.message);
    }
  }

  /// host.spawn, checked as the desktop checks it (the process permission,
  /// the listener's grant, the program declared), then run on the relay. A
  /// program nothing here can run fails at once, as a missing one does on the
  /// desktop, saying what it needs.
  Map<String, Object?> _spawn(String command, List<String> args) {
    if (manifest.process.isEmpty) throw JsError('spawn needs the process permission');
    if (!granted) throw JsError('the listener hasn\'t allowed this plugin to start programs');
    final resolved = resolveSpawnCommand(dir, command);
    if (!programsAllow(manifest.process, dir, resolved)) {
      throw JsError('$command isn\'t one of the programs in the plugin\'s process permission');
    }
    final name = resolved.split('/').last;
    final missing = resolved.contains('/') ? 'fork/exec $resolved: no such file or directory' : 'exec: "$resolved": executable file not found in \$PATH';
    final relay = _relay;
    final ex = exec;
    if (relay == null || ex == null) {
      throw JsError('$missing (a phone can\'t start programs: $name needs a computer, or a relay paired in Settings that has it)');
    }
    // A helper in the plugin's own folder never runs on the relay.
    if (resolved.startsWith('$dir/') || !ex.programs.contains(name)) {
      throw JsError('$missing (the relay doesn\'t have $name)');
    }
    // Ended ones are kept for their errorOutput, the last few of them.
    final ended = [for (final e in _procs.entries) if (e.value.exited) e.key];
    for (final k in ended.take(ended.length > 32 ? ended.length - 32 : 0)) {
      _procs.remove(k);
    }
    final id = _nextProc++;
    // Absolute paths go as the plugin gave them: the relay knows where it keeps its programs.
    _procs[id] = RelayProcess(relay, command.startsWith('/') ? resolved : command, args);
    return {'id': id};
  }

  Future<void> _fetchViaRelay(int id, Uri url, Map<String, dynamic> req, Uint8List? body) async {
    try {
      final headers = ((req['headers'] as List?) ?? []).map((e) => [(e as List)[0].toString(), e[1].toString()]).toList();
      final r = await relayFetch(_relay!, url: url, method: '${req['method'] ?? 'GET'}', headers: headers, redirect: '${req['redirect'] ?? 'follow'}', body: body);
      _settle(id, true, r.value, bytes: r.bytes);
    } catch (e) {
      final m = _msg(e).replaceFirst('Exception: ', '');
      _settle(id, false, null, error: m.startsWith('fetch') || m.startsWith('webapi') ? m : 'fetch failed: $m');
    }
  }

  static String _arch() {
    final v = Platform.version.toLowerCase();
    if (v.contains('arm64')) return 'arm64';
    if (v.contains('x64')) return 'amd64';
    if (v.contains('arm')) return 'arm';
    return 'unknown';
  }

  void _settle(int id, bool ok, Object? value, {String? error, Uint8List? bytes}) {
    _enter('__mg_settle', {'id': id, 'ok': ok, 'value': value, 'error': error}, bytes);
  }

  Future<void> _fetch(int id, Map<String, dynamic> req, Uint8List? body) async {
    try {
      var uri = Uri.parse('${req['url']}');
      var method = '${req['method'] ?? 'GET'}';
      final redirect = '${req['redirect'] ?? 'follow'}';
      final headers = ((req['headers'] as List?) ?? []).map((e) => [(e as List)[0].toString(), e[1].toString()]).toList();
      var redirected = false;
      for (var hop = 0;; hop++) {
        if (!hostAllowed(manifest.network, uri.host)) {
          throw Exception('webapi: host ${uri.host.toLowerCase()} is not allowed');
        }
        final r = await _http.openUrl(method, uri);
        r.followRedirects = false;
        for (final h in headers) {
          if (h[0] == 'content-length' || h[0] == 'host') continue;
          r.headers.add(h[0], h[1], preserveHeaderCase: true);
        }
        if (body != null) {
          r.contentLength = body.length;
          r.add(body);
        }
        final res = await r.close().timeout(const Duration(minutes: 10));
        final loc = res.headers.value('location');
        if (redirect != 'manual' && const [301, 302, 303, 307, 308].contains(res.statusCode) && loc != null) {
          await res.drain<void>();
          if (redirect == 'error') throw Exception('fetch: redirect not allowed');
          if (hop >= 20) throw Exception('fetch: too many redirects');
          uri = uri.resolve(loc);
          redirected = true;
          if (res.statusCode == 303 || ((res.statusCode == 301 || res.statusCode == 302) && method == 'POST')) {
            method = 'GET';
            body = null;
            headers.removeWhere((h) => h[0] == 'content-type');
          }
          continue;
        }
        final bb = BytesBuilder(copy: false);
        await for (final chunk in res) {
          bb.add(chunk);
        }
        final out = <List<String>>[];
        res.headers.forEach((name, values) {
          for (final v in values) {
            out.add([name, v]);
          }
        });
        _settle(id, true, {
          'status': res.statusCode,
          'statusText': res.reasonPhrase,
          'headers': out,
          'url': uri.toString(),
          'redirected': redirected,
        }, bytes: bb.takeBytes());
        return;
      }
    } catch (e) {
      _settle(id, false, null, error: 'fetch failed: ${e.toString().replaceFirst('Exception: ', '')}');
    }
  }

  Future<void> _waitForRedirect(int id, Map<String, dynamic> o) async {
    if (manifest.network.isEmpty) {
      _settle(id, false, null, error: 'waitForRedirect needs the network permission');
      return;
    }
    HttpServer? srv;
    try {
      final port = (o['port'] as num?)?.toInt() ?? 0;
      final path = '${o['path'] ?? ''}';
      final page = '${o['page'] ?? ''}'.isEmpty ? "You're signed in. You can close this page." : '${o['page']}';
      final wait = Duration(milliseconds: (o['timeout'] as num?)?.toInt() ?? signInTimeout.inMilliseconds);
      srv = await HttpServer.bind(InternetAddress.loopbackIPv4, port);
      final got = Completer<Map<String, String>>();
      srv.listen((req) {
        if (path.isNotEmpty && req.uri.path != path) {
          req.response.statusCode = 404;
          req.response.close();
          return;
        }
        req.response.headers.contentType = ContentType('text', 'plain', charset: 'utf-8');
        req.response.write(page);
        req.response.close();
        if (!got.isCompleted) got.complete(req.uri.queryParameters);
      });
      final q = await got.future.timeout(wait);
      _settle(id, true, q);
    } on TimeoutException {
      _settle(id, false, null, error: 'timed out waiting for the sign-in to come back');
    } catch (e) {
      _settle(id, false, null, error: '$e');
    } finally {
      await srv?.close(force: true);
    }
  }
}

String _hex(List<int> b) => b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

/// AES-ECB with PKCS#7 padding, as host.crypto.aesEcbEncrypt does on desktop.
Uint8List aesEcbPkcs7(List<int> key, List<int> text) {
  if (key.length != 16 && key.length != 24 && key.length != 32) {
    throw JsError('crypto/aes: invalid key size ${key.length}');
  }
  final pad = 16 - text.length % 16;
  final input = Uint8List(text.length + pad)
    ..setAll(0, text)
    ..fillRange(text.length, text.length + pad, pad);
  final aes = pc.AESEngine()..init(true, pc.KeyParameter(Uint8List.fromList(key)));
  final out = Uint8List(input.length);
  for (var i = 0; i < input.length; i += 16) {
    aes.processBlock(input, i, out, i);
  }
  return out;
}
