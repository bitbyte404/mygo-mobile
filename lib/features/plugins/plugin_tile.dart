// The square at the start of a plugin's card (the desktop's pluginTile): its
// icon, fading in over its monogram, which stays where there's none or it
// doesn't load.
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:mygo_mobile/app/services.dart';
import 'package:mygo_mobile/data/plugins/plugin_icon.dart';
import 'package:mygo_mobile/data/plugins/plugin_manager.dart';
import 'package:mygo_mobile/ui/ui.dart';

/// The tile's side and corner, as the desktop's.
const pluginTileSize = 40.0;
const _tileRadius = 10.0;

class PluginTile extends StatelessWidget {
  const PluginTile({super.key, required this.plugin, this.size = pluginTileSize});
  final InstalledPlugin plugin;
  final double size;

  @override
  Widget build(BuildContext context) {
    final mono = Monogram(name: plugin.name, id: plugin.id, size: size);
    final r = BorderRadius.circular(_tileRadius * size / pluginTileSize);
    Widget over(ImageProvider image) => ClipRRect(
          borderRadius: r,
          child: SizedBox.square(
            dimension: size,
            child: Image(
              image: image,
              width: size,
              height: size,
              fit: BoxFit.cover,
              gaplessPlayback: true,
              errorBuilder: (_, _, _) => mono,
              frameBuilder: (context, img, frame, sync) {
                if (sync) return img;
                return Stack(fit: StackFit.expand, children: [
                  mono,
                  AnimatedOpacity(opacity: frame == null ? 0 : 1, duration: MgMotion.artFade, curve: Curves.easeOut, child: img),
                ]);
              },
            ),
          ),
        );
    final px = (size * MediaQuery.devicePixelRatioOf(context) * 1.5).round().clamp(48, 360);
    return switch (plugin.icon) {
      PluginIconNone() => mono,
      PluginIconUrl(:final url) => over(ResizeImage.resizeIfNeeded(px, null, MgImages.provider(url, 120))),
      PluginIconFile() => FutureBuilder<Uint8List?>(
          future: svc.plugins.iconBytes(plugin),
          builder: (context, snap) {
            final b = snap.data;
            return b == null ? mono : over(ResizeImage.resizeIfNeeded(px, null, MemoryImage(b)));
          },
        ),
    };
  }
}

/// A plugin's tile without a picture: the first letter of its name on a
/// color of its own, which its id chooses, to stay the same as it's renamed.
class Monogram extends StatelessWidget {
  const Monogram({super.key, required this.name, required this.id, this.size = pluginTileSize});
  final String name, id;
  final double size;

  @override
  Widget build(BuildContext context) {
    final (top, bottom) = monogramColors(id);
    return Container(
      width: size,
      height: size,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(_tileRadius * size / pluginTileSize),
        gradient: LinearGradient(begin: Alignment.topCenter, end: Alignment.bottomCenter, colors: [top, bottom]),
      ),
      child: Text(monogramLetter(name), style: TextStyle(fontSize: size * 0.45, fontWeight: FontWeight.w700, color: Colors.white, height: 1)),
    );
  }
}

/// The first letter of [name], in capitals, or ? for none.
String monogramLetter(String name) {
  final t = name.trim();
  if (t.isEmpty) return '?';
  return String.fromCharCodes(t.runes.take(1)).toUpperCase();
}

/// The monogram's two colors: oklch(0.7 0.14 h) over oklch(0.56 0.16 h+20),
/// h from the FNV-1a hash of [id], as the desktop's.
(Color, Color) monogramColors(String id) {
  // In 32 bits, multiplied in halves so that the browser's doubles stay exact.
  const prime = 0x01000193, mod = 0x100000000;
  var h = 0x811c9dc5;
  for (final b in id.codeUnits) {
    h = (h ^ (b & 0xff)) % mod;
    final lo = h % 0x10000, hi = h ~/ 0x10000;
    h = (lo * prime + ((hi * prime) % 0x10000) * 0x10000) % mod;
  }
  final hue = (h % 360).toDouble();
  return (oklch(0.7, 0.14, hue), oklch(0.56, 0.16, hue + 20));
}

/// An OKLCH color in sRGB.
Color oklch(double l, double c, double hueDeg) {
  final hr = hueDeg * math.pi / 180;
  final a = c * math.cos(hr), b = c * math.sin(hr);
  final l1 = math.pow(l + 0.3963377774 * a + 0.2158037573 * b, 3).toDouble();
  final m1 = math.pow(l - 0.1055613458 * a - 0.0638541728 * b, 3).toDouble();
  final s1 = math.pow(l - 0.0894841775 * a - 1.2914855480 * b, 3).toDouble();
  double gamma(double x) {
    final v = x.clamp(0.0, 1.0);
    return v <= 0.0031308 ? 12.92 * v : 1.055 * math.pow(v, 1 / 2.4) - 0.055;
  }

  return Color.from(
    alpha: 1,
    red: gamma(4.0767416621 * l1 - 3.3077115913 * m1 + 0.2309699292 * s1),
    green: gamma(-1.2684380046 * l1 + 2.6097574011 * m1 - 0.3413193965 * s1),
    blue: gamma(-0.0041960863 * l1 - 0.7034186147 * m1 + 1.7076147010 * s1),
  );
}
