// Settings → the relay that runs plugins' programs.
//   Phone: pair by hand (address + device token, or a pasted pairing link),
//   test the connection, unpair. A scanned or tapped mygo-music://relay link
//   lands in [pairFromLink].
//   Web: the page's own server is the relay; it shows a QR code and a link
//   that pair the phone app with it.
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:qr_flutter/qr_flutter.dart';

import 'package:mygo_mobile/app/app.dart' show navigatorKey;
import 'package:mygo_mobile/app/services.dart';
import 'package:mygo_mobile/data/relay/relay_link.dart';
import 'package:mygo_mobile/data/relay/relay_settings.dart';
import 'package:mygo_mobile/l10n/strings.dart';
import 'package:mygo_mobile/ui/ui.dart';

/// Why a relay check failed, in the listener's words.
String relayCheckText(RelayCheck c, S s) {
  if (c.ok) return s['relayOk'].replaceAll('{version}', c.version).replaceAll('{programs}', c.programs.isEmpty ? s['none'] : c.programs.join(', '));
  return switch (c.error) {
    'token' => s['relayErrToken'],
    'unreachable' => s['relayErrUnreachable'],
    'old' => s['relayErrOld'].replaceAll('{version}', c.version.isEmpty ? '?' : c.version),
    _ => c.error,
  };
}

/// Pairs with what [p] names after checking it, and starts plugins with
/// programs over with it. Answers the check.
Future<RelayCheck> pairWith(RelayPairing p) async {
  final r = svc.relaySettings;
  final c = await r.check(p.url, p.token);
  if (!c.ok) return c;
  await r.save(p, programs: c.programs);
  await svc.plugins.relayChanged();
  return c;
}

/// A mygo-music://relay link (scanned with the camera, or tapped): asks the
/// listener, then pairs. Null for a link that isn't one.
Future<void>? pairFromLink(Uri uri) {
  if (uri.scheme != 'mygo-music' || uri.host != 'relay') return null;
  return () async {
    final s = svc.s;
    final ctx = navigatorKey.currentState?.overlay?.context;
    final p = parseRelayLink(uri.toString());
    if (ctx == null) return;
    if (p == null) {
      toast(ctx, s['relayErrInput']);
      return;
    }
    final yes = await showMgConfirm(ctx, title: s['relayPairAsk'], message: s['relayPairAskBody'].replaceAll('{host}', p.url.host), ok: s['pair'], cancel: s['cancel']);
    if (!yes) return;
    final c = await pairWith(p);
    final now = navigatorKey.currentState?.overlay?.context;
    if (now != null && now.mounted) toast(now, c.ok ? s['relayPaired'].replaceAll('{host}', p.url.host) : relayCheckText(c, s), duration: Duration(seconds: c.ok ? 3 : 6));
  }();
}

/// The phone's: where its plugins' programs run.
class RelaySection extends StatefulWidget {
  const RelaySection({super.key});

  @override
  State<RelaySection> createState() => _RelaySectionState();
}

class _RelaySectionState extends State<RelaySection> {
  late final _url = TextEditingController(text: svc.relaySettings.url?.toString() ?? '');
  final _token = TextEditingController();
  final _link = TextEditingController();
  bool _busy = false;
  RelayCheck? _result;

  @override
  void dispose() {
    _url.dispose();
    _token.dispose();
    _link.dispose();
    super.dispose();
  }

  Future<void> _test() async {
    final s = svc.s;
    RelayPairing? p = parseRelayLink(_link.text);
    if (p == null) {
      final u = normalizeRelayUrl(_url.text);
      final t = _token.text.trim();
      if (u != null && validRelayToken(t)) p = RelayPairing(u, t);
    }
    if (p == null) {
      setState(() => _result = RelayCheck(ok: false, error: s['relayErrInput']));
      return;
    }
    setState(() => _busy = true);
    final c = await pairWith(p);
    if (!mounted) return;
    setState(() {
      _busy = false;
      _result = c;
      if (c.ok) {
        _url.text = p!.url.toString();
        _token.clear();
        _link.clear();
      }
    });
  }

  Future<void> _forget() async {
    await svc.relaySettings.forget();
    await svc.plugins.relayChanged();
    if (mounted) setState(() => _result = null);
  }

  @override
  Widget build(BuildContext context) {
    final s = svc.s;
    final pal = context.mg;
    final r = svc.relaySettings;
    final status = _result != null
        ? relayCheckText(_result!, s)
        : r.paired
            ? s['relayPairedPrograms'].replaceAll('{host}', r.url?.host ?? '').replaceAll('{programs}', r.programs.isEmpty ? s['none'] : r.programs.join(', '))
            : s['relayNotPaired'];
    final ok = _result?.ok ?? r.paired;
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text(s['relayHelp'], style: TextStyle(fontSize: 12.5, height: 1.5, color: pal.muted)),
      const SizedBox(height: 10),
      Row(children: [
        Container(width: 7, height: 7, decoration: BoxDecoration(color: ok ? const Color(0xFF34C759) : pal.faint, shape: BoxShape.circle)),
        const SizedBox(width: 8),
        Expanded(child: Text(status, key: const ValueKey('relay-status'), style: TextStyle(fontSize: 13, color: _result != null && !_result!.ok ? pal.accent : pal.text))),
      ]),
      const SizedBox(height: 10),
      MgTextField(key: const ValueKey('relay-url'), controller: _url, hint: s['relayUrl'], icon: MgIcons.globe),
      const SizedBox(height: 8),
      MgTextField(key: const ValueKey('relay-token'), controller: _token, hint: r.paired ? '${s['relayToken']} ••••••' : s['relayToken'], icon: MgIcons.shield, obscure: true),
      const SizedBox(height: 8),
      MgTextField(key: const ValueKey('relay-link'), controller: _link, hint: s['relayLink'], icon: MgIcons.qr),
      const SizedBox(height: 10),
      Wrap(spacing: 8, runSpacing: 8, children: [
        PillButton(key: const ValueKey('relay-test'), primary: true, label: _busy ? '…' : s['relayTest'], onTap: _busy ? null : _test),
        if (r.paired) PillButton(key: const ValueKey('relay-forget'), label: s['relayForget'], onTap: _busy ? null : _forget),
      ]),
    ]);
  }
}

/// The web app's: a QR code and a link that pair the phone app with this
/// server, made when asked (each is a new device token).
class PairPhoneSection extends StatefulWidget {
  const PairPhoneSection({super.key});

  @override
  State<PairPhoneSection> createState() => _PairPhoneSectionState();
}

class _PairPhoneSectionState extends State<PairPhoneSection> {
  String? _link;
  String? _error;
  bool _busy = false;

  Future<void> _make() async {
    final relay = svc.relay;
    if (relay == null) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final token = await relay.pair();
      if (!mounted) return;
      setState(() => _link = relayPairingLink(relay.base, token));
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = svc.s;
    final pal = context.mg;
    final programs = svc.relaySettings.programs;
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text(programs.isEmpty ? s['relayNoPrograms'] : s['relayProgramsHere'].replaceAll('{programs}', programs.join(', ')), style: TextStyle(fontSize: 13, color: pal.text)),
      const SizedBox(height: 6),
      Text(s['pairPhoneHelp'], style: TextStyle(fontSize: 12.5, height: 1.5, color: pal.muted)),
      const SizedBox(height: 10),
      if (_link == null)
        PillButton(key: const ValueKey('pair-make'), primary: true, icon: MgIcons.qr, label: _busy ? '…' : s['pairMake'], onTap: _busy ? null : _make)
      else ...[
        Container(
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(12)),
          child: QrImageView(key: const ValueKey('pair-qr'), data: _link!, size: 200, backgroundColor: Colors.white),
        ),
        const SizedBox(height: 10),
        SelectableText(_link!, style: TextStyle(fontFamily: 'monospace', fontSize: 11.5, color: pal.muted)),
        const SizedBox(height: 8),
        PillButton(
          icon: MgIcons.copy,
          label: s['copyLink'],
          onTap: () async {
            await Clipboard.setData(ClipboardData(text: _link!));
            if (context.mounted) toast(context, s['copied']);
          },
        ),
      ],
      if (_error != null) Padding(padding: const EdgeInsets.only(top: 8), child: Text(_error!, style: TextStyle(fontSize: 12.5, color: pal.accent))),
    ]);
  }
}
