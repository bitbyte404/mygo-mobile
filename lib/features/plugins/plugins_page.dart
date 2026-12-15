// The Plugins page (MyGo Music 0.1.26 ui_plugins.go): two tabs, and a + to
// install a plugin by hand. Installed: a card each, what it is and where it
// came from, which one the app is showing, updates, and under it what it can
// reach and what it asks of the listener (one that needs setting up takes
// them to its settings). Community: the plugins others published on GitHub
// (data/plugins/community.dart), a page at a time with a search, each with
// Install, which runs the one install flow. A plugin just installed, from
// anywhere, shows on Installed, scrolled to and marked. Switching tabs is
// instant, as the shell's tabs are; sub pages are pushed.
import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:mygo_mobile/app/app.dart' show navigatorKey;
import 'package:mygo_mobile/app/services.dart';
import 'package:mygo_mobile/core/plugin/programs.dart';
import 'package:mygo_mobile/data/plugins/community.dart';
import 'package:mygo_mobile/data/plugins/plugin_manager.dart';
import 'package:mygo_mobile/features/shell/navigation.dart';
import 'package:mygo_mobile/l10n/strings.dart';
import 'package:mygo_mobile/ui/ui.dart';

import 'install_flow.dart';
import 'programs_ui.dart';
import 'plugin_settings_page.dart';
import 'plugin_tile.dart';

/// The plugin just installed, marked on the Installed tab until the listener
/// leaves the page or changes tab.
final pluginMark = ValueNotifier<String?>(null);
bool _revealMark = false;

/// Shows a plugin just installed on the Plugins page's Installed tab, from
/// wherever it was installed, its card scrolled to and marked (the desktop's
/// showInstalled): the page open switches tab; else it opens, from 我的 on a
/// phone, at the root beside the sidebar or the rail.
void showInstalledPlugin(String id) {
  pluginMark.value = id;
  _revealMark = true;
  final open = _PluginsPageState._open;
  if (open != null && open.mounted) {
    open._showInstalled();
    return;
  }
  closeNowPlaying();
  final ctx = navigatorKey.currentContext;
  final compact = ctx == null || widthClassOf(MediaQuery.sizeOf(ctx).width) == MgWidth.compact;
  if (!compact) {
    shellState.go('plugins');
    return;
  }
  shellState.go('library');
  WidgetsBinding.instance.addPostFrameCallback((_) {
    contentNavKey.currentState?.push(MaterialPageRoute<void>(builder: (_) => const PluginsPage()));
  });
}

class PluginsPage extends StatefulWidget {
  const PluginsPage({super.key, this.back, this.community = false});
  final bool? back;

  /// Opens on the Community tab.
  final bool community;

  @override
  State<PluginsPage> createState() => _PluginsPageState();
}

class _PluginsPageState extends State<PluginsPage> {
  /// The page on screen, for an install to show its plugin on.
  static _PluginsPageState? _open;

  late bool _community = widget.community;
  bool _checking = false;
  final _cards = <String, GlobalKey>{};

  @override
  void initState() {
    super.initState();
    _open = this;
    pluginMark.addListener(_onMark);
    if (_community) svc.community.load();
  }

  @override
  void dispose() {
    if (_open == this) _open = null;
    pluginMark.removeListener(_onMark);
    // Marked until the listener leaves (unless another Plugins page shows it).
    final id = pluginMark.value;
    if (id != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_open == null && pluginMark.value == id) pluginMark.value = null;
      });
    }
    super.dispose();
  }

  void _onMark() {
    if (mounted) setState(() {});
  }

  void _showInstalled() {
    closeNowPlaying();
    // A page pushed over this one (a plugin's settings) goes, for the card to show.
    final route = ModalRoute.of(context);
    if (route != null && !route.isCurrent) Navigator.of(context).popUntil((r) => r == route);
    setState(() => _community = false);
  }

  void _choose(bool community) {
    if (community == _community) return;
    pluginMark.value = null;
    setState(() => _community = community);
    if (community) svc.community.load();
  }

  Future<void> _check() async {
    setState(() => _checking = true);
    await svc.plugins.checkUpdates();
    if (mounted) setState(() => _checking = false);
  }

  /// Scrolls to the card just marked, once it's laid out.
  void _reveal() {
    if (!_revealMark || _community) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final ctx = _cards[pluginMark.value]?.currentContext;
      if (ctx == null || !ctx.mounted) return;
      _revealMark = false;
      Scrollable.ensureVisible(ctx, alignment: 0.5, duration: const Duration(milliseconds: 360), curve: MgMotion.ease);
    });
  }

  @override
  Widget build(BuildContext context) {
    final s = svc.s;
    final pal = context.mg;
    final header = <Widget>[
      MgHeading(s['plugins'], compact: isCompact(context)),
      MgPageTabs(
        child: MgSegmented<bool>(
          key: const ValueKey('plugins-tabs'),
          values: const [false, true],
          labels: [s['installed'], s['community']],
          selected: _community,
          onChanged: _choose,
        ),
      ),
      const SizedBox(height: 18),
    ];
    return MgPage(
      title: s['plugins'],
      back: widget.back,
      actions: [
        if (!_community)
          _checking
              ? const SizedBox(width: 44, height: 44, child: Center(child: MgSpinner(size: 18)))
              : MgIconButton(MgIcons.refresh, key: const ValueKey('check-updates'), size: 19, color: pal.text, tooltip: s['checkUpdates'], onTap: _check),
        MgIconButton(MgIcons.plus, size: 21, color: pal.text, tooltip: s['addPlugin'], onTap: () => addPlugin(context)),
      ],
      child: _community
          ? _CommunityTab(key: const PageStorageKey('plugins-community'), header: header)
          : ListenableBuilder(
              listenable: Listenable.merge([svc.plugins, svc.relaySettings]),
              builder: (context, _) {
                final list = svc.plugins.plugins;
                _reveal();
                // A column, not a lazy list: the card to scroll to is always built.
                return SingleChildScrollView(
                  key: const PageStorageKey('plugins-installed'),
                  padding: pageInsets(context),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                    ...header,
                    if (list.isEmpty)
                      MgEmpty(icon: MgIcons.plug, title: s['noPlugins'], message: s['noPluginsHint'], actions: [
                        PillButton(primary: true, label: s['browseCommunity'], onTap: () => _choose(true)),
                        PillButton(icon: MgIcons.plus, label: s['addPlugin'], onTap: () => addPlugin(context)),
                      ]),
                    for (final p in list) _PluginCard(key: _cards.putIfAbsent(p.id, GlobalKey.new), plugin: p, marked: pluginMark.value == p.id),
                  ]),
                );
              },
            ),
    );
  }
}

/// What a plugin that needs setting up wants (the desktop's setupNotice):
/// what it said, or else the settings still empty, or else only that it does.
String setupNotice(InstalledPlugin p, S s) {
  if (p.setupReason.trim().isNotEmpty) return p.setupReason.trim();
  final empty = [
    for (final d in p.manifest.settings)
      if ((p.settings[d.key] ?? '').trim().isEmpty) p.t(d.label),
  ];
  if (empty.isNotEmpty) return s['fillIn'].replaceAll('{fields}', empty.join(s.zh ? '、' : ', '));
  return s['needsSetupFirst'].replaceAll('{name}', p.name);
}

/// A plugin's card: in its head, its tile, what's said of it and its update;
/// under a hairline, lined up with what's said, what it can reach, what it
/// asks of the listener, and its settings and removal. One just installed is
/// ringed in the accent. Tapping its head shows its music.
class _PluginCard extends StatelessWidget {
  const _PluginCard({super.key, required this.plugin, required this.marked});
  final InstalledPlugin plugin;
  final bool marked;

  @override
  Widget build(BuildContext context) {
    final s = svc.s;
    final pal = context.mg;
    final p = plugin;
    final origin = p.origin;
    final active = svc.plugins.active?.id == p.id;
    final from = origin?.kind == 'github' ? origin!.repo : (origin?.kind == 'zip' ? s['fromZipShort'] : '');
    const bodyInset = 16 + pluginTileSize + 12;
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: TweenAnimationBuilder<double>(
        tween: Tween(end: marked ? 1 : 0),
        duration: const Duration(milliseconds: 240),
        builder: (context, m, child) => DecoratedBox(
          decoration: BoxDecoration(
            color: pal.bg,
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: Color.lerp(pal.hairline, pal.accent, m)!, width: 1),
            boxShadow: [
              const BoxShadow(color: Color.fromRGBO(0, 0, 0, 0.03), blurRadius: 2, offset: Offset(0, 1)),
              if (m > 0.001) BoxShadow(color: pal.accent.withValues(alpha: 0.18 * m), spreadRadius: 3 * m),
            ],
          ),
          child: child,
        ),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Pressable(
            onTap: () => svc.plugins.setActive(p.id),
            pressedScale: 0.99,
            color: Colors.transparent,
            pressedColor: pal.hover,
            borderRadius: const BorderRadius.vertical(top: Radius.circular(14)),
            semanticLabel: p.name,
            padding: const EdgeInsets.fromLTRB(16, 14, 12, 14),
            child: Row(crossAxisAlignment: CrossAxisAlignment.center, children: [
              PluginTile(plugin: p),
              const SizedBox(width: 12),
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Row(crossAxisAlignment: CrossAxisAlignment.baseline, textBaseline: TextBaseline.alphabetic, children: [
                    Flexible(child: Text(p.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600, color: pal.text))),
                    if (p.manifest.version.isNotEmpty) ...[
                      const SizedBox(width: 6),
                      Text(p.manifest.version, style: TextStyle(fontSize: 12, color: pal.faint)),
                    ],
                    if (active) ...[
                      const SizedBox(width: 8),
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                        decoration: BoxDecoration(color: pal.accent.withValues(alpha: 0.14), borderRadius: BorderRadius.circular(999)),
                        child: Text(s['inUse'], style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: pal.accent)),
                      ),
                    ],
                  ]),
                  if (from.isNotEmpty) ...[
                    const SizedBox(height: 3),
                    Text(from, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 12, color: pal.muted)),
                  ],
                  if (p.error != null) ...[
                    const SizedBox(height: 4),
                    _Notice('⚠ ${p.error}'),
                  ] else if (p.needsSetup) ...[
                    const SizedBox(height: 4),
                    _Notice(setupNotice(p, s), onTap: p.manifest.settings.isEmpty ? null : () => pushPage(context, PluginSettingsPage(plugin: p))),
                  ],
                ]),
              ),
              const SizedBox(width: 8),
              if (p.updateAvailable)
                PillButton(primary: true, height: 32, label: '${s['update']} ${p.latestVersion}', onTap: () => _update())
              else if (p.latestVersion != null)
                Row(mainAxisSize: MainAxisSize.min, children: [
                  MgIcon(MgIcons.check, size: 14, color: pal.muted),
                  const SizedBox(width: 4),
                  Text(s['upToDate'], style: TextStyle(fontSize: 12, color: pal.muted)),
                ]),
            ]),
          ),
          Container(height: 1, color: pal.hairline),
          Padding(
            padding: const EdgeInsets.fromLTRB(bodyInset, 12, 12, 6),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              _Permissions(plugin: p),
              const SizedBox(height: 4),
              Transform.translate(
                offset: const Offset(-12, 0),
                child: Wrap(spacing: 2, children: [
                  if (p.manifest.settings.isNotEmpty)
                    TextAction(s['settings'], key: const ValueKey('plugin-settings'), accent: p.needsSetup, onTap: () => pushPage(context, PluginSettingsPage(plugin: p))),
                  if (origin?.kind == 'github')
                    TextAction(s['openOnGithub'], onTap: () => launchUrl(Uri.parse('https://github.com/${origin!.repo}'), mode: LaunchMode.externalApplication)),
                  TextAction(s['remove'], onTap: () async {
                    final yes = await showMgConfirm(context, title: '${s['remove']} ${p.name}', message: s['removeConfirm'], ok: s['remove'], cancel: s['cancel']);
                    if (yes) await svc.plugins.remove(p);
                  }),
                ]),
              ),
            ]),
          ),
        ]),
      ),
    );
  }

  Future<void> _update() async {
    final origin = plugin.origin;
    if (origin == null || origin.kind != 'github') return;
    await installPlugin(GitHubSource(origin.repo));
  }
}

/// What a plugin wants before it works, in the accent's color, by a dot of
/// it; a tap takes the listener where it's done.
class _Notice extends StatelessWidget {
  const _Notice(this.text, {this.onTap});
  final String text;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final pal = context.mg;
    final row = Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Container(width: 6, height: 6, margin: const EdgeInsets.only(top: 5, right: 6), decoration: BoxDecoration(color: pal.accent, shape: BoxShape.circle)),
      Flexible(child: Text(text, maxLines: 4, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 12, height: 1.4, color: pal.accent))),
      if (onTap != null) ...[const SizedBox(width: 2), Padding(padding: const EdgeInsets.only(top: 2), child: MgIcon(MgIcons.forward, size: 12, color: pal.accent))],
    ]);
    if (onTap == null) return row;
    return GestureDetector(behavior: HitTestBehavior.opaque, onTap: onTap, child: row);
  }
}

/// What a plugin can reach, and the programs it asks to start, which phones
/// and browsers can't.
class _Permissions extends StatelessWidget {
  const _Permissions({required this.plugin});
  final InstalledPlugin plugin;

  @override
  Widget build(BuildContext context) {
    final s = svc.s;
    final pal = context.mg;
    final m = plugin.manifest;
    Widget line(MgIconData icon, String text, {Color? color}) => Padding(
          padding: const EdgeInsets.symmetric(vertical: 3),
          child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Padding(padding: const EdgeInsets.only(top: 2), child: MgIcon(icon, size: 14, color: color ?? pal.muted)),
            const SizedBox(width: 8),
            Expanded(child: Text(text, style: TextStyle(fontSize: 12.5, height: 1.4, color: color ?? pal.muted))),
          ]),
        );
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      if (m.network.isEmpty && m.process.isEmpty) line(MgIcons.shield, s['noPermissions']),
      if (m.network.isNotEmpty) line(MgIcons.globe, m.network.contains('*') ? s['canReachAny'] : s['canReach'].replaceAll('{hosts}', m.network.join(', '))),
      if (m.process.isNotEmpty) ...[
        Padding(
          padding: const EdgeInsets.only(top: 3, bottom: 1),
          child: Row(children: [ProgramsLabel(svc.relaySettings.needs(m.process))]),
        ),
        line(MgIcons.code, s['wantsPrograms'].replaceAll('{list}', programNames(m.process).join(', '))),
        GrantPrograms(plugin: plugin),
      ],
    ]);
  }
}

/// The Community tab: what it is, a search, and the plugins on GitHub as
/// cards, more coming as the list nears its end.
class _CommunityTab extends StatefulWidget {
  const _CommunityTab({super.key, required this.header});
  final List<Widget> header;

  @override
  State<_CommunityTab> createState() => _CommunityTabState();
}

class _CommunityTabState extends State<_CommunityTab> {
  final _query = TextEditingController(text: svc.community.searched);

  @override
  void dispose() {
    _query.dispose();
    super.dispose();
  }

  void _submit(String q) {
    final t = q.trim();
    if (t != svc.community.searched || svc.community.error != null) svc.community.search(t);
  }

  bool _onScroll(ScrollNotification n) {
    final c = svc.community;
    if (n.metrics.axis == Axis.vertical && n.metrics.extentAfter < 600 && c.loaded && c.more && !c.loading && c.error == null) c.loadMore();
    return false;
  }

  @override
  Widget build(BuildContext context) {
    final s = svc.s;
    final pal = context.mg;
    return ListenableBuilder(
      listenable: Listenable.merge([svc.community, svc.plugins, svc.relaySettings]),
      builder: (context, _) {
        final c = svc.community;
        final installed = {
          for (final p in svc.plugins.plugins)
            if (p.origin?.kind == 'github') p.origin!.repo.toLowerCase(),
        };
        final top = <Widget>[
          ...widget.header,
          Text(s['communityHint'], style: TextStyle(fontSize: 13, height: 1.45, color: pal.muted)),
          const SizedBox(height: 12),
          ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 420),
            child: MgTextField(
              controller: _query,
              hint: s['searchPlugins'],
              icon: MgIcons.search,
              action: TextInputAction.search,
              onSubmitted: _submit,
              onClear: () => _submit(''),
              onChanged: (v) {
                // Emptied by hand, the list is of them all again.
                if (v.trim().isEmpty && c.searched.isNotEmpty) _submit('');
              },
            ),
          ),
          const SizedBox(height: 18),
        ];
        return LayoutBuilder(builder: (context, box) {
          final insets = pageInsets(context);
          final inner = box.maxWidth - insets.horizontal;
          const gap = 16.0;
          final cols = ((inner + gap) / (260 + gap)).floor().clamp(1, 4);
          final rows = <Widget>[];
          Widget grid(List<Widget> cells) {
            final out = <Widget>[];
            for (var i = 0; i < cells.length; i += cols) {
              out.add(Padding(
                padding: const EdgeInsets.only(bottom: gap),
                // Cards are of one height: their text is held to its lines.
                child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  for (var k = 0; k < cols; k++) ...[
                    if (k > 0) const SizedBox(width: gap),
                    Expanded(child: i + k < cells.length ? cells[i + k] : const SizedBox.shrink()),
                  ],
                ]),
              ));
            }
            return Column(children: out);
          }

          Widget bones(int n) => MgShimmer(child: grid([for (var i = 0; i < n; i++) const _ListingBone()]));

          if (!c.loaded && c.error == null) {
            rows.add(bones(cols == 1 ? 4 : cols * 2));
          } else if (!c.loaded) {
            rows.add(_ErrorView(error: c.error!, onRetry: c.loadMore));
          } else if (c.list.isEmpty) {
            rows.add(MgEmpty(
              icon: MgIcons.plug,
              title: c.searched.isEmpty ? s['noCommunityPlugins'] : s['noPluginsFound'].replaceAll('{q}', c.searched),
            ));
          } else {
            final needs = svc.relaySettings.needs;
            rows.add(grid([
              // What works here first; those needing programs nothing here runs last.
              for (final l in c.ordered(needs))
                _ListingCard(
                  key: ValueKey(l.repo),
                  listing: l,
                  needs: c.processOf(l) == null ? null : needs(c.processOf(l)!),
                  installed: installed.contains(l.repo.toLowerCase()),
                  busy: c.installing != null && c.installing!.toLowerCase() == l.repo.toLowerCase(),
                ),
            ]));
            if (c.loading) {
              rows.add(bones(cols));
            } else if (c.error != null) {
              rows.add(_ErrorView(error: c.error!, onRetry: c.loadMore));
            }
          }
          return NotificationListener<ScrollNotification>(
            onNotification: _onScroll,
            child: ListView(padding: insets, children: [...top, ...rows]),
          );
        });
      },
    );
  }
}

/// Why the list didn't come, in the listener's words, and Retry.
String communityErrorText(Object e, S s, {DateTime? now}) {
  if (e is CommunityError) {
    switch (e.kind) {
      case CommunityErrorKind.rateLimited:
        final reset = e.resetAt;
        final secs = reset == null ? 0 : (reset.difference(now ?? DateTime.now()).inMilliseconds / 1000).ceil();
        return secs > 0 ? s['communityRateLimitedIn'].replaceAll('{n}', '$secs') : s['communityRateLimited'];
      case CommunityErrorKind.network:
        return s['communityNetwork'];
      case CommunityErrorKind.http:
        return s['communityFailed'].replaceAll('{code}', e.status == 0 ? '?' : '${e.status}');
    }
  }
  return '${s['loadFailed']}: $e';
}

class _ErrorView extends StatelessWidget {
  const _ErrorView({required this.error, required this.onRetry});
  final Object error;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final s = svc.s;
    final pal = context.mg;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 32),
      child: Column(children: [
        MgIcon(MgIcons.alert, size: 28, color: pal.muted),
        const SizedBox(height: 10),
        Text(communityErrorText(error, s), key: const ValueKey('community-error'), textAlign: TextAlign.center, style: TextStyle(fontSize: 13, height: 1.45, color: pal.muted)),
        const SizedBox(height: 14),
        PillButton(icon: MgIcons.refresh, label: s['retry'], onTap: onRetry),
      ]),
    );
  }
}

/// A plugin on GitHub: who made it and what it does, a link to its
/// repository, its stars, and Install, or that it is.
class _ListingCard extends StatelessWidget {
  const _ListingCard({super.key, required this.listing, required this.installed, required this.busy, this.needs});
  final CommunityListing listing;
  final bool installed, busy;

  /// What its plugin.json says of programs, once read.
  final ProgramNeeds? needs;

  Future<void> _install() async {
    final c = svc.community;
    if (c.installing != null) return;
    c.setInstalling(listing.repo);
    try {
      await installPlugin(GitHubSource(listing.repo));
    } finally {
      c.setInstalling(null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = svc.s;
    final pal = context.mg;
    final l = listing;
    void open() => launchUrl(Uri.parse(l.url), mode: LaunchMode.externalApplication);
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(color: pal.hover, borderRadius: BorderRadius.circular(14), border: Border.all(color: pal.hairline, width: 0.5)),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          CoverArt(l.avatar, size: 36, round: true, icon: MgIcons.user, placeholderColor: pal.press),
          const SizedBox(width: 10),
          Expanded(
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: open,
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(l.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w600, color: pal.text)),
                const SizedBox(height: 2),
                Text(l.owner, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 12, color: pal.muted)),
              ]),
            ),
          ),
          MgIconButton(MgIcons.externalLink, size: 15, color: pal.faint, tooltip: s['openOnGithub'], minTouch: 36, onTap: open),
        ]),
        const SizedBox(height: 10),
        ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 35),
          child: Text(l.description.isEmpty ? l.repo : l.description, maxLines: 2, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 12.5, height: 1.4, color: pal.muted)),
        ),
        const SizedBox(height: 10),
        Row(children: [
          MgIcon(MgIcons.star, size: 13, color: pal.faint),
          const SizedBox(width: 6),
          Text(_count(l.stars), style: TextStyle(fontSize: 12, color: pal.muted)),
          const SizedBox(width: 8),
          Expanded(
            child: Align(
              alignment: Alignment.centerLeft,
              child: needs == null || !needs!.needsPrograms ? const SizedBox.shrink() : FittedBox(fit: BoxFit.scaleDown, child: ProgramsLabel(needs!)),
            ),
          ),
          const SizedBox(width: 6),
          if (installed)
            SizedBox(
              height: 32,
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                MgIcon(MgIcons.check, size: 13, color: pal.muted),
                const SizedBox(width: 4),
                Text(s['installed'], style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w500, color: pal.muted)),
              ]),
            )
          else
            PillButton(
              key: ValueKey('install-${l.repo}'),
              height: 32,
              // Over the card's own fill, the secondary pill would all but vanish.
              background: pal.press,
              label: busy ? s['downloading'] : s['install'],
              onTap: busy ? null : _install,
            ),
        ]),
      ]),
    );
  }
}

/// A count as the desktop shows it: 1234 is 1.2k.
String _count(int n) {
  if (n < 1000) return '$n';
  final k = n / 1000;
  return '${k >= 10 ? k.round() : (k * 10).round() / 10}k';
}

/// A card's shape while the list loads.
class _ListingBone extends StatelessWidget {
  const _ListingBone();

  @override
  Widget build(BuildContext context) {
    final pal = context.mg;
    return Container(
      height: 155,
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(borderRadius: BorderRadius.circular(14), border: Border.all(color: pal.hairline, width: 0.5)),
      child: const Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          MgBone.circle(36),
          SizedBox(width: 10),
          Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [MgBone(width: 110, height: 12), SizedBox(height: 6), MgBone(width: 64, height: 10)])),
        ]),
        SizedBox(height: 14),
        MgBoneLine(fraction: 0.9),
        SizedBox(height: 6),
        MgBoneLine(fraction: 0.6),
        Spacer(),
        MgBone(width: 40, height: 10),
      ]),
    );
  }
}
