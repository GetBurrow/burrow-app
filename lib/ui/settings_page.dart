import 'package:material_ui/material_ui.dart';

import '../services.dart';
import '../version.dart';
import 'theme.dart';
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
              child: const Text(
                'Burrow $appVersion · Bowyer Digital\n'
                'OpenVPN 2.6 (ovpn-dco / TAP-Windows6) and WireGuard (wireguard-nt).\n'
                'Profiles and saved passwords are encrypted for your Windows account (DPAPI).',
                style: TextStyle(fontSize: 13, height: 1.5),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
