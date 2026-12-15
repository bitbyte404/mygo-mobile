// host.spawn on a phone: the program runs on a relay (relay/exec.go), which
// the phone reaches over HTTP, and this is the process object's other half.
// It keeps the desktop's semantics (internal/plugin/host.go spawn): spawn
// answers at once; write/closeStdin/kill act in order; readLine answers the
// next line of stdout or null once it's done; wait answers the exit code (-1
// when killed); errorOutput is the last 8 KiB of stderr, kept here as the
// relay streams it.
//
// What the plugin writes before the program has started goes along with the
// start, so `spawn(); write(x); closeStdin()` is one request.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// The relay's address and token, for one plugin.
class RelayEndpoint {
  RelayEndpoint(this.base, this.token, this.plugin, {HttpClient? client}) : http = client ?? (HttpClient()..connectionTimeout = const Duration(seconds: 20));
  final Uri base; // ends in /
  final String token; // never logged
  final String plugin;
  final HttpClient http;

  Uri url(String path, [Map<String, String>? q]) => base.resolve(path).replace(queryParameters: q);

  void authorize(HttpClientRequest r) {
    if (token.isNotEmpty) r.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
  }

  /// A JSON error the relay answered: its message, as the desktop words it.
  static Future<String> errorOf(HttpClientResponse res) async {
    final text = await utf8.decodeStream(res).timeout(const Duration(seconds: 20), onTimeout: () => '');
    try {
      final j = jsonDecode(text);
      if (j is Map && j['error'] is String) return j['error'] as String;
    } catch (_) {}
    return res.statusCode == 401 ? 'the relay refused this app\'s token: pair it again in Settings' : 'the relay answered ${res.statusCode}';
  }
}

class RelayProcess {
  RelayProcess(this._relay, this.command, this.args) {
    Timer.run(_start); // after the plugin's same-tick writes
  }

  final RelayEndpoint _relay;
  final String command;
  final List<String> args;

  static const tailSize = 8 << 10;

  int pid = 0;
  String? _remote; // the relay's id for it
  final _pendingStdin = StringBuffer();
  bool _closeAfterStart = false;
  bool _stdinClosed = false;
  bool _killed = false;
  bool _requested = false;
  int? _exitCode;
  Object? _failure;
  HttpClientRequest? _request;
  Future<void> _writes = Future.value();
  final List<String> _queued = []; // writes made while the start is in flight
  bool _closeQueued = false;

  final StringBuffer _tailBuf = StringBuffer();
  final List<String> _lines = [];
  bool _linesDone = false;
  final List<Completer<String?>> _readers = [];
  final Completer<int> _exit = Completer<int>();

  bool get exited => _exitCode != null || _failure != null;

  String errorOutput() {
    final s = _tailBuf.toString();
    return s.length <= tailSize ? s : s.substring(s.length - tailSize);
  }

  void _addErr(String d) {
    _tailBuf.write(d);
    if (_tailBuf.length > tailSize * 2) {
      final keep = errorOutput();
      _tailBuf
        ..clear()
        ..write(keep);
    }
  }

  void write(String data) {
    if (_stdinClosed) throw StateError('write |1: file already closed');
    if (data.isEmpty) return;
    if (!_requested) {
      _pendingStdin.write(data);
    } else if (_remote == null) {
      _queued.add(data);
    } else {
      _send(data, false);
    }
  }

  void closeStdin() {
    if (_stdinClosed) throw StateError('close |1: file already closed');
    _stdinClosed = true;
    if (!_requested) {
      _closeAfterStart = true;
    } else if (_remote == null) {
      _closeQueued = true;
    } else {
      _send('', true);
    }
  }

  void kill() {
    if (exited) throw StateError('os: process already finished');
    _killed = true;
    final id = _remote;
    if (!_requested) return; // _start sees it
    if (id == null) {
      // Not started yet as far as we know: dropping the stream kills it there.
      _request?.abort();
      return;
    }
    _post('api/exec/$id/kill', const []).catchError((Object _) {
      _request?.abort();
    });
  }

  Future<String?> readLine() {
    if (_lines.isNotEmpty) return Future.value(_lines.removeAt(0));
    if (_linesDone) return Future.value(null);
    final c = Completer<String?>();
    _readers.add(c);
    return c.future;
  }

  Future<int> wait() => _exit.future;

  /// Ends it with the plugin.
  void close() {
    if (!exited) {
      _killed = true;
      _request?.abort();
    }
  }

  void _line(String l) {
    if (_readers.isNotEmpty) {
      _readers.removeAt(0).complete(l);
    } else {
      _lines.add(l);
    }
  }

  void _endLines() {
    _linesDone = true;
    for (final r in _readers) {
      r.complete(null);
    }
    _readers.clear();
  }

  void _fail(Object why) {
    if (exited) return;
    _failure = why;
    _addErr('$why\n');
    _endLines();
    _exit.completeError(why);
  }

  void _send(String data, bool close) {
    final id = _remote!;
    _writes = _writes.then((_) => _post('api/exec/$id/stdin', utf8.encode(data), close: close)).catchError((Object e) {
      _addErr('stdin: $e\n');
    });
  }

  Future<void> _post(String path, List<int> body, {bool close = false}) async {
    final r = await _relay.http.postUrl(_relay.url(path, close ? {'close': '1'} : null));
    _relay.authorize(r);
    r.add(body);
    final res = await r.close();
    if (res.statusCode >= 400) throw StateError(await RelayEndpoint.errorOf(res));
    await res.drain<void>();
  }

  Future<void> _start() async {
    _requested = true;
    if (_killed) {
      _addErr('signal: killed\n');
      _endLines();
      _exitCode = -1;
      _exit.complete(-1);
      return;
    }
    try {
      final r = await _relay.http.postUrl(_relay.url('api/exec'));
      _request = r;
      _relay.authorize(r);
      r.headers.contentType = ContentType.json;
      r.add(utf8.encode(jsonEncode({
        'plugin': _relay.plugin,
        'command': command,
        'args': args,
        'stdin': _pendingStdin.toString(),
        'closeStdin': _closeAfterStart,
      })));
      final res = await r.close();
      if (res.statusCode != 200) {
        _fail(StateError(await RelayEndpoint.errorOf(res)));
        return;
      }
      await for (final line in res.cast<List<int>>().transform(utf8.decoder).transform(const LineSplitter())) {
        if (line.isEmpty) continue;
        final e = jsonDecode(line) as Map;
        switch (e['t']) {
          case 'start':
            pid = (e['pid'] as num?)?.toInt() ?? 0;
            _remote = '${e['id']}';
            for (final q in _queued) {
              _send(q, false);
            }
            _queued.clear();
            if (_closeQueued) _send('', true);
            if (_killed) kill();
          case 'out':
            _line('${e['l'] ?? ''}');
          case 'err':
            _addErr('${e['d'] ?? ''}');
          case 'exit':
            final code = (e['code'] as num?)?.toInt() ?? 0;
            final why = '${e['reason'] ?? ''}';
            if (why == 'timeout') _addErr('\nthe relay stopped it: it ran longer than the relay allows\n');
            if (why == 'output') _addErr('\nthe relay stopped it: it wrote more than the relay allows\n');
            _endLines();
            _exitCode = code;
            if (!_exit.isCompleted) _exit.complete(code);
            return;
        }
      }
      // The stream ended without an exit: the connection went.
      if (_killed) {
        _endLines();
        _exitCode = -1;
        if (!_exit.isCompleted) _exit.complete(-1);
      } else {
        _fail(StateError('lost the connection to the relay running $command'));
      }
    } catch (e) {
      if (_killed && !exited) {
        _endLines();
        _exitCode = -1;
        if (!_exit.isCompleted) _exit.complete(-1);
        return;
      }
      _fail(StateError('couldn\'t reach the relay to run $command: ${e is StateError ? e.message : e}'));
    }
  }
}

/// One plugin fetch through the relay's /relay (relay.go relay()): the
/// plugin's request in an envelope, the answer's status, URL and headers
/// back in X-Relay-* headers. Answers what PluginHost settles a fetch with.
Future<({Map<String, Object?> value, Uint8List bytes})> relayFetch(
  RelayEndpoint relay, {
  required Uri url,
  required String method,
  required List<List<String>> headers,
  required String redirect,
  Uint8List? body,
}) async {
  final r = await relay.http.postUrl(relay.url('relay', {'plugin': relay.plugin, 'url': url.toString()}));
  relay.authorize(r);
  r.headers.set('X-Relay-Method', method);
  r.headers.set('X-Relay-Headers', base64.encode(utf8.encode(jsonEncode(headers))));
  r.headers.set('X-Relay-Redirect', redirect);
  if (body != null) {
    r.contentLength = body.length;
    r.add(body);
  }
  final res = await r.close().timeout(const Duration(minutes: 10));
  if (res.headers.value('x-relay-error') != null) {
    final msg = await RelayEndpoint.errorOf(res);
    throw StateError(msg.startsWith('webapi:') || msg.startsWith('fetch') ? msg : 'fetch failed: $msg');
  }
  final bb = BytesBuilder(copy: false);
  await for (final chunk in res) {
    bb.add(chunk);
  }
  final list = <List<String>>[];
  final raw = res.headers.value('x-relay-headers');
  if (raw != null) {
    for (final kv in (jsonDecode(utf8.decode(base64.decode(raw))) as List)) {
      list.add([(kv as List)[0].toString(), kv[1].toString()]);
    }
  }
  return (
    value: <String, Object?>{
      'status': int.tryParse(res.headers.value('x-relay-status') ?? '') ?? 200,
      'statusText': res.headers.value('x-relay-status-text') ?? '',
      'headers': list,
      'url': res.headers.value('x-relay-url') ?? url.toString(),
      'redirected': res.headers.value('x-relay-redirected') == '1',
    },
    bytes: bb.takeBytes(),
  );
}
