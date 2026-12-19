import 'package:burrow_engine/burrow_engine.dart';
import 'package:material_ui/material_ui.dart';

import '../services.dart';
import '../update/updater.dart';
import 'dialogs.dart';
import 'theme.dart';

/// Strip at the top of Profiles when a newer Burrow is available.
class UpdateBanner extends StatelessWidget {
  const UpdateBanner({super.key});

  @override
  Widget build(BuildContext context) {
    final u = Services.of(context).updater;
    return ListenableBuilder(
      listenable: u,
      builder: (context, _) {
        final r = u.release;
        final show =
            r != null &&
            (u.state == UpdateState.available ||
                u.state == UpdateState.downloading ||
                u.state == UpdateState.installing ||
                (u.state == UpdateState.failed));
        if (!show) return const SizedBox.shrink();
        final busy =
            u.state == UpdateState.downloading ||
            u.state == UpdateState.installing;
        return Container(
          color: const Color(0xFFE6F2EA),
          padding: const EdgeInsets.fromLTRB(16, 10, 8, 10),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  const Icon(
                    Icons.system_update_alt,
                    size: 20,
                    color: BurrowColors.mossDark,
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      switch (u.state) {
                        UpdateState.downloading =>
                          'Downloading Burrow ${r.version.label()}…',
                        UpdateState.installing =>
                          'Installing… Burrow will restart.',
                        UpdateState.failed => u.error ?? 'The update failed.',
                        _ => 'Burrow ${r.version.label()} is available.',
                      },
                      style: TextStyle(
                        fontSize: 13.5,
                        color: u.state == UpdateState.failed
                            ? BurrowColors.danger
                            : BurrowColors.text,
                      ),
                    ),
                  ),
                  if (!busy)
                    FilledButton(
                      style: FilledButton.styleFrom(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 8,
                        ),
                      ),
                      onPressed: () => confirmAndInstall(context),
                      child: Text(
                        u.state == UpdateState.failed ? 'Try again' : 'Install',
                      ),
                    ),
                ],
              ),
              if (busy) ...[
                const SizedBox(height: 8),
                LinearProgressIndicator(
                  value: u.state == UpdateState.installing ? null : u.progress,
                  color: BurrowColors.moss,
                  backgroundColor: Colors.white,
                  minHeight: 3,
                ),
              ],
            ],
          ),
        );
      },
    );
  }
}

/// Explains the VPN drop and UAC prompt, then starts the update.
Future<void> confirmAndInstall(BuildContext context) async {
  final s = Services.of(context);
  final r = s.updater.release;
  if (r == null) return;
  final connected =
      s.connection.state != VpnState.disconnected &&
      s.connection.state != VpnState.error;
  final ok = await confirm(
    context,
    title: 'Install Burrow ${r.version.label()}?',
    message:
        '${connected ? 'Your VPN will disconnect while Burrow updates. ' : ''}'
        'Windows will ask for permission to make changes, then Burrow restarts '
        'by itself. Your profiles and saved passwords are kept.',
    action: 'Install',
  );
  if (ok) await s.updater.install();
}
