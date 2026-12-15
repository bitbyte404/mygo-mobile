// The picture on a plugin's card (the desktop's pluginIcon): the icon its
// plugin.json names in its folder; else, for one installed from GitHub, its
// owner's picture; else none, and the card shows the first letter of its name.
import 'dart:typed_data';

import 'package:mygo_mobile/core/plugin/manifest.dart';

import 'installer.dart';

sealed class PluginIconSource {
  const PluginIconSource();
}

/// A file in the plugin's folder, by its path there.
class PluginIconFile extends PluginIconSource {
  const PluginIconFile(this.path);
  final String path;
  @override
  bool operator ==(Object other) => other is PluginIconFile && other.path == path;
  @override
  int get hashCode => path.hashCode;
  @override
  String toString() => 'PluginIconFile($path)';
}

/// A picture on the web: the GitHub owner's.
class PluginIconUrl extends PluginIconSource {
  const PluginIconUrl(this.url);
  final String url;
  @override
  bool operator ==(Object other) => other is PluginIconUrl && other.url == url;
  @override
  int get hashCode => url.hashCode;
  @override
  String toString() => 'PluginIconUrl($url)';
}

/// No picture: the card shows the plugin's monogram.
class PluginIconNone extends PluginIconSource {
  const PluginIconNone();
  @override
  bool operator ==(Object other) => other is PluginIconNone;
  @override
  int get hashCode => 0;
}

/// The picture of a GitHub account, 120 pixels across. The desktop links
/// `github.com/<owner>.png`, which redirects here; this host answers the
/// browser's cross-origin requests too.
String githubAvatarUrl(String owner) => 'https://avatars.githubusercontent.com/${Uri.encodeComponent(owner)}?s=120';

/// What a plugin's card shows for [manifest], installed from [origin].
PluginIconSource pluginIconSource(Manifest manifest, Origin? origin) {
  final file = manifest.iconFile;
  if (file != null) return PluginIconFile(file);
  if (origin != null && origin.kind == 'github') {
    final owner = origin.repo.split('/').first;
    if (owner.isNotEmpty) return PluginIconUrl(githubAvatarUrl(owner));
  }
  return const PluginIconNone();
}

/// The biggest icon file the app reads.
const maxIconBytes = 2 << 20;

/// Whether [bytes] are a PNG, JPEG or WebP picture, the kinds an icon may be.
bool isIconImage(Uint8List bytes) {
  bool at(int i, List<int> sig) {
    if (bytes.length < i + sig.length) return false;
    for (var k = 0; k < sig.length; k++) {
      if (bytes[i + k] != sig[k]) return false;
    }
    return true;
  }

  return at(0, const [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) || // PNG
      at(0, const [0xFF, 0xD8, 0xFF]) || // JPEG
      (at(0, const [0x52, 0x49, 0x46, 0x46]) && at(8, const [0x57, 0x45, 0x42, 0x50])); // RIFF....WEBP
}
