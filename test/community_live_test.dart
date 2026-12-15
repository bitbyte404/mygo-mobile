// Live: the Plugins page's Community list against GitHub itself, and an
// install from it through the app's installer and runtime. Needs the
// network and the host build of libmygojs (native/build.sh host):
//   MYGOJS_LIB=native/build/host/libmygojs.so flutter test test/community_live_test.dart
// (behind a proxy, add MYGO_HTTP_PROXY=host:port). GitHub allows about ten
// searches a minute without a token.
@Tags(['live'])
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:mygo_mobile/core/runtime/quickjs/quickjs_runtime.dart';
import 'package:mygo_mobile/core/storage/file_store.dart';
import 'package:mygo_mobile/data/plugins/community.dart';
import 'package:mygo_mobile/data/plugins/plugin_icon.dart';
import 'package:mygo_mobile/data/plugins/plugin_manager.dart';

const repo = 'bitbyte404/mygo-music-kugou-lite';

class _ProxyOverrides extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) {
    // A proxy that inspects TLS names its CA in SSL_CERT_FILE, as curl takes it.
    final ca = Platform.environment['SSL_CERT_FILE'];
    if (context == null && ca != null && File(ca).existsSync()) context = SecurityContext(withTrustedRoots: true)..setTrustedCertificates(ca);
    final c = super.createHttpClient(context);
    final proxy = Platform.environment['MYGO_HTTP_PROXY'];
    if (proxy != null && proxy.isNotEmpty) c.findProxy = (_) => 'PROXY $proxy';
    return c;
  }
}

void main() {
  HttpOverrides.global = _ProxyOverrides();
  final client = CommunityClient();

  test('lists the plugins on GitHub, kugou-lite among them', () async {
    final all = await client.fetch('', 1);
    expect(all.listings.length, communityPerPage, reason: 'a full first page');
    expect(all.more, isTrue);
    for (final l in all.listings) {
      expect(l.repo, contains('/'));
      expect(l.avatar, startsWith('https://'));
    }
    final stars = [for (final l in all.listings) l.stars];
    expect(stars, orderedEquals([...stars]..sort((a, b) => b.compareTo(a))), reason: 'the most starred first');

    final found = await client.fetch('kugou', 1);
    final kugou = found.listings.where((l) => l.repo.toLowerCase() == repo).toList();
    expect(kugou, hasLength(1), reason: 'search "kugou": ${found.listings.map((l) => l.repo).toList()}');
    expect(kugou.single.name, 'kugou-lite');
    expect(kugou.single.owner, 'bitbyte404');

    final second = await client.fetch('', 2);
    expect(second.listings, isNotEmpty);
    expect(second.listings.map((l) => l.repo), isNot(contains(all.listings.first.repo)));
  });

  test('installs kugou-lite from the list, which then shows its owner\'s picture', () async {
    final root = Directory.systemTemp.createTempSync('mygo-community-');
    addTearDown(() => root.deleteSync(recursive: true));
    final plugins = PluginManager(
      store: FileStore(root.path),
      prelude: File('assets/js/prelude.js').readAsStringSync(),
      language: 'zh-CN',
      platform: 'android',
      arch: 'arm64',
      runtime: const QuickJsRuntime(),
    );
    addTearDown(plugins.dispose);
    await plugins.init();
    final pending = await plugins.installer.prepareGitHub(repo);
    expect(pending.manifest.id, 'kugou-lite');
    await plugins.commit(pending);
    final p = plugins.byId('kugou-lite')!;
    expect(p.error, isNull);
    expect(p.running, isTrue);
    expect(p.origin?.repo, repo);
    final icon = p.icon;
    if (p.manifest.iconFile == null) {
      expect(icon, const PluginIconUrl('https://avatars.githubusercontent.com/bitbyte404?s=120'));
      final res = await http.get(Uri.parse((icon as PluginIconUrl).url));
      expect(res.statusCode, 200);
      expect(res.headers['content-type'], startsWith('image/'));
    } else {
      expect(await plugins.iconBytes(p), isNotNull);
    }
  });
}
