/// Platform-independent state machine for one OpenVPN session.
///
/// It consumes management-interface events plus lifecycle signals from the
/// platform launcher (process started / exited, user stop, timeout) and
/// produces [EngineStatus] / [TrafficStats] updates and management commands.
/// It does no I/O itself, which keeps it fully unit-testable.
library;

import '../../burrow_engine.dart';
import 'management_client.dart';

typedef ErrorInfo = ({String code, String message});

class SessionMachine {
  SessionMachine({
    required this.serverId,
    required this.username,
    required this.password,
    this.privateKeyPassword,
    required this.sendCommand,
    required this.onStatus,
    required this.onStats,
    this.onLog,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  /// Every diagnostic line, for the support log (scrubbed by the receiver).
  final void Function(String line)? onLog;

  final String serverId;
  final String username;
  final String password;

  /// Passphrase for an encrypted private key, if the user gave one.
  final String? privateKeyPassword;
  bool _sentKeyPassword = false;

  /// Sends a single management command line.
  final void Function(String command) sendCommand;
  final void Function(EngineStatus status) onStatus;
  final void Function(TrafficStats stats) onStats;
  final DateTime Function() _clock;

  EngineStatus _status = EngineStatus(state: VpnState.disconnected);
  EngineStatus get status => _status;

  bool _managementUp = false;
  bool _everConnected = false;
  bool _stopRequested = false;
  bool _finished = false;
  ErrorInfo? _pendingError;
  int? _connectedAt;
  String? _tunnelIp;
  final _log = <String>[];
  static const _logCapacity = 60;

  bool get isFinished => _finished;
  bool get stopRequested => _stopRequested;
  bool get everConnected => _everConnected;
  bool get managementUp => _managementUp;
  ErrorInfo? get pendingError => _pendingError;
  List<String> get recentLog => List.unmodifiable(_log);

  // ---------------------------------------------------------------- inputs

  /// The launcher started (or is about to start) OpenVPN.
  void onLaunching() => _emit(VpnState.connecting);

  /// Management socket connected and authenticated.
  ///
  /// Turns on real-time notifications and releases the hold so OpenVPN
  /// starts connecting. If the user already pressed disconnect (e.g. while
  /// the polkit dialog was up) we stop immediately instead.
  void onManagementReady({bool reattached = false}) {
    if (_finished) return;
    _managementUp = true;
    sendCommand('state on');
    sendCommand('bytecount 1');
    sendCommand('log on');
    if (_stopRequested) {
      sendCommand('signal SIGTERM');
      return;
    }
    if (!reattached) sendCommand('hold release');
  }

  /// Applies the current state reported by the `state` command after
  /// re-attaching to an already running OpenVPN (app restarted).
  void onReattachedState(StateEvent current) {
    _everConnected = current.name == 'CONNECTED';
    if (_everConnected) {
      // We don't know when it really connected; use the OpenVPN timestamp.
      _connectedAt = current.timestamp > 0
          ? current.timestamp * 1000
          : _clock().millisecondsSinceEpoch;
    }
    onEvent(current);
  }

  void onEvent(ManagementEvent event) {
    if (_finished) return;
    switch (event) {
      case StateEvent():
        _onState(event);
      case ByteCountEvent(:final bytesIn, :final bytesOut):
        onStats(TrafficStats(bytesIn: bytesIn, bytesOut: bytesOut));
      case NeedAuthEvent():
        if (_stopRequested) return;
        sendCommand('username "Auth" ${quoteManagementArg(username)}');
        sendCommand('password "Auth" ${quoteManagementArg(password)}');
      case AuthFailedEvent(:final detail):
        final crv1 = RegExp(r"CRV1:[^']*").firstMatch(detail);
        if (crv1 != null) {
          // Dynamic challenge: the app asks the user and reconnects with the
          // response.
          _fail(VpnErrorCode.challenge, crv1.group(0)!);
        } else if (detail.contains("'Private Key'")) {
          _fail(
            VpnErrorCode.privateKeyPassword,
            'The private key passphrase is wrong.',
          );
        } else {
          _fail(
            VpnErrorCode.authFailed,
            'The server rejected your username or password.',
          );
        }
      case NeedOtherPasswordEvent(:final what):
        if (_stopRequested) return;
        final keyPw = privateKeyPassword;
        if (what == 'Private Key' && keyPw != null && !_sentKeyPassword) {
          _sentKeyPassword = true;
          sendCommand('password "Private Key" ${quoteManagementArg(keyPw)}');
        } else if (what == 'Private Key') {
          _fail(
            VpnErrorCode.privateKeyPassword,
            keyPw == null
                ? 'The private key is protected by a passphrase.'
                : 'The private key passphrase is wrong.',
          );
        } else {
          _fail(
            VpnErrorCode.configInvalid,
            'The configuration requires a "$what" password, which Burrow does not support.',
          );
        }
      case HoldEvent():
        if (_stopRequested) {
          sendCommand('signal SIGTERM');
        } else {
          sendCommand('hold release');
        }
      case FatalEvent(:final message):
        addLogLine(message);
        _pendingError ??=
            inferError([message]) ??
            (code: VpnErrorCode.unknown, message: message);
      case LogEvent(:final message):
        addLogLine(message);
      case PasswordPromptEvent() || OtherEvent() || ReplyLine():
        break;
    }
  }

  /// Adds a diagnostic line (management `>LOG:` or process stdout/stderr).
  void addLogLine(String line) {
    onLog?.call(line);
    _log.add(line);
    if (_log.length > _logCapacity) _log.removeAt(0);
  }

  /// User asked to disconnect.
  void requestStop() {
    if (_finished) return;
    _stopRequested = true;
    _emit(VpnState.disconnecting);
    if (_managementUp) sendCommand('signal SIGTERM');
  }

  /// No CONNECTED state within the allowed time.
  void onConnectTimeout() {
    if (_finished || _status.state == VpnState.connected) return;
    final inferred = inferError(_log);
    _fail(
      inferred?.code == VpnErrorCode.networkUnreachable
          ? VpnErrorCode.networkUnreachable
          : VpnErrorCode.timeout,
      inferred?.message ?? 'Timed out connecting to the VPN server.',
    );
  }

  /// The launcher could not start OpenVPN at all.
  void onLaunchFailed(String code, String message) {
    _pendingError ??= (code: code, message: message);
    _finish();
  }

  /// OpenVPN (or the helper/service wrapping it) exited, or the management
  /// connection closed. Either one ends the session.
  void onProcessEnded({ErrorInfo? hint}) {
    if (_finished) return;
    if (hint != null && _pendingError == null && !_stopRequested) {
      _pendingError = hint;
    }
    _finish();
  }

  // ------------------------------------------------------------- internals

  void _onState(StateEvent e) {
    switch (e.name) {
      case 'CONNECTED':
        if (_stopRequested) return;
        _everConnected = true;
        _connectedAt ??= _clock().millisecondsSinceEpoch;
        if (e.localIp.isNotEmpty) _tunnelIp = e.localIp;
        _emit(VpnState.connected);
      case 'RECONNECTING':
        if (_stopRequested) return;
        if (e.description == 'auth-failure') {
          _fail(
            VpnErrorCode.authFailed,
            'The server rejected your username or password.',
          );
          return;
        }
        _emit(_everConnected ? VpnState.reconnecting : VpnState.connecting);
      case 'EXITING':
        if (e.description == 'auth-failure') {
          _pendingError ??= (
            code: VpnErrorCode.authFailed,
            message: 'The server rejected your username or password.',
          );
        }
        if (_stopRequested || _pendingError != null) {
          _emit(VpnState.disconnecting);
        }
      case 'ASSIGN_IP':
        if (e.localIp.isNotEmpty) _tunnelIp = e.localIp;
        _progress();
      default:
        // CONNECTING, WAIT, AUTH, GET_CONFIG, ADD_ROUTES, RESOLVE,
        // TCP_CONNECT, AUTH_PENDING ...
        _progress();
    }
  }

  void _progress() {
    if (_stopRequested || _pendingError != null) return;
    if (_status.state == VpnState.connected ||
        _status.state == VpnState.reconnecting) {
      // After a drop OpenVPN walks through the same states again.
      if (_everConnected && _status.state == VpnState.connected) {
        _emit(VpnState.reconnecting);
      }
      return;
    }
    _emit(VpnState.connecting);
  }

  void _fail(String code, String message) {
    _pendingError ??= (code: code, message: message);
    if (_managementUp) sendCommand('signal SIGTERM');
  }

  void _finish() {
    if (_finished) return;
    _finished = true;
    final err = _pendingError;
    if (_stopRequested) {
      _emit(VpnState.disconnected);
    } else if (err != null) {
      _emitError(err);
    } else if (_everConnected) {
      _emitError(
        inferError(_log) ??
            (
              code: VpnErrorCode.unknown,
              message: 'The VPN connection ended unexpectedly.',
            ),
      );
    } else {
      _emitError(
        inferError(_log) ??
            (
              code: VpnErrorCode.unknown,
              message: 'OpenVPN exited before the tunnel was established.',
            ),
      );
    }
  }

  void _emit(VpnState state) {
    final s = EngineStatus(
      state: state,
      serverId: serverId,
      connectedAtMillis:
          state == VpnState.connected || state == VpnState.reconnecting
          ? _connectedAt
          : null,
      tunnelIp: state == VpnState.connected ? _tunnelIp : null,
    );
    if (_same(s, _status)) return;
    _status = s;
    onStatus(s);
  }

  void _emitError(ErrorInfo err) {
    _status = EngineStatus(
      state: VpnState.error,
      serverId: serverId,
      errorCode: err.code,
      errorMessage: err.message,
    );
    onStatus(_status);
  }

  static bool _same(EngineStatus a, EngineStatus b) =>
      a.state == b.state &&
      a.errorCode == b.errorCode &&
      a.tunnelIp == b.tunnelIp &&
      a.connectedAtMillis == b.connectedAtMillis &&
      a.serverId == b.serverId;
}

/// Best-effort mapping from OpenVPN / helper log lines to an error code.
/// Later lines win over earlier ones only when no earlier match exists, so
/// the first root cause is reported.
ErrorInfo? inferError(Iterable<String> lines) {
  for (final raw in lines) {
    final l = raw.toLowerCase();
    if (l.contains('private key password verification failed') ||
        l.contains('cannot load private key')) {
      return (
        code: VpnErrorCode.privateKeyPassword,
        message: 'The private key passphrase is wrong.',
      );
    }
    if (l.contains('auth_failed') || l.contains('auth-failure')) {
      return (
        code: VpnErrorCode.authFailed,
        message: 'The server rejected your username or password.',
      );
    }
    if (l.contains('options error') ||
        l.contains('unrecognized option') ||
        l.contains('error parsing') ||
        l.contains('directive not allowed') ||
        l.contains('config rejected')) {
      return (code: VpnErrorCode.configInvalid, message: raw.trim());
    }
    if (l.contains('there are no tap-windows') ||
        l.contains('no wintun') ||
        l.contains('all ovpn-dco adapters') ||
        l.contains('all wintun adapters') ||
        l.contains('cannot open tun/tap dev') ||
        l.contains('openvpn binary not found')) {
      return (code: VpnErrorCode.engineMissing, message: raw.trim());
    }
    if (l.contains('operation not permitted') ||
        l.contains('access is denied') ||
        l.contains('not authorized')) {
      return (code: VpnErrorCode.permissionDenied, message: raw.trim());
    }
    if (l.contains('network is unreachable') ||
        l.contains('no route to host') ||
        l.contains('cannot resolve host') ||
        l.contains('resolve: cannot') ||
        l.contains('temporary failure in name resolution') ||
        l.contains('no such host is known')) {
      return (
        code: VpnErrorCode.networkUnreachable,
        message:
            'Could not reach the VPN server. Check your internet connection.',
      );
    }
  }
  for (final raw in lines) {
    final l = raw.toLowerCase();
    if (l.contains('tls key negotiation failed') ||
        l.contains('tls handshake failed') ||
        l.contains('connection timed out')) {
      return (
        code: VpnErrorCode.timeout,
        message: 'The VPN server did not respond in time.',
      );
    }
  }
  return null;
}
