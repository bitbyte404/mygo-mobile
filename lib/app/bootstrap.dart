// The composition root: builds the app's long-lived objects in dependency
// order and wires them. Nothing else constructs them (tests build their own).
import 'dart:ui';

import 'package:audio_service/audio_service.dart';
import 'package:flutter/services.dart';
import 'package:mygo_mobile/data/player/player.dart';
import 'package:mygo_mobile/data/plugins/plugin_manager.dart';
import 'package:mygo_mobile/data/relay/relay_client.dart';
import 'package:mygo_mobile/data/relay/relay_settings.dart';
import 'package:mygo_mobile/data/settings/app_state.dart';
import 'package:mygo_mobile/ui/ui.dart';

import 'platform/platform.dart';
import 'services.dart';

/// [relayGate] runs before anything talks to the relay (web only): it gets a
/// session when the relay wants its token.
Future<Services> bootstrap({Future<void> Function(RelayClient relay)? relayGate}) async {
  final bits = await platformBits();
  final relay = bits.relay;
  if (relay != null) {
    if (relayGate != null) await relayGate(relay);
  }
  final app = AppState(bits.store);
  await app.load(deviceLanguage: PlatformDispatcher.instance.locale.toLanguageTag());
  final prelude = await rootBundle.loadString('assets/js/prelude.js');
  // Where plugins' programs run: the web app's own relay, or the one a phone
  // is paired with (its last known programs, read again once the app is up).
  final relaySettings = relay != null ? RelaySettings.web(relay) : RelaySettings(store: bits.store, secrets: const SystemSecretStore());
  await relaySettings.load();

  final player = await AudioService.init(
    builder: () => Player(),
    config: const AudioServiceConfig(
      androidNotificationChannelId: 'io.github.bitbyte404.mygo_mobile.playback',
      androidNotificationChannelName: 'MyGo 音乐',
      androidNotificationOngoing: true,
      androidStopForegroundOnPause: true,
    ),
  );

  final plugins = PluginManager(
    store: bits.store,
    prelude: prelude,
    language: app.language,
    platform: bits.platform,
    arch: bits.arch,
    runtime: bits.runtime,
    github: bits.github,
    registrar: relay,
    relay: relaySettings,
  );
  if (pageParam('clock') == 'legacy') {
    player.legacyClock = true;
  } else {
    player.mediaClock = mediaClock;
  }
  exposeClock(() => player.positionNow);
  final services = Services(app: app, plugins: plugins, player: player, relay: relay, relaySettings: relaySettings)..connectPlayer();
  MgImages.request = (url, px) {
    final r = services.imageRequest(url, px: px);
    return (url: r.url, headers: r.headers.isEmpty ? null : r.headers);
  };
  await plugins.init(activeId: app.activePlugin);
  if (relay == null && relaySettings.paired) {
    final before = relaySettings.programs;
    relaySettings.refresh().then((_) {
      if (relaySettings.programs.join(',') != before.join(',')) plugins.relayChanged();
    });
  }
  return services;
}
