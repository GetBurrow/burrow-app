import 'package:material_ui/material_ui.dart';

import '../profiles/profile.dart';
import '../services.dart';
import 'dialogs.dart';
import 'theme.dart';
import 'widgets.dart';

/// Edit a profile: name, saved username/password, import notes, delete.
class ProfilePage extends StatefulWidget {
  const ProfilePage({super.key, required this.profileId});
  final String profileId;

  @override
  State<ProfilePage> createState() => _ProfilePageState();
}

class _ProfilePageState extends State<ProfilePage> {
  late final TextEditingController _name;
  late final TextEditingController _user;

  @override
  void initState() {
    super.initState();
    final p = Services.of(context).store.byId(widget.profileId);
    _name = TextEditingController(text: p?.name ?? '');
    _user = TextEditingController(text: p?.username ?? '');
  }

  @override
  void dispose() {
    _name.dispose();
    _user.dispose();
    super.dispose();
  }

  Future<void> _save(Profile p) async {
    final s = Services.of(context);
    final name = _name.text.trim();
    final user = _user.text.trim();
    await s.store.update(
      p.copyWith(
        name: name.isEmpty ? p.name : name,
        username: user.isEmpty ? null : user,
        clearUsername: user.isEmpty,
      ),
    );
    if (mounted) Navigator.pop(context);
  }

  Future<void> _delete(Profile p) async {
    final s = Services.of(context);
    final ok = await confirm(
      context,
      title: 'Delete profile?',
      message:
          '"${p.name}" and any saved passwords are removed from this PC. The original file is not touched.',
      action: 'Delete',
    );
    if (!ok) return;
    if (s.connection.isActive(p)) await s.connection.disconnect();
    await s.store.remove(p.id);
    if (mounted) Navigator.pop(context);
  }

  String _date(DateTime d) {
    final l = d.toLocal();
    String two(int n) => n.toString().padLeft(2, '0');
    return '${l.year}-${two(l.month)}-${two(l.day)} ${two(l.hour)}:${two(l.minute)}';
  }

  @override
  Widget build(BuildContext context) {
    final s = Services.of(context);
    return ListenableBuilder(
      listenable: s.store,
      builder: (context, _) {
        final p = s.store.byId(widget.profileId);
        if (p == null) return const Scaffold();
        final secrets = s.store.secretsFor(p.id);
        return Scaffold(
          appBar: AppBar(
            title: const Text('Edit Profile'),
            actions: [
              TextButton(
                onPressed: () => _save(p),
                child: const Text(
                  'SAVE',
                  style: TextStyle(
                    color: Colors.white,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
          body: ListView(
            padding: const EdgeInsets.all(20),
            children: [
              const Caption('Profile name'),
              const SizedBox(height: 6),
              TextField(controller: _name),
              if (p.needsCredentials) ...[
                const SizedBox(height: 16),
                const Caption('Username'),
                const SizedBox(height: 6),
                TextField(controller: _user),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        secrets.password == null ? 'Password is not saved.' : 'Password is saved (encrypted for your Windows account).',
                        style: const TextStyle(
                          fontSize: 13,
                          color: BurrowColors.muted,
                        ),
                      ),
                    ),
                    if (!secrets.isEmpty)
                      TextButton(
                        onPressed: () => s.store.forgetSecrets(p.id),
                        child: const Text('Forget'),
                      ),
                  ],
                ),
              ] else if (!secrets.isEmpty) ...[
                const SizedBox(height: 12),
                Row(
                  children: [
                    const Expanded(
                      child: Text(
                        'Key passphrase is saved.',
                        style: TextStyle(
                          fontSize: 13,
                          color: BurrowColors.muted,
                        ),
                      ),
                    ),
                    TextButton(
                      onPressed: () => s.store.forgetSecrets(p.id),
                      child: const Text('Forget'),
                    ),
                  ],
                ),
              ],
              const SizedBox(height: 20),
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Wrap(
                    spacing: 16,
                    runSpacing: 14,
                    children: [
                      Fact('Type', p.type.label, width: 140),
                      if (p.type == ProfileType.openvpn)
                        Fact(
                          'Sign-in',
                          [
                            if (p.needsCredentials) 'Username + password',
                            if (p.staticChallenge != null) 'One-time code',
                            if (p.keyEncrypted) 'Key passphrase',
                            if (!p.needsCredentials && !p.keyEncrypted)
                              'Certificate',
                          ].join(', '),
                          width: 200,
                        ),
                      Fact(
                        p.endpoints.length > 1 ? 'Servers' : 'Server',
                        p.endpoints.isEmpty ? '—' : p.endpoints.join('\n'),
                        width: 360,
                      ),
                      if (p.sourceFileName != null)
                        Fact('Imported from', p.sourceFileName!, width: 200),
                      Fact('Imported', _date(p.importedAt), width: 140),
                      if (p.lastConnectedAt != null)
                        Fact(
                          'Last connected',
                          _date(p.lastConnectedAt!),
                          width: 140,
                        ),
                    ],
                  ),
                ),
              ),
              if (p.warnings.isNotEmpty) ...[
                const SizedBox(height: 16),
                const Caption('Import notes'),
                const SizedBox(height: 6),
                for (final w in p.warnings)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 6),
                    child: Text('•  $w', style: const TextStyle(fontSize: 13)),
                  ),
              ],
              const SizedBox(height: 28),
              Align(
                alignment: Alignment.centerLeft,
                child: OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                    foregroundColor: BurrowColors.danger,
                  ),
                  onPressed: () => _delete(p),
                  icon: const Icon(Icons.delete_outline, size: 18),
                  label: const Text('Delete profile'),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}
