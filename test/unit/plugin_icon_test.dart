// A plugin's icon (plugin.json "icon", MyGo Music 0.1.26): a picture in its
// folder, or else its GitHub owner's, or else its monogram; as the desktop's
// TestIcon, one that names a file outside the folder shows none.
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mygo_mobile/core/plugin/manifest.dart';
import 'package:mygo_mobile/data/plugins/installer.dart';
import 'package:mygo_mobile/data/plugins/plugin_icon.dart';
import 'package:mygo_mobile/features/plugins/plugin_tile.dart';

Manifest _m(Object? icon) => Manifest.parse(jsonEncode({'id': 'iconic', 'icon': ?icon}));

void main() {
  test('names a file in the plugin\'s folder, or none', () {
    final cases = <Object?, String?>{
      'icon.png': 'icon.png',
      'art/logo.webp': 'art/logo.webp',
      './icon.png': 'icon.png',
      'art/../icon.jpg': 'icon.jpg',
      ' icon.png ': 'icon.png',
      '../other/icon.png': null,
      'art/../../icon.png': null,
      '/etc/icon.png': null,
      'C:\\icon.png': null,
      'https://example.com/icon.png': null,
      '': null,
      42: null,
      null: null,
    };
    cases.forEach((icon, want) => expect(_m(icon).iconFile, want, reason: 'icon $icon'));
  });

  test('round-trips through the runtime\'s copy of plugin.json', () {
    final m = _m('icon.png');
    expect(m.icon, 'icon.png');
    expect(Manifest.parse(jsonEncode(m.toJson())).icon, 'icon.png');
    expect(_m(null).toJson().containsKey('icon'), isFalse);
  });

  test('the card shows the icon, else the GitHub owner\'s picture, else none', () {
    final gh = Origin(kind: 'github', repo: 'bitbyte404/mygo-music-kugou-lite');
    expect(pluginIconSource(_m('icon.png'), gh), const PluginIconFile('icon.png'));
    expect(pluginIconSource(_m(null), gh), const PluginIconUrl('https://avatars.githubusercontent.com/bitbyte404?s=120'));
    expect(pluginIconSource(_m('../x.png'), gh), isA<PluginIconUrl>(), reason: 'one outside the folder is as none');
    expect(pluginIconSource(_m(null), Origin(kind: 'zip')), const PluginIconNone());
    expect(pluginIconSource(_m(null), null), const PluginIconNone());
    expect(pluginIconSource(_m('icon.png'), null), const PluginIconFile('icon.png'));
    expect(pluginIconSource(_m(null), Origin(kind: 'github')), const PluginIconNone(), reason: 'no repository, no owner');
  });

  test('an icon is a PNG, JPEG or WebP', () {
    Uint8List b(List<int> x) => Uint8List.fromList([...x, ...List.filled(16, 0)]);
    expect(isIconImage(b([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])), isTrue);
    expect(isIconImage(b([0xFF, 0xD8, 0xFF, 0xE0])), isTrue);
    expect(isIconImage(b([...ascii.encode('RIFF'), 1, 2, 3, 4, ...ascii.encode('WEBP')])), isTrue);
    expect(isIconImage(b(ascii.encode('<svg xmlns'))), isFalse);
    expect(isIconImage(b([...ascii.encode('RIFF'), 1, 2, 3, 4, ...ascii.encode('WAVE')])), isFalse);
    expect(isIconImage(Uint8List(0)), isFalse);
  });

  test('the monogram: its first letter, on a color its id keeps', () {
    expect(monogramLetter('kugou lite'), 'K');
    expect(monogramLetter('  酷狗'), '酷');
    expect(monogramLetter(''), '?');
    final (a, b) = monogramColors('kugou-lite');
    expect(monogramColors('kugou-lite'), (a, b));
    expect(monogramColors('other'), isNot((a, b)));
    // FNV-1a of "a" is 0xe40c292c: hue 0xe40c292c % 360 = 284.
    final want = oklch(0.7, 0.14, (0xe40c292c % 360).toDouble());
    expect(monogramColors('a').$1, want);
    // oklch(0.7 0.14 h) is a mid, saturated color, not clipped to black or white.
    final hsl = HSLColor.fromColor(a);
    expect(hsl.lightness, inInclusiveRange(0.35, 0.8));
    expect(hsl.saturation, greaterThan(0.3));
  });
}
