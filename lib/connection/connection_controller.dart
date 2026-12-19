/// Connects profiles through the engine, asking the user for whatever the
/// profile needs (username/password, OTP, key passphrase) along the way.
library;

import 'dart:async';
import 'dart:convert';

import 'package:burrow_engine/burrow_engine.dart';
import 'package:flutter/foundation.dart';

import '../profiles/profile.dart';
import '../profiles/profile_store.dart';
import '../settings.dart';

class CredentialAnswer {
  const CredentialAnswer({
    required this.username,
    required this.password,
    this.challengeResponse,
    this.save = false,
  });
  final String username;
  final String password;

  /// Static challenge (OTP) response, if the profile has one.
  final String? challengeResponse;

  /// Remember the password for next time.
  final bool save;
}

class SecretAnswer {
  const SecretAnswer(this.value, {this.save = false});
  final String value;
  final bool save;
}

/// Implemented by the UI (dialogs). Returning null cancels the connection.
abstract class Prompter {
  Future<CredentialAnswer?> askCredentials(
    Profile profile, {
    String? username,
    bool passwordSaved,
    String? error,
  });

  /// Dynamic (CRV1) challenge from the server.
  Future<String?> askChallenge(
    Profile profile,
    String text, {
    required bool echo,
  });

  Future<SecretAnswer?> askKeyPassword(Profile profile, {String? error});
}

/// `CRV1:flags:state_id:username_b64:text` from the server.
class DynamicChallenge {
  DynamicChallenge._(
    this.stateId,
    this.username,
    this.text, {
    required this.echo,
  });
  final String stateId;
  final String username;
  final String text;
  final bool echo;

  static DynamicChallenge? parse(String raw) {
    if (!raw.startsWith('CRV1:')) return null;
    final parts = raw.substring(5).split(':');
    if (parts.length < 4) return null;
    String user;
    try {
      user = utf8.decode(base64.decode(parts[2]));
    } catch (_) {
      user = '';
    }
    return DynamicChallenge._(
      parts[1],
      user,
      parts.sublist(3).join(':'),
      echo: parts[0].split(',').contains('E'),
    );
  }

  String responsePassword(String response) => 'CRV1::$stateId::$response';
}

/// `SCRV1:base64(password):base64(response)` for static challenges.
String staticChallengePassword(String password, String response) =>
    'SCRV1:${base64.encode(utf8.encode(password))}:${base64.encode(utf8.encode(response))}';

class ConnectionController extends ChangeNotifier {
  ConnectionController(this.engine, this.store, this.settings);

  final VpnEngine engine;
  final ProfileStore store;
  final Settings settings;
  Prompter? prompter;

  EngineStatus _status = EngineStatus(state: VpnState.disconnected);
  TrafficStats? _stats;
  String? _activeId;
  String? _error;
  bool _wireGuard = false;
  bool _busy = false;

  /// What the last attempt used, for retries after a challenge or a wrong
  /// key passphrase.
  _Attempt? _attempt;
  StreamSubscription<EngineStatus>? _statusSub;
  StreamSubscription<TrafficStats>? _statsSub;

  EngineStatus get status => _status;
  VpnState get state => _status.state;
  TrafficStats? get stats => _stats;

  /// The profile that is connected or being connected.
  String? get activeId => _activeId;
  Profile? get activeProfile => store.byId(_activeId);

  /// Friendly error from the last attempt, cleared by the next one.
  String? get error => _error;
  bool get wireGuardAvailable => _wireGuard;

  /// Prompting / preparing, before the engine reports anything.
  bool get busy => _busy;

  bool get isUp =>
      state == VpnState.connected ||
      state == VpnState.connecting ||
      state == VpnState.reconnecting ||
      state == VpnState.disconnecting;

  bool isActive(Profile p) => p.id == _activeId && (isUp || _busy);

  Future<void> init() async {
    _statusSub = engine.statusStream.listen(_onStatus);
    _statsSub = engine.statsStream.listen((s) {
      _stats = s;
      notifyListeners();
    });
    try {
      _status = await engine.currentStatus();
      if (_status.serverId != null && _status.serverId!.isNotEmpty) {
        _activeId = _status.serverId;
      }
    } catch (_) {}
    unawaited(refreshWireGuard());
    notifyListeners();
  }

  Future<void> refreshWireGuard() async {
    try {
      _wireGuard = await engine.supportsWireGuard();
    } catch (_) {
      _wireGuard = false;
    }
    notifyListeners();
  }

  @override
  void dispose() {
    _statusSub?.cancel();
    _statsSub?.cancel();
    super.dispose();
  }

  // ----------------------------------------------------------------- connect

  Future<void> toggle(Profile p) async {
    if (isActive(p)) {
      await disconnect();
    } else {
      await connect(p);
    }
  }

  Future<void> connect(Profile profile) async {
    if (_busy) return;
    _busy = true;
    _error = null;
    _activeId = profile.id;
    _stats = null;
    notifyListeners();
    try {
      final attempt = await _prepare(profile);
      if (attempt == null) {
        _activeId = isUp ? _activeId : null;
        return;
      }
      await _start(attempt);
    } finally {
      _busy = false;
      notifyListeners();
    }
  }

  Future<void> disconnect() async {
    _attempt = null;
    _error = null;
    await engine.disconnect();
  }

  /// Gathers credentials. Null when the user cancelled.
  Future<_Attempt?> _prepare(Profile profile, {String? error}) async {
    if (profile.type == ProfileType.wireguard) {
      if (!_wireGuard) await refreshWireGuard();
      return _Attempt(profile);
    }
    final saved = store.secretsFor(profile.id);
    var username = '';
    var password = '';
    if (profile.needsCredentials) {
      final needAsk =
          error != null ||
          profile.username == null ||
          saved.password == null ||
          profile.staticChallenge != null;
      if (needAsk) {
        final answer = await prompter?.askCredentials(
          profile,
          username: profile.username,
          passwordSaved: saved.password != null && error == null,
          error: error,
        );
        if (answer == null) return null;
        username = answer.username;
        password = answer.password.isEmpty && error == null
            ? (saved.password ?? '')
            : answer.password;
        if (profile.username != username) {
          await store.update(profile.copyWith(username: username));
        }
        if (answer.save && answer.password.isNotEmpty) {
          await store.saveSecrets(
            profile.id,
            SavedSecrets(
              password: answer.password,
              keyPassword: saved.keyPassword,
            ),
          );
        } else if (!answer.save && saved.password != null) {
          await store.saveSecrets(
            profile.id,
            SavedSecrets(keyPassword: saved.keyPassword),
          );
        }
        final response = answer.challengeResponse;
        if (profile.staticChallenge != null && response != null) {
          password = staticChallengePassword(password, response);
        }
      } else {
        username = profile.username!;
        password = saved.password!;
      }
    }
    var keyPassword = saved.keyPassword;
    if (profile.keyEncrypted && keyPassword == null) {
      final a = await prompter?.askKeyPassword(profile);
      if (a == null) return null;
      keyPassword = a.value;
      if (a.save) {
        await store.saveSecrets(
          profile.id,
          SavedSecrets(
            password: store.secretsFor(profile.id).password,
            keyPassword: a.value,
          ),
        );
      }
    }
    return _Attempt(
      profile,
      username: username,
      password: password,
      keyPassword: keyPassword,
    );
  }

  Future<void> _start(_Attempt a) async {
    _attempt = a;
    final p = a.profile;
    settings.lastProfileId = p.id;
    await engine.connect(
      ConnectRequest(
        vpnProtocol: p.type == ProfileType.wireguard
            ? VpnProtocol.wireguard
            : VpnProtocol.openvpn,
        serverId: p.id,
        serverName: p.name,
        config: p.config,
        username: a.username,
        password: a.password,
        privateKeyPassword: a.keyPassword,
        killSwitch: settings.killSwitch,
      ),
    );
  }

  // ------------------------------------------------------------------ status

  void _onStatus(EngineStatus s) {
    final previous = _status.state;
    _status = s;
    if (s.serverId != null && s.serverId!.isNotEmpty) _activeId = s.serverId;
    if (s.state == VpnState.connected && previous != VpnState.connected) {
      final p = activeProfile;
      if (p != null) {
        unawaited(store.update(p.copyWith(lastConnectedAt: DateTime.now())));
      }
    }
    if (s.state == VpnState.disconnected) _stats = null;
    if (s.state == VpnState.error) {
      unawaited(_handleError(s));
    }
    notifyListeners();
  }

  Future<void> _handleError(EngineStatus s) async {
    final attempt = _attempt;
    final profile = attempt == null ? null : store.byId(attempt.profile.id);
    final code = s.errorCode;
    if (profile == null || attempt == null) {
      _error = describeError(code, s.errorMessage);
      notifyListeners();
      return;
    }
    switch (code) {
      case VpnErrorCode.challenge:
        final c = DynamicChallenge.parse(s.errorMessage ?? '');
        if (c == null) break;
        _busy = true;
        notifyListeners();
        try {
          final response = await prompter?.askChallenge(
            profile,
            c.text,
            echo: c.echo,
          );
          if (response == null) {
            _activeId = null;
            return;
          }
          await _start(
            _Attempt(
              profile,
              username: c.username.isEmpty ? attempt.username : c.username,
              password: c.responsePassword(response),
              keyPassword: attempt.keyPassword,
            ),
          );
        } finally {
          _busy = false;
          notifyListeners();
        }
        return;
      case VpnErrorCode.privateKeyPassword:
        final saved = store.secretsFor(profile.id);
        if (saved.keyPassword != null) {
          await store.saveSecrets(
            profile.id,
            SavedSecrets(password: saved.password),
          );
        }
        _busy = true;
        notifyListeners();
        try {
          final a = await prompter?.askKeyPassword(
            profile,
            error: attempt.keyPassword == null
                ? null
                : 'That passphrase did not work.',
          );
          if (a == null) {
            _activeId = null;
            return;
          }
          if (a.save) {
            await store.saveSecrets(
              profile.id,
              SavedSecrets(
                password: store.secretsFor(profile.id).password,
                keyPassword: a.value,
              ),
            );
          }
          await _start(
            _Attempt(
              profile,
              username: attempt.username,
              password: attempt.password,
              keyPassword: a.value,
            ),
          );
        } finally {
          _busy = false;
          notifyListeners();
        }
        return;
      case VpnErrorCode.authFailed:
        // A saved password that the server rejects is forgotten, so the
        // next attempt asks again.
        final saved = store.secretsFor(profile.id);
        if (saved.password != null) {
          await store.saveSecrets(
            profile.id,
            SavedSecrets(keyPassword: saved.keyPassword),
          );
        }
    }
    _error = describeError(code, s.errorMessage);
    notifyListeners();
  }
}

class _Attempt {
  _Attempt(
    this.profile, {
    this.username = '',
    this.password = '',
    this.keyPassword,
  });
  final Profile profile;
  final String username;
  final String password;
  final String? keyPassword;
}

/// User-facing text for an engine error.
String describeError(String? code, String? message) {
  final detail = (message == null || message.isEmpty) ? '' : ' ($message)';
  return switch (code) {
    VpnErrorCode.authFailed => 'The server rejected your username or password.',
    VpnErrorCode.timeout => 'The server did not respond in time.$detail',
    VpnErrorCode.networkUnreachable =>
      'Could not reach the server. Check your internet connection.',
    VpnErrorCode.configInvalid => 'The profile could not be used$detail.',
    VpnErrorCode.engineMissing =>
      message ?? 'Burrow\'s VPN components are missing. Reinstall Burrow.',
    VpnErrorCode.permissionDenied =>
      message ?? 'Windows refused to start the VPN.',
    VpnErrorCode.privateKeyPassword => 'The private key passphrase is wrong.',
    _ => message ?? 'The connection failed.',
  };
}
