import 'package:material_ui/material_ui.dart';

import '../services.dart';
import '../update/updater.dart';
import '../version.dart';
import 'theme.dart';
import 'update_banner.dart';
import 'widgets.dart';

class SettingsPage extends StatelessWidget {
  const SettingsPage({super.key});

  @override
  Widget build(BuildContext context) {
    final s = Services.of(context);
    Widget row(
      String title,
      String subtitle,
      bool value,
      ValueChanged<bool> onChanged,
    ) => Container(
      color: Colors.white,
      padding: const EdgeInsets.fromLTRB(16, 12, 12, 12),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: const TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  subtitle,
                  style: const TextStyle(
                    fontSize: 12.5,
                    color: BurrowColors.muted,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 12),
          VpnToggle(on: value, busy: false, onChanged: () => onChanged(!value)),
        ],
      ),
    );
    return Scaffold(
      appBar: AppBar(title: const Text('Settings')),
      body: ListenableBuilder(
        listenable: Listenable.merge([s.settings, s.connection]),
        builder: (context, _) => ListView(
          padding: const EdgeInsets.symmetric(vertical: 16),
          children: [
            const Padding(
              padding: EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: Caption('Connection'),
            ),
            row(
              'Kill switch',
              'Keep traffic inside the tunnel while it reconnects. WireGuard full-tunnel profiles also '
                  'block everything outside the tunnel while connected. Applies to the next connection.',
              s.settings.killSwitch,
              (v) => s.settings.killSwitch = v,
            ),
            const Divider(),
            row(
              'Keep running in the notification area',
              'Closing the window hides Burrow instead of quitting.',
              s.settings.closeToTray,
              (v) => s.settings.closeToTray = v,
            ),
            const SizedBox(height: 24),
            const Padding(
              padding: EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: Caption('WireGuard'),
            ),
            Container(
              color: Colors.white,
              padding: const EdgeInsets.fromLTRB(16, 12, 8, 12),
              child: Row(
                children: [
                  Icon(
                    s.connection.wireGuardAvailable
                        ? Icons.check_circle
                        : Icons.error_outline,
                    size: 18,
                    color: s.connection.wireGuardAvailable
                        ? BurrowColors.moss
                        : BurrowColors.danger,
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      s.connection.wireGuardAvailable ? 'Available' : 'Not available: the Burrow Helper service is not running or wireguard.dll is missing.',
                      style: const TextStyle(fontSize: 13),
                    ),
                  ),
                  TextButton(
                    onPressed: s.connection.refreshWireGuard,
                    child: const Text('Check again'),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 24),
            const Padding(
              padding: EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: Caption('About'),
            ),
            Container(
              color: Colors.white,
              padding: const EdgeInsets.all(16),
              child: Text(
                'Burrow ${appBuild > 0 ? '$appVersion (build $appBuild)' : appVersion} · Bowyer Digital\n'
                'OpenVPN 2.6 (ovpn-dco / TAP-Windows6) and WireGuard (wireguard-nt).\n'
                'Profiles and saved passwords are encrypted for your Windows account (DPAPI).',
                style: const TextStyle(fontSize: 13, height: 1.5),
              ),
            ),
            const Divider(),
            const _UpdateRow(),
          ],
        ),
      ),
    );
  }
}

/// "Check for updates" with the current status.
class _UpdateRow extends StatelessWidget {
  const _UpdateRow();

  @override
  Widget build(BuildContext context) {
    final u = Services.of(context).updater;
    return ListenableBuilder(
      listenable: u,
      builder: (context, _) {
        final (text, color) = !u.enabled
            ? ('Updates are off in development builds.', BurrowColors.muted)
            : switch (u.state) {
                UpdateState.checking => ('Checking…', BurrowColors.muted),
                UpdateState.upToDate => (
                  'Burrow is up to date.',
                  BurrowColors.muted,
                ),
                UpdateState.available => (
                  'Burrow ${u.release!.version.label()} is available.',
                  BurrowColors.mossDark,
                ),
                UpdateState.downloading => ('Downloading…', BurrowColors.muted),
                UpdateState.installing => ('Installing…', BurrowColors.muted),
                UpdateState.failed => (
                  u.error ?? 'Update failed.',
                  BurrowColors.danger,
                ),
                UpdateState.idle => (
                  'Checks for updates at start-up and every 6 hours.',
                  BurrowColors.muted,
                ),
              };
        return Container(
          color: Colors.white,
          padding: const EdgeInsets.fromLTRB(16, 10, 8, 10),
          child: Row(
            children: [
              Expanded(
                child: Text(text, style: TextStyle(fontSize: 13, color: color)),
              ),
              if (u.state == UpdateState.available)
                FilledButton(
                  onPressed: () => confirmAndInstall(context),
                  child: const Text('Install'),
                )
              else
                TextButton(
                  onPressed:
                      u.enabled &&
                          u.state != UpdateState.checking &&
                          u.state != UpdateState.downloading &&
                          u.state != UpdateState.installing
                      ? () => u.check(userAsked: true)
                      : null,
                  child: const Text('Check for updates'),
                ),
            ],
          ),
        );
      },
    );
  }
}
