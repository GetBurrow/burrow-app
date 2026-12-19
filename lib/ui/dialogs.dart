/// Import review and the prompts the connection controller needs.
library;

import 'package:material_ui/material_ui.dart';

import '../connection/connection_controller.dart';
import '../profiles/import_result.dart';
import '../profiles/profile.dart';

class ImportDecision {
  const ImportDecision(this.name, {required this.savePassword});
  final String name;
  final bool savePassword;
}

Future<ImportDecision?> showImportReview(
  BuildContext context,
  ImportResult r,
) => showDialog<ImportDecision>(
  context: context,
  builder: (_) => _ImportReview(r),
);

class _ImportReview extends StatefulWidget {
  const _ImportReview(this.r);
  final ImportResult r;

  @override
  State<_ImportReview> createState() => _ImportReviewState();
}

class _ImportReviewState extends State<_ImportReview> {
  late final _name = TextEditingController(text: widget.r.suggestedName);
  var _save = true;

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  void _submit() => Navigator.pop(
    context,
    ImportDecision(_name.text.trim(), savePassword: _save),
  );

  @override
  Widget build(BuildContext context) {
    final r = widget.r;
    final theme = Theme.of(context);
    final hasFileSecrets = r.password != null || r.keyPassword != null;
    return AlertDialog(
      title: const Text('Import profile'),
      content: SizedBox(
        width: 460,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              TextField(
                controller: _name,
                autofocus: true,
                decoration: const InputDecoration(labelText: 'Name'),
                onSubmitted: (_) => _submit(),
              ),
              const SizedBox(height: 16),
              _Fact('Type', r.type.label),
              _Fact(
                r.endpoints.length > 1 ? 'Servers' : 'Server',
                r.endpoints.isEmpty
                    ? '—'
                    : r.endpoints.map((e) => e.toString()).join('\n'),
              ),
              if (r.type == ProfileType.openvpn)
                _Fact(
                  'Sign-in',
                  [
                    if (r.needsCredentials) 'Username and password',
                    if (r.staticChallenge != null) 'One-time code',
                    if (r.keyEncrypted) 'Private key passphrase',
                    if (!r.needsCredentials && !r.keyEncrypted)
                      'Certificate only',
                  ].join(' + '),
                ),
              if (r.username != null) _Fact('Username', r.username!),
              if (hasFileSecrets)
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  value: _save,
                  onChanged: (v) => setState(() => _save = v ?? false),
                  title: const Text(
                    'Save the password from the credentials file',
                  ),
                  subtitle: const Text(
                    'Encrypted for your Windows account only.',
                  ),
                ),
              if (r.warnings.isNotEmpty) ...[
                const SizedBox(height: 12),
                for (final w in r.warnings)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Icon(
                          Icons.info_outline,
                          size: 18,
                          color: theme.colorScheme.secondary,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(w, style: theme.textTheme.bodySmall),
                        ),
                      ],
                    ),
                  ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton(onPressed: _submit, child: const Text('Import')),
      ],
    );
  }
}

class _Fact extends StatelessWidget {
  const _Fact(this.label, this.value);
  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 90,
            child: Text(
              label,
              style: t.bodyMedium?.copyWith(
                color: Theme.of(context).colorScheme.outline,
              ),
            ),
          ),
          Expanded(child: SelectableText(value, style: t.bodyMedium)),
        ],
      ),
    );
  }
}

/// Dialog-based [Prompter] for the connection controller.
class DialogPrompter implements Prompter {
  DialogPrompter(this.navigatorKey);
  final GlobalKey<NavigatorState> navigatorKey;

  BuildContext? get _ctx => navigatorKey.currentContext;

  @override
  Future<CredentialAnswer?> askCredentials(
    Profile profile, {
    String? username,
    bool passwordSaved = false,
    String? error,
  }) async {
    final ctx = _ctx;
    if (ctx == null) return null;
    return showDialog<CredentialAnswer>(
      context: ctx,
      builder: (_) => _CredentialsDialog(
        profile,
        username: username,
        passwordSaved: passwordSaved,
        error: error,
      ),
    );
  }

  @override
  Future<String?> askChallenge(
    Profile profile,
    String text, {
    required bool echo,
  }) async {
    final ctx = _ctx;
    if (ctx == null) return null;
    final a = await showDialog<SecretAnswer>(
      context: ctx,
      builder: (_) => _SecretDialog(
        title: 'Verification for ${profile.name}',
        label: text.isEmpty ? 'Response' : text,
        obscure: !echo,
        allowSave: false,
      ),
    );
    return a?.value;
  }

  @override
  Future<SecretAnswer?> askKeyPassword(Profile profile, {String? error}) async {
    final ctx = _ctx;
    if (ctx == null) return null;
    return showDialog<SecretAnswer>(
      context: ctx,
      builder: (_) => _SecretDialog(
        title: 'Private key passphrase',
        message:
            'The private key in "${profile.name}" is protected by a passphrase.',
        label: 'Passphrase',
        error: error,
        obscure: true,
        allowSave: true,
      ),
    );
  }
}

class _CredentialsDialog extends StatefulWidget {
  const _CredentialsDialog(
    this.profile, {
    this.username,
    this.passwordSaved = false,
    this.error,
  });
  final Profile profile;
  final String? username;
  final bool passwordSaved;
  final String? error;

  @override
  State<_CredentialsDialog> createState() => _CredentialsDialogState();
}

class _CredentialsDialogState extends State<_CredentialsDialog> {
  late final _user = TextEditingController(text: widget.username ?? '');
  final _pass = TextEditingController();
  final _otp = TextEditingController();
  late var _save = widget.passwordSaved;
  var _show = false;

  @override
  void dispose() {
    _user.dispose();
    _pass.dispose();
    _otp.dispose();
    super.dispose();
  }

  bool get _valid =>
      _user.text.trim().isNotEmpty &&
      (_pass.text.isNotEmpty || widget.passwordSaved) &&
      (widget.profile.staticChallenge == null || _otp.text.trim().isNotEmpty);

  void _submit() {
    if (!_valid) return;
    Navigator.pop(
      context,
      CredentialAnswer(
        username: _user.text.trim(),
        password: _pass.text,
        challengeResponse: widget.profile.staticChallenge == null
            ? null
            : _otp.text.trim(),
        save: _save,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final challenge = widget.profile.staticChallenge;
    final hasUser = (widget.username ?? '').isNotEmpty;
    return AlertDialog(
      title: Text('Sign in to ${widget.profile.name}'),
      content: SizedBox(
        width: 400,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (widget.error != null) ...[
              Text(
                widget.error!,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
              const SizedBox(height: 12),
            ],
            TextField(
              controller: _user,
              autofocus: !hasUser,
              decoration: const InputDecoration(labelText: 'Username'),
              onChanged: (_) => setState(() {}),
              onSubmitted: (_) => _submit(),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _pass,
              autofocus: hasUser,
              obscureText: !_show,
              decoration: InputDecoration(
                labelText: 'Password',
                helperText: widget.passwordSaved
                    ? 'Leave empty to use the saved password'
                    : null,
                suffixIcon: IconButton(
                  tooltip: _show ? 'Hide' : 'Show',
                  icon: Icon(_show ? Icons.visibility_off : Icons.visibility),
                  onPressed: () => setState(() => _show = !_show),
                ),
              ),
              onChanged: (_) => setState(() {}),
              onSubmitted: (_) => _submit(),
            ),
            if (challenge != null) ...[
              const SizedBox(height: 12),
              TextField(
                controller: _otp,
                obscureText: !challenge.echo,
                decoration: InputDecoration(
                  labelText: challenge.text.isEmpty
                      ? 'One-time code'
                      : challenge.text,
                ),
                onChanged: (_) => setState(() {}),
                onSubmitted: (_) => _submit(),
              ),
            ],
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              value: _save,
              onChanged: (v) => setState(() => _save = v ?? false),
              title: const Text('Save password'),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: _valid ? _submit : null,
          child: const Text('Connect'),
        ),
      ],
    );
  }
}

class _SecretDialog extends StatefulWidget {
  const _SecretDialog({
    required this.title,
    required this.label,
    required this.obscure,
    required this.allowSave,
    this.message,
    this.error,
  });
  final String title;
  final String label;
  final String? message;
  final String? error;
  final bool obscure;
  final bool allowSave;

  @override
  State<_SecretDialog> createState() => _SecretDialogState();
}

class _SecretDialogState extends State<_SecretDialog> {
  final _c = TextEditingController();
  var _save = false;

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  void _submit() {
    if (_c.text.isEmpty) return;
    Navigator.pop(context, SecretAnswer(_c.text, save: _save));
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(widget.title),
    content: SizedBox(
      width: 400,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (widget.message != null) ...[
            Text(widget.message!),
            const SizedBox(height: 12),
          ],
          if (widget.error != null) ...[
            Text(
              widget.error!,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
            const SizedBox(height: 12),
          ],
          TextField(
            controller: _c,
            autofocus: true,
            obscureText: widget.obscure,
            decoration: InputDecoration(labelText: widget.label),
            onChanged: (_) => setState(() {}),
            onSubmitted: (_) => _submit(),
          ),
          if (widget.allowSave)
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              value: _save,
              onChanged: (v) => setState(() => _save = v ?? false),
              title: const Text('Remember'),
            ),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Cancel'),
      ),
      FilledButton(
        onPressed: _c.text.isEmpty ? null : _submit,
        child: const Text('Continue'),
      ),
    ],
  );
}

Future<String?> showRenameDialog(BuildContext context, String current) {
  final c = TextEditingController(text: current);
  return showDialog<String>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: const Text('Rename profile'),
      content: SizedBox(
        width: 380,
        child: TextField(
          controller: c,
          autofocus: true,
          decoration: const InputDecoration(labelText: 'Name'),
          onSubmitted: (v) => Navigator.pop(ctx, v.trim()),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(ctx, c.text.trim()),
          child: const Text('Rename'),
        ),
      ],
    ),
  ).whenComplete(c.dispose);
}

Future<bool> confirm(
  BuildContext context, {
  required String title,
  required String message,
  required String action,
}) async =>
    await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: SizedBox(width: 380, child: Text(message)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(ctx).colorScheme.error,
            ),
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(action),
          ),
        ],
      ),
    ) ??
    false;
