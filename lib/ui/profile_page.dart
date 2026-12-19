import 'package:material_ui/material_ui.dart';

import '../profiles/profile.dart';
import '../profiles/profile_store.dart';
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
  final _password = TextEditingController();
  final _keyPassword = TextEditingController();
  bool _showPassword = false;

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
    _password.dispose();
    _keyPassword.dispose();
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
    // A typed password or passphrase replaces the saved one; an empty
    // field keeps whatever is saved.
    final saved = s.store.secretsFor(p.id);
    final password = _password.text;
    final keyPassword = _keyPassword.text;
    if (password.isNotEmpty || keyPassword.isNotEmpty) {
      await s.store.saveSecrets(
        p.id,
        SavedSecrets(
          password: password.isNotEmpty ? password : saved.password,
          keyPassword: keyPassword.isNotEmpty ? keyPassword : saved.keyPassword,
        ),
      );
    }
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
                const SizedBox(height: 16),
                _SecretField(
                  label: 'Password',
                  controller: _password,
                  saved: secrets.password != null,
                  obscure: !_showPassword,
                  onToggleObscure: () =>
                      setState(() => _showPassword = !_showPassword),
                  onForget: () => s.store.saveSecrets(
                    p.id,
                    SavedSecrets(keyPassword: secrets.keyPassword),
                  ),
                  note: p.staticChallenge != null
                      ? 'You will still be asked for a one-time code each time you connect.'
                      : null,
                ),
              ],
              if (p.keyEncrypted) ...[
                const SizedBox(height: 16),
                _SecretField(
                  label: 'Private key passphrase',
                  controller: _keyPassword,
                  saved: secrets.keyPassword != null,
                  obscure: !_showPassword,
                  onToggleObscure: () =>
                      setState(() => _showPassword = !_showPassword),
                  onForget: () => s.store.saveSecrets(
                    p.id,
                    SavedSecrets(password: secrets.password),
                  ),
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

/// Password-style field. Leaving it empty keeps the saved value; typing
/// replaces it when the profile is saved.
class _SecretField extends StatelessWidget {
  const _SecretField({
    required this.label,
    required this.controller,
    required this.saved,
    required this.obscure,
    required this.onToggleObscure,
    required this.onForget,
    this.note,
  });
  final String label;
  final TextEditingController controller;
  final bool saved;
  final bool obscure;
  final VoidCallback onToggleObscure;
  final VoidCallback onForget;
  final String? note;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Caption(label),
      const SizedBox(height: 6),
      TextField(
        controller: controller,
        obscureText: obscure,
        decoration: InputDecoration(
          hintText: saved ? '•••••••• (saved, type to replace)' : 'Not saved',
          suffixIcon: IconButton(
            tooltip: obscure ? 'Show' : 'Hide',
            icon: Icon(
              obscure
                  ? Icons.visibility_outlined
                  : Icons.visibility_off_outlined,
              size: 18,
            ),
            onPressed: onToggleObscure,
          ),
        ),
      ),
      const SizedBox(height: 4),
      Row(
        children: [
          Expanded(
            child: Text(
              note ??
                  (saved
                      ? 'Encrypted for your Windows account.'
                      : 'Type it here to connect without being asked.'),
              style: const TextStyle(fontSize: 12.5, color: BurrowColors.muted),
            ),
          ),
          if (saved)
            TextButton(onPressed: onForget, child: const Text('Forget')),
        ],
      ),
    ],
  );
}
