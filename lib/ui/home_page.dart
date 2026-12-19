import 'dart:async';

import 'package:burrow_engine/burrow_engine.dart';
import 'package:desktop_drop/desktop_drop.dart';
import 'package:material_ui/material_ui.dart';

import '../profiles/profile.dart';
import '../services.dart';
import 'format.dart';
import 'import_flow.dart';
import 'import_page.dart';
import 'log_page.dart';
import 'profile_page.dart';
import 'settings_page.dart';
import 'theme.dart';
import 'update_banner.dart';
import 'widgets.dart';

class HomePage extends StatefulWidget {
  const HomePage({super.key, required this.incomingPaths});

  /// Files passed on the command line or forwarded by a second launch.
  final Stream<String> incomingPaths;

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  bool _dragging = false;
  StreamSubscription<String>? _incoming;

  @override
  void initState() {
    super.initState();
    _incoming = widget.incomingPaths.listen((path) {
      if (mounted) importPaths(context, [path]);
    });
  }

  @override
  void dispose() {
    _incoming?.cancel();
    super.dispose();
  }

  void _open(Widget page) =>
      Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => page));

  @override
  Widget build(BuildContext context) {
    final s = Services.of(context);
    // Every enabled DropTarget receives a drop, including this one while
    // another page (Import Profile) or a dialog is on top of it. Only take
    // drops while Profiles is the page in front.
    final inFront = ModalRoute.of(context)?.isCurrent ?? true;
    return DropTarget(
      enable: inFront,
      onDragEntered: (_) => setState(() => _dragging = true),
      onDragExited: (_) => setState(() => _dragging = false),
      onDragDone: (d) {
        setState(() => _dragging = false);
        if (!(ModalRoute.of(context)?.isCurrent ?? true)) return;
        importPaths(context, [for (final f in d.files) f.path]);
      },
      child: Scaffold(
        drawer: _Menu(onOpen: _open),
        appBar: AppBar(title: const Text('Profiles')),
        floatingActionButton: FloatingActionButton(
          tooltip: 'Import profile',
          backgroundColor: BurrowColors.moss,
          foregroundColor: Colors.white,
          elevation: 2,
          shape: const CircleBorder(),
          onPressed: () => _open(const ImportPage()),
          child: const Icon(Icons.add, size: 28),
        ),
        body: Column(
          children: [
            const UpdateBanner(),
            Expanded(
              child: Stack(
                children: [
                  ListenableBuilder(
                    listenable: Listenable.merge([s.store, s.connection]),
                    builder: (context, _) {
                      final profiles = s.store.profiles;
                      final c = s.connection;
                      if (profiles.isEmpty) {
                        return _Empty(
                          loadError: s.store.loadError,
                          onImport: () => _open(const ImportPage()),
                        );
                      }
                      return ListView(
                        padding: const EdgeInsets.fromLTRB(16, 16, 16, 96),
                        children: [
                          for (final p in profiles) ...[
                            _ProfileCard(
                              profile: p,
                              onEdit: () => _open(ProfilePage(profileId: p.id)),
                            ),
                            if (c.isActive(p) ||
                                (c.activeId == p.id &&
                                    c.state == VpnState.error &&
                                    c.error != null))
                              _ConnectionPanel(profile: p),
                            const SizedBox(height: 10),
                          ],
                        ],
                      );
                    },
                  ),
                  if (_dragging) const _DropOverlay(),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _Menu extends StatelessWidget {
  const _Menu({required this.onOpen});
  final void Function(Widget page) onOpen;

  @override
  Widget build(BuildContext context) {
    Widget item(IconData icon, String label, Widget? page) => ListTile(
      leading: Icon(icon, size: 20, color: Colors.white70),
      title: Text(
        label,
        style: const TextStyle(color: Colors.white, fontSize: 14),
      ),
      dense: true,
      onTap: () {
        Navigator.pop(context);
        if (page != null) onOpen(page);
      },
    );
    return Drawer(
      backgroundColor: BurrowColors.slate,
      width: 260,
      shape: const RoundedRectangleBorder(),
      child: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Padding(
              padding: EdgeInsets.fromLTRB(20, 22, 20, 18),
              child: Row(
                children: [
                  BurrowLogo(size: 30),
                  SizedBox(width: 10),
                  Text(
                    'Burrow',
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: 20,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ],
              ),
            ),
            const Divider(color: BurrowColors.slateLight),
            item(Icons.list_alt, 'Profiles', null),
            item(
              Icons.file_download_outlined,
              'Import Profile',
              const ImportPage(),
            ),
            item(Icons.receipt_long_outlined, 'Log File', const LogPage()),
            item(Icons.settings_outlined, 'Settings', const SettingsPage()),
          ],
        ),
      ),
    );
  }
}

class BurrowLogo extends StatelessWidget {
  const BurrowLogo({super.key, this.size = 30});
  final double size;

  @override
  Widget build(BuildContext context) => Container(
    width: size,
    height: size,
    decoration: BoxDecoration(
      color: BurrowColors.moss,
      borderRadius: BorderRadius.circular(size * 0.24),
    ),
    alignment: Alignment.bottomCenter,
    child: Container(
      width: size * 0.56,
      height: size * 0.38,
      margin: EdgeInsets.only(bottom: size * 0.2),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.vertical(top: Radius.circular(size * 0.28)),
      ),
    ),
  );
}

class _ProfileCard extends StatelessWidget {
  const _ProfileCard({required this.profile, required this.onEdit});
  final Profile profile;
  final VoidCallback onEdit;

  @override
  Widget build(BuildContext context) {
    final c = Services.of(context).connection;
    final active = c.isActive(profile);
    final state = active ? c.state : VpnState.disconnected;
    final on = state == VpnState.connected;
    final busy = active && !on;
    final wgMissing =
        profile.type == ProfileType.wireguard && !c.wireGuardAvailable;
    final label = active ? stateLabel(state) : 'Disconnected';
    final color = active
        ? stateColor(state, Theme.of(context).colorScheme)
        : BurrowColors.muted;
    return Card(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 14, 6, 14),
        child: Row(
          children: [
            VpnToggle(
              on: on,
              busy: busy || (c.busy && c.activeId == profile.id),
              onChanged: wgMissing || (c.busy && c.activeId != profile.id)
                  ? null
                  : () => c.toggle(profile),
            ),
            const SizedBox(width: 16),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Caption(label, color: color),
                  const SizedBox(height: 2),
                  Text(
                    profile.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  Text(
                    wgMissing
                        ? 'WireGuard is not available on this PC'
                        : '${profile.type.label} · ${profile.serverLabel}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12.5,
                      color: wgMissing
                          ? BurrowColors.danger
                          : BurrowColors.muted,
                    ),
                  ),
                ],
              ),
            ),
            IconButton(
              tooltip: 'Edit profile',
              icon: const Icon(
                Icons.edit_outlined,
                size: 19,
                color: BurrowColors.muted,
              ),
              onPressed: onEdit,
            ),
          ],
        ),
      ),
    );
  }
}

/// Live details under the active profile: duration, traffic and a graph.
class _ConnectionPanel extends StatefulWidget {
  const _ConnectionPanel({required this.profile});
  final Profile profile;

  @override
  State<_ConnectionPanel> createState() => _ConnectionPanelState();
}

class _ConnectionPanelState extends State<_ConnectionPanel> {
  static const _points = 60;
  final _in = <double>[];
  final _out = <double>[];
  TrafficStats? _last;
  DateTime? _lastAt;
  Timer? _tick;

  @override
  void initState() {
    super.initState();
    _tick = Timer.periodic(const Duration(seconds: 1), (_) => _sample());
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  void _sample() {
    if (!mounted) return;
    final s = Services.of(context).connection.stats;
    final now = DateTime.now();
    if (s != null && _last != null && _lastAt != null) {
      final secs = now.difference(_lastAt!).inMilliseconds / 1000;
      if (secs > 0) {
        _in.add(((s.bytesIn - _last!.bytesIn).clamp(0, 1 << 40)) / secs);
        _out.add(((s.bytesOut - _last!.bytesOut).clamp(0, 1 << 40)) / secs);
      }
    } else {
      _in.add(0);
      _out.add(0);
    }
    if (_in.length > _points) _in.removeAt(0);
    if (_out.length > _points) _out.removeAt(0);
    _last = s;
    _lastAt = now;
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final c = Services.of(context).connection;
    final status = c.status;
    final stats = c.stats;
    if (c.state == VpnState.error && c.error != null) {
      return Container(
        padding: const EdgeInsets.all(14),
        decoration: const BoxDecoration(
          color: Color(0xFFFDF0EF),
          border: Border(
            left: BorderSide(color: BurrowColors.danger, width: 3),
          ),
        ),
        child: SelectableText(c.error!, style: const TextStyle(fontSize: 13)),
      );
    }
    final connectedAt =
        status.connectedAtMillis == null || c.state != VpnState.connected
        ? null
        : DateTime.fromMillisecondsSinceEpoch(status.connectedAtMillis!);
    final rateIn = _in.isEmpty ? 0.0 : _in.last;
    final rateOut = _out.isEmpty ? 0.0 : _out.last;
    return Container(
      decoration: const BoxDecoration(
        color: Colors.white,
        border: Border(
          left: BorderSide(color: BurrowColors.line),
          right: BorderSide(color: BurrowColors.line),
          bottom: BorderSide(color: BurrowColors.line),
        ),
        borderRadius: BorderRadius.vertical(bottom: Radius.circular(6)),
      ),
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Caption('Connection stats'),
          const SizedBox(height: 10),
          TrafficChart(incoming: _in, outgoing: _out),
          const SizedBox(height: 6),
          Row(
            children: [
              _Legend(
                color: BurrowColors.moss,
                label: '↓ ${formatBytes(rateIn.round())}/s',
              ),
              const SizedBox(width: 16),
              _Legend(
                color: const Color(0xFF4A7FC1),
                label: '↑ ${formatBytes(rateOut.round())}/s',
              ),
            ],
          ),
          const SizedBox(height: 14),
          Wrap(
            spacing: 16,
            runSpacing: 12,
            children: [
              Fact(
                'Duration',
                connectedAt == null
                    ? '—'
                    : formatDuration(DateTime.now().difference(connectedAt)),
                width: 120,
              ),
              Fact(
                'Bytes in',
                stats == null ? '—' : formatBytes(stats.bytesIn),
                width: 120,
              ),
              Fact(
                'Bytes out',
                stats == null ? '—' : formatBytes(stats.bytesOut),
                width: 120,
              ),
              Fact(
                'Your VPN IP',
                c.state == VpnState.connected ? (status.tunnelIp ?? '—') : '—',
                width: 160,
              ),
              Fact(
                'Server',
                widget.profile.endpoints.isEmpty
                    ? '—'
                    : widget.profile.endpoints.first.toString(),
                width: 240,
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _Legend extends StatelessWidget {
  const _Legend({required this.color, required this.label});
  final Color color;
  final String label;

  @override
  Widget build(BuildContext context) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      Container(width: 10, height: 3, color: color),
      const SizedBox(width: 6),
      Text(
        label,
        style: const TextStyle(fontSize: 12, color: BurrowColors.muted),
      ),
    ],
  );
}

class _Empty extends StatelessWidget {
  const _Empty({required this.onImport, this.loadError});
  final VoidCallback onImport;
  final String? loadError;

  @override
  Widget build(BuildContext context) => Center(
    child: Padding(
      padding: const EdgeInsets.all(32),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const BurrowLogo(size: 64),
          const SizedBox(height: 20),
          const Text(
            'No profiles yet',
            style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600),
          ),
          const SizedBox(height: 6),
          const Text(
            'Import an OpenVPN .ovpn or WireGuard .conf file to get started.\nYou can also drop a file onto this window.',
            textAlign: TextAlign.center,
            style: TextStyle(color: BurrowColors.muted),
          ),
          const SizedBox(height: 20),
          FilledButton(
            onPressed: onImport,
            child: const Text('Import profile'),
          ),
          if (loadError != null) ...[
            const SizedBox(height: 16),
            Text(
              loadError!,
              textAlign: TextAlign.center,
              style: const TextStyle(color: BurrowColors.danger, fontSize: 12),
            ),
          ],
        ],
      ),
    ),
  );
}

class _DropOverlay extends StatelessWidget {
  const _DropOverlay();

  @override
  Widget build(BuildContext context) => Positioned.fill(
    child: IgnorePointer(
      child: Container(
        color: Colors.white.withValues(alpha: 0.9),
        padding: const EdgeInsets.all(20),
        child: DecoratedBox(
          decoration: BoxDecoration(
            border: Border.all(color: BurrowColors.moss, width: 2),
            borderRadius: BorderRadius.circular(8),
          ),
          child: const Center(
            child: Text(
              'Drop to import',
              style: TextStyle(
                fontSize: 18,
                color: BurrowColors.mossDark,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ),
      ),
    ),
  );
}
