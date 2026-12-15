// The platform interface for running plugins. The app (lib/data) talks only
// to these types; how a plugin's JavaScript actually runs is the
// implementation's business:
//   - QuickJsRuntime (lib/core/runtime/quickjs): QuickJS-ng through dart:ffi,
//     one background isolate per plugin. Android, iOS, desktop, tests.
//   - WebWorkerRuntime (lib/core/runtime/web): the browser's JS engine, one
//     module Worker per plugin (web/mygo/plugin_worker.js), storage in
//     IndexedDB, fetch through the relay. See docs/WEB.md.
import 'package:mygo_mobile/core/plugin/manifest.dart';

export 'package:mygo_mobile/core/errors.dart';

/// Something a running plugin wants the app to do or show: 'log',
/// 'signInPrompt' {qr, text}, 'openURL' {url}.
class WorkerEvent {
  WorkerEvent(this.type, this.data);
  final String type;
  final Map<String, dynamic> data;
}

/// Where a plugin's programs run (host.spawn), when it has any: a relay's
/// /api/exec (relay/exec.go), since a phone or a browser can't start them.
class ExecSpec {
  const ExecSpec({required this.relay, this.token = '', this.programs = const []});

  /// The relay's base URL (ends in /); the web app's is its own page.
  final String relay;

  /// Its device token (phones); '' in the browser, whose session cookie
  /// does. Never logged.
  final String token;

  /// The programs the relay has, so host.spawn can answer at once that one
  /// isn't there, as the desktop does.
  final List<String> programs;

  Map<String, Object?> toMap() => {'relay': relay, 'token': token, 'programs': programs};

  static ExecSpec? fromMap(Object? m) {
    if (m is! Map) return null;
    return ExecSpec(
      relay: '${m['relay'] ?? ''}',
      token: '${m['token'] ?? ''}',
      programs: ((m['programs'] as List?) ?? const []).map((e) => '$e').toList(),
    );
  }

  @override
  String toString() => 'ExecSpec($relay, ${programs.join(',')})'; // no token
}

/// What a runtime needs to start a plugin.
class PluginSpec {
  const PluginSpec({required this.dir, required this.dataRoot, required this.language, required this.platform, required this.arch, required this.prelude, this.granted = false, this.exec});
  // The plugin's folder (plugin.json + main) and the folder holding every
  // plugin's data (this one's is dataRoot/<id>): real paths for QuickJS,
  // Store paths ('plugins/<id>', 'plugin-data') in the browser.
  final String dir;
  final String dataRoot;
  final String language; // the listener's, 'zh-CN' or 'en'
  final String platform, arch; // what host.platform / host.arch say
  final String prelude; // assets/js/prelude.js: the JS side of the host API

  /// Whether the listener let it start programs (the desktop's Grant, for a
  /// plugin with the process permission): without it host.spawn throws, in
  /// the desktop's words.
  final bool granted;

  /// Where its programs run; null when nothing here can run them (no relay):
  /// host.spawn then fails with a clear "needs a desktop program" error.
  final ExecSpec? exec;
}

/// A running plugin. Every method is asynchronous and fails with a
/// [PluginError]; nothing about the engine leaks through.
abstract interface class PluginConnection {
  Manifest get manifest;
  Set<String> get exports;
  Map<String, String> get settings;

  /// What the plugin keeps with host.storage under [key], for the keys its
  /// requestHeaders name ({storage:key}; MediaRequests.storageKeys), kept in
  /// step as the plugin changes them. Null for any other key.
  Object? storageValue(String key);
  Stream<WorkerEvent> get events;
  bool can(String method);

  /// Calls an export with JSON-like params; answers its JSON-like result.
  Future<Object?> call(String method, [Object? params, Duration? timeout]);
  Future<void> setSetting(String key, String value);
  Future<void> setLanguage(String lang);
  void close();
}

/// Starts plugins.
abstract interface class PluginRuntime {
  /// A short name for logs and the about box ('QuickJS-ng').
  String get name;
  Future<PluginConnection> start(PluginSpec spec);
}
