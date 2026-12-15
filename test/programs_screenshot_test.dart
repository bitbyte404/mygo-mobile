// Screenshots of what the app shows of plugins that start programs: the
// Plugins page (label, grant, tabs), the Community list (labels, order) and
// Settings → Relay, on a phone, rendered to screenshots/programs-*.png.
//   flutter test test/programs_screenshot_test.dart
@Tags(['screenshots'])
library;

import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mygo_mobile/app/services.dart';
import 'package:mygo_mobile/core/plugin/manifest.dart';
import 'package:mygo_mobile/core/runtime/plugin_runtime.dart';
import 'package:mygo_mobile/core/storage/store.dart';
import 'package:mygo_mobile/data/player/player.dart';
import 'package:mygo_mobile/data/plugins/community.dart';
import 'package:mygo_mobile/data/plugins/installer.dart';
import 'package:mygo_mobile/data/plugins/plugin_manager.dart';
import 'package:mygo_mobile/data/relay/relay_link.dart';
import 'package:mygo_mobile/data/relay/relay_settings.dart';
import 'package:mygo_mobile/data/settings/app_state.dart';
import 'package:mygo_mobile/features/plugins/plugins_page.dart';
import 'package:mygo_mobile/features/settings/settings_page.dart';
import 'package:mygo_mobile/ui/ui.dart';

const fontDir = String.fromEnvironment('CJK_FONT_DIR', defaultValue: '/workspace/work/tools/fonts');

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

void main() {
  testWidgets('programs screenshots', (tester) async {
    tester.view.physicalSize = const Size(1170, 2532);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    final store = _MemStore();
    late RelaySettings relay;
    await tester.runAsync(() async {
      final f = FontLoader('Roboto');
      for (final w in ['Regular', 'Medium', 'Bold']) {
        f.addFont(Future.value(ByteData.sublistView(File('$fontDir/NotoSansSC-$w.otf').readAsBytesSync())));
      }
      await f.load();
    });
    final app = AppState(store);
    await app.load(deviceLanguage: 'zh-CN');
    relay = RelaySettings(store: store, secrets: MemorySecretStore());
    final plugins = PluginManager(store: store, prelude: '', language: 'zh-CN', platform: 'android', arch: 'arm64', runtime: _IdleRuntime(), relay: relay);
    svc = Services(
      app: app,
      plugins: plugins,
      player: Player(),
      relaySettings: relay,
      community: CommunityController(
        fetch: (q, page) async => const CommunityPage([
          CommunityListing(repo: 'egoist/mygo-music-youtube-music', name: 'youtube-music', owner: 'egoist', description: 'YouTube Music for MyGo Music', stars: 120),
          CommunityListing(repo: 'bitbyte404/mygo-music-kugou-lite', name: 'kugou-lite', owner: 'bitbyte404', description: '酷狗音乐（概念版）', stars: 40),
          CommunityListing(repo: 'someone/mygo-music-radio', name: 'radio', owner: 'someone', description: 'Internet radio', stars: 12),
        ], more: false),
        probe: (l) async => l.repo.contains('youtube') ? const ['ffmpeg', 'yt-dlp'] : const [],
      ),
    );
    plugins.plugins.add(InstalledPlugin(
        'plugins/youtube-music',
        Manifest.parse('{"id":"youtube-music","name":"YouTube Music","version":"0.1.1","permissions":{"network":["music.youtube.com","s.youtube.com"],"process":["ffmpeg","yt-dlp","/opt/homebrew/bin/ffmpeg"]}}'),
        Origin(kind: 'github', repo: 'egoist/mygo-music-youtube-music'),
        const {}));
    final key = GlobalKey();
    Future<void> shot(String name, Widget home) async {
      await tester.pumpWidget(RepaintBoundary(
        key: key,
        child: MaterialApp(theme: mgTheme(MgPalette.lightPalette), debugShowCheckedModeBanner: false, home: Material(type: MaterialType.transparency, child: home)),
      ));
      for (var i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 200));
      }
      await tester.runAsync(() async {
        final ro = key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
        final img = await ro.toImage(pixelRatio: 3);
        final bytes = await img.toByteData(format: ui.ImageByteFormat.png);
        File('screenshots/$name.png').writeAsBytesSync(bytes!.buffer.asUint8List());
      });
    }

    await shot('programs-1-installed', const PluginsPage(back: false));
    await tester.tap(find.text('社区'));
    await tester.pump();
    await tester.pump();
    await shot('programs-2-community', const PluginsPage(back: false, community: true));
    await shot('programs-3-settings', const SettingsPage(back: false));
    await tester.runAsync(() => relay.save(RelayPairing(Uri.parse('https://mg.example.com/'), 'mgd1.x.y'), programs: const ['ffmpeg', 'ffprobe', 'yt-dlp']));
    await shot('programs-4-installed-relay', const PluginsPage(back: false));
    await shot('programs-5-community-relay', const PluginsPage(back: false, community: true));
    expect(tester.takeException(), isNull);
  });
}
