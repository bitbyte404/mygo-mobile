// What the Plugins page and the install review say of plugins that start
// programs (plugin.json permissions.process), which a phone or a browser
// can't: a label, the install warning, and the listener's grant.
import 'package:flutter/material.dart';
import 'package:mygo_mobile/app/services.dart';
import 'package:mygo_mobile/core/plugin/programs.dart';
import 'package:mygo_mobile/data/plugins/plugin_manager.dart';
import 'package:mygo_mobile/l10n/strings.dart';
import 'package:mygo_mobile/ui/ui.dart';

/// The label's text: "Needs desktop programs", or "Runs via relay" when the
/// relay has them; null for a plugin that starts none.
String? programsLabel(ProgramNeeds n, S s) => switch (n.support) {
      ProgramSupport.none => null,
      ProgramSupport.relay => s['runsViaRelay'],
      ProgramSupport.missing => s['needsPrograms'],
    };

/// A small pill with [programsLabel].
class ProgramsLabel extends StatelessWidget {
  const ProgramsLabel(this.needs, {super.key});
  final ProgramNeeds needs;

  @override
  Widget build(BuildContext context) {
    final text = programsLabel(needs, svc.s);
    if (text == null) return const SizedBox.shrink();
    final pal = context.mg;
    final missing = needs.support == ProgramSupport.missing;
    final color = missing ? pal.accent : pal.muted;
    return Container(
      key: ValueKey(missing ? 'needs-programs' : 'runs-via-relay'),
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      decoration: BoxDecoration(color: missing ? pal.accent.withValues(alpha: 0.12) : pal.press, borderRadius: BorderRadius.circular(999)),
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        MgIcon(missing ? MgIcons.alert : MgIcons.check, size: 11, color: color),
        const SizedBox(width: 4),
        Text(text, maxLines: 1, style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: color)),
      ]),
    );
  }
}

/// What the install review warns of a plugin with programs, or null.
/// [host] is the relay's (a phone's paired one); [web] says the relay is
/// the web app's own server.
String? programsInstallNote(ProgramNeeds n, S s, {String host = '', bool web = false}) {
  final sep = s.zh ? '、' : ', ';
  final programs = n.programs.map((p) => p == '*' ? (s.zh ? '任意程序' : 'any program') : p).join(sep);
  switch (n.support) {
    case ProgramSupport.none:
      return null;
    case ProgramSupport.relay:
      return s['programsViaRelay'].replaceAll('{programs}', programs).replaceAll('{host}', host);
    case ProgramSupport.missing:
      if (web) return s['programsMissingWeb'].replaceAll('{programs}', programs).replaceAll('{missing}', n.missing.join(sep));
      return s['programsMissing'].replaceAll('{programs}', programs);
  }
}

/// The host to name for the relay, as the listener knows it.
String relayHostLabel() {
  final r = svc.relaySettings;
  if (r.web != null) return r.web!.base.host;
  return r.url?.host ?? '';
}

/// The desktop's Allow Programs switch, with what it means here.
class GrantPrograms extends StatelessWidget {
  const GrantPrograms({super.key, required this.plugin});
  final InstalledPlugin plugin;

  Future<void> _set(BuildContext context, bool on) async {
    final s = svc.s;
    final p = plugin;
    if (on) {
      final names = programNames(p.manifest.process);
      final warn = names.contains('*') ? s['programsWarningAny'] : s['programsWarning'].replaceAll('{programs}', names.join(s.zh ? '、' : ', '));
      final relay = svc.relaySettings.paired ? s['programsOnRelay'].replaceAll('{host}', relayHostLabel()) : s['programsNoRelay'];
      final yes = await showMgConfirm(context, title: s['allowPrograms'], message: '$warn\n\n$relay', ok: s['allowPrograms'], cancel: s['cancel']);
      if (!yes) return;
    }
    await svc.plugins.setGranted(p, on);
  }

  @override
  Widget build(BuildContext context) {
    final s = svc.s;
    final pal = context.mg;
    final n = svc.relaySettings.needs(plugin.manifest.process);
    final lacks = n.support == ProgramSupport.missing && svc.relaySettings.paired;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(children: [
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(s['allowPrograms'], style: TextStyle(fontSize: 13, fontWeight: FontWeight.w500, color: pal.text)),
            if (!svc.relaySettings.paired || lacks)
              Padding(
                padding: const EdgeInsets.only(top: 2),
                child: Text(
                  lacks ? s['programsRelayLacks'].replaceAll('{missing}', n.missing.join(', ')) : s['programsNoRelay'],
                  style: TextStyle(fontSize: 12, height: 1.4, color: pal.muted),
                ),
              ),
          ]),
        ),
        const SizedBox(width: 12),
        MgSwitch(key: ValueKey('grant-${plugin.id}'), value: plugin.granted, semanticLabel: s['allowPrograms'], onChanged: (v) => _set(context, v)),
      ]),
    );
  }
}
