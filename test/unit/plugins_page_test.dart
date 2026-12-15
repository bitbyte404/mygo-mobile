// The Plugins page: a card per plugin with what it asks for under it and the
// setup it needs; the Community tab listing GitHub's plugins, with Install or
// Installed; GitHub's limit said plainly; and a plugin just installed shown
// on Installed.
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mygo_mobile/app/services.dart';
import 'package:mygo_mobile/core/plugin/manifest.dart';
import 'package:mygo_mobile/core/runtime/plugin_runtime.dart';
import 'package:mygo_mobile/core/storage/store.dart';
import 'package:mygo_mobile/data/player/player.dart';
import 'package:mygo_mobile/data/plugins/community.dart';
import 'package:mygo_mobile/data/plugins/installer.dart';
import 'package:mygo_mobile/data/plugins/plugin_manager.dart';
import 'package:mygo_mobile/data/settings/app_state.dart';
import 'package:mygo_mobile/features/plugins/plugin_tile.dart';
import 'package:mygo_mobile/features/plugins/plugins_page.dart';
import 'package:mygo_mobile/ui/ui.dart';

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

class _IdleRuntime implements PluginRuntime {
  @override
  String get name => 'idle';
  @override
  Future<PluginConnection> start(PluginSpec spec) => throw UnimplementedError();
}

Future<void> _services(Future<CommunityPage> Function(String q, int page) fetch, {Future<List<String>?> Function(CommunityListing)? probe}) async {
  final store = _MemStore();
  final app = AppState(store);
  await app.load(deviceLanguage: 'zh-CN');
  final plugins = PluginManager(store: store, prelude: '', language: 'zh-CN', platform: 'android', arch: 'arm64', runtime: _IdleRuntime());
  svc = Services(app: app, plugins: plugins, player: Player(), community: CommunityController(fetch: fetch, probe: probe ?? (_) async => const []));
  final m = Manifest.parse('''{
    "id": "kugou-lite", "name": "Kugou Lite", "version": "1.6.0",
    "permissions": {"network": ["*.kugou.com"]},
    "settings": [{"key": "token", "label": "Token"}]
  }''');
  plugins.plugins.add(InstalledPlugin('plugins/kugou-lite', m, Origin(kind: 'github', repo: 'bitbyte404/mygo-music-kugou-lite'), const {}));
  plugins.noteNeedsSetup('kugou-lite', '');
}

Widget _app() => MaterialApp(
      theme: mgTheme(MgPalette.lightPalette),
      home: const Material(type: MaterialType.transparency, child: PluginsPage(back: false)),
    );

void main() {
  testWidgets('installed: a card with what it reaches and the setup it needs; community: Install or Installed', (tester) async {
    tester.view.physicalSize = const Size(400, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final asked = <String>[];
    await _services((q, page) async {
      asked.add('$q/$page');
      return const CommunityPage([
        CommunityListing(repo: 'bitbyte404/mygo-music-kugou-lite', name: 'kugou-lite', owner: 'bitbyte404', description: 'Kugou', stars: 3),
        CommunityListing(repo: 'someone/mygo-music-radio', name: 'radio', owner: 'someone', stars: 1234),
      ], more: false);
    });
    await tester.pumpWidget(_app());
    await tester.pump();

    expect(find.text('Kugou Lite'), findsOneWidget);
    expect(find.text('bitbyte404/mygo-music-kugou-lite'), findsOneWidget);
    expect(find.text('可访问 *.kugou.com'), findsOneWidget);
    expect(find.text('填写Token后才能使用'), findsOneWidget);
    expect(find.byType(Monogram), findsOneWidget, reason: 'the owner\'s picture loads over the monogram');
    expect(asked, isEmpty, reason: 'GitHub is asked when Community opens');

    await tester.tap(find.text('社区'));
    await tester.pump();
    await tester.pump();
    expect(asked, ['/1']);
    expect(find.text('kugou-lite'), findsOneWidget);
    expect(find.text('radio'), findsOneWidget);
    expect(find.text('1.2k'), findsOneWidget);
    expect(find.text('已安装'), findsWidgets);
    expect(find.byKey(const ValueKey('install-someone/mygo-music-radio')), findsOneWidget);
    expect(find.byKey(const ValueKey('install-bitbyte404/mygo-music-kugou-lite')), findsNothing);

    // A plugin installed shows on Installed, marked.
    showInstalledPlugin('kugou-lite');
    await tester.pump();
    expect(pluginMark.value, 'kugou-lite');
    expect(find.text('可访问 *.kugou.com'), findsOneWidget);
    await tester.pump(const Duration(seconds: 1));
    expect(tester.takeException(), isNull);

    // Changing tab unmarks it.
    await tester.tap(find.text('社区'));
    await tester.pump();
    expect(pluginMark.value, isNull);
    expect(asked, ['/1'], reason: 'the list is kept');
  });

  testWidgets('GitHub\'s limit is said plainly, with Retry', (tester) async {
    var fail = true;
    await _services((q, page) async {
      if (fail) throw CommunityError(CommunityErrorKind.rateLimited, status: 403, resetAt: DateTime.now().add(const Duration(seconds: 30)));
      return const CommunityPage([CommunityListing(repo: 'a/b', name: 'b', owner: 'a')], more: false);
    });
    await tester.pumpWidget(_app());
    await tester.tap(find.text('社区'));
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('GitHub 限制了未登录时的搜索次数'), findsOneWidget);
    fail = false;
    await tester.tap(find.text('重试'));
    await tester.pump();
    await tester.pump();
    expect(find.text('b'), findsOneWidget);
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('the tabs span the page with its margins on both sides (phone); centred and capped on a tablet', (tester) async {
    for (final width in [390.0, 1000.0]) {
      tester.view.physicalSize = Size(width, 900);
      tester.view.devicePixelRatio = 1;
      await _services((q, page) async => const CommunityPage([], more: false));
      await tester.pumpWidget(_app());
      await tester.pump();
      final tabs = tester.getRect(find.byKey(const ValueKey('plugins-tabs')));
      final left = tabs.left, right = width - tabs.right;
      expect((left - right).abs(), lessThan(0.5), reason: 'at $width: left $left, right $right');
      if (width < 600) {
        expect(left, lessThan(32), reason: 'the page\'s own margin');
      } else {
        expect(tabs.width, lessThanOrEqualTo(420));
      }
    }
    tester.view.reset();
  });

  testWidgets('plugins that start programs: a label, the grant, and last in Community', (tester) async {
    tester.view.physicalSize = const Size(400, 1400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await _services(
      (q, page) async => const CommunityPage([
        CommunityListing(repo: 'egoist/mygo-music-youtube-music', name: 'youtube-music', owner: 'egoist', stars: 90),
        CommunityListing(repo: 'someone/mygo-music-radio', name: 'radio', owner: 'someone', stars: 10),
      ], more: false),
      probe: (l) async => l.repo.contains('youtube') ? const ['ffmpeg', 'yt-dlp', '/usr/local/bin/ffmpeg'] : const [],
    );
    final m = Manifest.parse("""{
      "id": "youtube-music", "name": "YouTube Music", "version": "0.1.1",
      "permissions": {"network": ["music.youtube.com"], "process": ["ffmpeg", "yt-dlp", "/opt/homebrew/bin/ffmpeg"]}
    }""");
    svc.plugins.plugins.add(InstalledPlugin('plugins/youtube-music', m, Origin(kind: 'github', repo: 'egoist/mygo-music-youtube-music'), const {}));
    await tester.pumpWidget(_app());
    await tester.pump();
    expect(find.byKey(const ValueKey('needs-programs')), findsOneWidget);
    expect(find.text('要启动的程序：ffmpeg, yt-dlp'), findsOneWidget);
    expect(find.byKey(const ValueKey('grant-youtube-music')), findsOneWidget);
    expect(find.text('手机运行不了程序：先在设置里配对一个中继，再允许它。'), findsOneWidget);

    await tester.tap(find.text('社区'));
    await tester.pump();
    await tester.pump();
    // Radio works on a phone, so it comes first though it has fewer stars.
    final radio = tester.getTopLeft(find.text('radio')).dy;
    final yt = tester.getTopLeft(find.text('youtube-music')).dy;
    expect(radio, lessThan(yt));
    expect(find.text('需要电脑程序'), findsOneWidget);
    await tester.pump(const Duration(seconds: 1));
    expect(tester.takeException(), isNull);
  });
}
