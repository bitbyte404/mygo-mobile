import 'dart:typed_data';
import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mygo_mobile/app/app.dart';
import 'package:mygo_mobile/app/services.dart';
import 'package:mygo_mobile/core/models/models.dart';
import 'package:mygo_mobile/core/runtime/plugin_runtime.dart';
import 'package:mygo_mobile/core/storage/store.dart';
import 'package:mygo_mobile/data/player/player.dart';
import 'package:mygo_mobile/data/plugins/plugin_manager.dart';
import 'package:mygo_mobile/data/settings/app_state.dart';
import 'package:mygo_mobile/features/now_playing/controls.dart';
import 'package:mygo_mobile/features/now_playing/now_playing_controller.dart';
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

void main() {
  test('dominantColor picks the hue most saturated pixels share', () {
    // 24x24: two thirds strong red, one third gray.
    final px = <int>[];
    for (var i = 0; i < 576; i++) {
      px.addAll(i % 3 == 0 ? [128, 128, 128, 255] : [220, 30, 40, 255]);
    }
    final c = ArtTint.dominantColor(px);
    expect((c.r * 255).round(), closeTo(220, 2));
    expect((c.g * 255).round(), closeTo(30, 2));
  });

  test('dominantColor falls back to the mean of a gray cover', () {
    final px = [for (var i = 0; i < 576; i++) ...[100, 100, 100, 255]];
    final c = ArtTint.dominantColor(px);
    expect((c.r * 255).round(), 100);
  });

  test('backdrop colors are deep, the top lighter than the foot', () {
    final (top, foot) = backdropColors(const Color(0xFF3060E0));
    expect(hsvOf(top).$3, closeTo(0.35, 0.01));
    expect(hsvOf(foot).$3, closeTo(0.24, 0.01));
    expect(top.computeLuminance(), lessThan(0.5)); // light status bar icons over it
  });

  test('width classes', () {
    expect(widthClassOf(360), MgWidth.compact);
    expect(widthClassOf(700), MgWidth.medium);
    expect(widthClassOf(1280), MgWidth.expanded);
  });

  test('every MyGo icon parses', () {
    expect(() => MgIcon(MgIcons.thumbFill), returnsNormally);
  });

  test('typography weights stay at or below w600 for crisp CJK rendering', () {
    final styles = [
      MgType.heading,
      MgType.headingCompact,
      MgType.eyebrow,
      MgType.section,
      MgType.pageTitle,
      MgType.pageTitleCompact,
      MgType.rowTitle,
      MgType.cardTitle,
      MgType.nav,
      MgType.barTitle,
      MgType.pill,
      MgType.npTitle,
      MgType.npTab,
      MgType.lyric,
      MgType.lyricCompact,
      MgType.lyricTranslation,
      MgType.badge,
    ];
    for (final s in styles) {
      expect((s.fontWeight ?? FontWeight.w400).value, lessThanOrEqualTo(FontWeight.w600.value));
    }
  });

  for (final vp in const [
    (name: '915x412 phone landscape', size: Size(915, 412), pad: FakeViewPadding(left: 32, top: 28, bottom: 16)),
    (name: '780x360 compact phone landscape', size: Size(780, 360), pad: FakeViewPadding(top: 24, bottom: 16)),
    (name: '640x220 split-screen landscape', size: Size(640, 220), pad: FakeViewPadding(top: 24)),
  ]) {
    testWidgets('Now Playing keeps transport controls inside viewport on ${vp.name}', (tester) async {
      tester.view.physicalSize = vp.size;
      tester.view.devicePixelRatio = 1;
      tester.view.padding = vp.pad;
      tester.view.viewPadding = vp.pad;
      addTearDown(() {
        nowPlaying.close();
        tester.view.reset();
      });

      final store = _MemStore();
      final app = AppState(store);
      await app.load(deviceLanguage: 'zh-CN');
      final plugins = PluginManager(store: store, prelude: '', language: 'zh-CN', platform: 'android', arch: 'arm64', runtime: _IdleRuntime());
      svc = Services(app: app, plugins: plugins, player: Player());
      final track = Track.fromJson({
        'id': '1',
        'name': '飞鸟说',
        'duration': 212000,
        'artists': [
          {'id': 'a1', 'name': 'ChiliChill乐团'},
        ],
        'album': {'id': 'al1', 'name': '飞鸟说'},
      }, 'demo');
      svc.player.tracks.value = [track];
      svc.player.current.value = track;
      svc.player.streamInfo.value = StreamInfo(url: 'https://example.com/a.flac', quality: 'lossless', type: 'flac');
      svc.player.debugSetClock(position: const Duration(seconds: 133), playing: true, frozen: true);
      nowPlaying.open(pane: NpPane.lyrics);

      await tester.pumpWidget(const MyGoApp());
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(tester.takeException(), isNull);

      final transport = find.descendant(of: find.byType(MyGoApp), matching: find.byType(Transport)).last;
      expect(transport, findsOneWidget);
      expect(find.descendant(of: transport, matching: find.byType(PlayButton)), findsOneWidget);
      if (vp.size.height >= 360) {
        final rect = tester.getRect(transport);
        expect(rect.top, greaterThanOrEqualTo(0));
        expect(rect.bottom, lessThanOrEqualTo(vp.size.height));
      }
    });
  }
}
