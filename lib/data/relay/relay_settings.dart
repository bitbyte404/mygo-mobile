// The relay a phone runs plugins' programs on (host.spawn): its address and
// programs kept in the Store (relay.json), its device token in the system's
// secure storage (Keychain / Android Keystore), never in a file or a log.
//
// In the browser the relay is the page's own server, signed in with its
// session cookie: [RelaySettings.web] there, nothing to set.
import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import 'package:mygo_mobile/core/plugin/programs.dart';
import 'package:mygo_mobile/core/runtime/plugin_runtime.dart' show ExecSpec;
import 'package:mygo_mobile/core/storage/store.dart';

import 'relay_client.dart';
import 'relay_link.dart';

/// Where secrets are kept: the system's secure storage on a phone, memory in tests.
abstract interface class SecretStore {
  Future<String?> read(String key);
  Future<void> write(String key, String value);
  Future<void> delete(String key);
}

class SystemSecretStore implements SecretStore {
  const SystemSecretStore();
  static const _s = FlutterSecureStorage();
  @override
  Future<String?> read(String key) => _s.read(key: key);
  @override
  Future<void> write(String key, String value) => _s.write(key: key, value: value);
  @override
  Future<void> delete(String key) => _s.delete(key: key);
}

class MemorySecretStore implements SecretStore {
  final Map<String, String> values = {};
  @override
  Future<String?> read(String key) async => values[key];
  @override
  Future<void> write(String key, String value) async => values[key] = value;
  @override
  Future<void> delete(String key) async => values.remove(key);
}

/// What testing a relay found.
class RelayCheck {
  const RelayCheck({required this.ok, this.version = '', this.programs = const [], this.error = ''});
  final bool ok;
  final String version;
  final List<String> programs;

  /// Why it failed: 'token' (refused), 'unreachable', 'old' (no programs:
  /// a relay before 0.3.0), or the relay's message.
  final String error;
}

class RelaySettings extends ChangeNotifier {
  RelaySettings({required this.store, required this.secrets, RelayClient Function(Uri url, String token)? client})
      : _client = client ?? ((u, t) => RelayClient(u, token: t)),
        web = null;

  /// The web app's: the page's own relay, already signed in.
  RelaySettings.web(RelayClient this.web)
      : store = null,
        secrets = null,
        _client = ((u, t) => web);

  final Store? store;
  final SecretStore? secrets;
  final RelayClient? web;
  final RelayClient Function(Uri url, String token) _client;

  static const _file = 'relay.json';
  static const _tokenKey = 'mygo.relay.token';

  Uri? url;
  String _token = '';
  List<String> programs = const [];

  /// Whether a relay is set up (on the web: always).
  bool get paired => web != null || (url != null && _token.isNotEmpty);
  Set<String> get programSet => programs.toSet();

  /// The client for it, null when there is none.
  RelayClient? get client => web ?? (paired ? _client(url!, _token) : null);

  /// Where host.spawn runs programs; null when nowhere.
  ExecSpec? get execSpec {
    if (web != null) return ExecSpec(relay: web!.base.toString(), programs: programs);
    if (!paired) return null;
    return ExecSpec(relay: url.toString(), token: _token, programs: programs);
  }

  /// How a plugin's programs can run here.
  ProgramNeeds needs(List<String> process) => programNeeds(process, relayPrograms: paired ? programSet : null);

  Future<void> load() async {
    if (web != null) {
      await refresh();
      return;
    }
    try {
      final m = await store!.readJson(_file);
      if (m is Map) {
        url = normalizeRelayUrl('${m['url'] ?? ''}');
        programs = ((m['programs'] as List?) ?? const []).map((e) => '$e').toList();
      }
      _token = await secrets!.read(_tokenKey) ?? '';
    } catch (e) {
      debugPrint('relay settings: ${e.runtimeType}'); // never the token
    }
    notifyListeners();
  }

  /// Asks [url] whether [token] gets in, and which programs it has.
  Future<RelayCheck> check(Uri url, String token) async {
    try {
      final st = await _client(url, token).status().timeout(const Duration(seconds: 15));
      if (st.tokenRequired && !st.authenticated) return const RelayCheck(ok: false, error: 'token');
      if (st.programs.isEmpty && !versionAtLeast(st.version, '0.3.0')) return RelayCheck(ok: false, version: st.version, error: 'old');
      return RelayCheck(ok: true, version: st.version, programs: st.programs);
    } on RelayError catch (e) {
      return RelayCheck(ok: false, error: e.status == 401 ? 'token' : e.message);
    } catch (e) {
      return const RelayCheck(ok: false, error: 'unreachable');
    }
  }

  /// Keeps a relay that [check] accepted.
  Future<void> save(RelayPairing p, {List<String> programs = const []}) async {
    url = p.url;
    _token = p.token;
    this.programs = programs;
    await secrets!.write(_tokenKey, p.token);
    await store!.writeJson(_file, {'url': p.url.toString(), 'programs': programs});
    notifyListeners();
  }

  Future<void> forget() async {
    url = null;
    _token = '';
    programs = const [];
    await secrets?.delete(_tokenKey);
    await store?.delete(_file);
    notifyListeners();
  }

  /// Reads the relay's programs again (as the app starts), keeping the last
  /// known ones when it can't be reached.
  Future<void> refresh() async {
    final c = client;
    if (c == null) return;
    try {
      final st = await c.status().timeout(const Duration(seconds: 15));
      if (!st.authenticated && st.tokenRequired) return;
      if (listEquals(st.programs, programs)) return;
      programs = st.programs;
      if (web == null) await store!.writeJson(_file, {'url': url.toString(), 'programs': programs});
      notifyListeners();
    } catch (e) {
      debugPrint('relay: can\'t reach it to read its programs (${e.runtimeType})');
    }
  }
}

/// Whether version [v] (such as 0.3.0) is at least [min].
bool versionAtLeast(String v, String min) {
  List<int> parts(String s) => s.split('.').map((x) => int.tryParse(x.replaceAll(RegExp(r'[^0-9].*'), '')) ?? 0).toList();
  final a = parts(v), b = parts(min);
  for (var i = 0; i < 3; i++) {
    final x = i < a.length ? a[i] : 0, y = i < b.length ? b[i] : 0;
    if (x != y) return x > y;
  }
  return true;
}
