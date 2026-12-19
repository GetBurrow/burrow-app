/// Tunnel engine for Burrow on Windows.
///
///  * OpenVPN 2.6 through Burrow's own instance of the OpenVPN Interactive
///    Service (the app runs unelevated), driven over the management
///    interface.
///  * WireGuard through the Burrow helper service (wireguard-nt).
library;

import 'dart:async';

import 'src/models.dart';

export 'src/models.dart';
export 'src/desktop/windows_engine.dart' show WindowsVpnEngine;
export 'src/desktop/ovpn_config.dart'
    show strippedDirectives, windowsDriverFor, WindowsDriver;
export 'src/fake_engine.dart' show FakeVpnEngine;
export 'src/log_scrub.dart' show scrubLogText, LogRing;

/// Stable error codes reported in [EngineStatus.errorCode].
abstract final class VpnErrorCode {
  static const authFailed = 'auth_failed';
  static const permissionDenied = 'permission_denied';
  static const configInvalid = 'config_invalid';
  static const networkUnreachable = 'network_unreachable';
  static const timeout = 'timeout';
  static const engineMissing = 'engine_missing';

  /// The private key is encrypted and no (or a wrong) passphrase was given.
  static const privateKeyPassword = 'private_key_password';

  /// The server sent a dynamic challenge (`CRV1:`); [EngineStatus.errorMessage]
  /// holds the raw `CRV1:flags:state_id:username_b64:text` string.
  static const challenge = 'challenge';
  static const unknown = 'unknown';
}

abstract class VpnEngine {
  /// Emits every state change. New listeners should call [currentStatus]
  /// first; this stream does not replay.
  Stream<EngineStatus> get statusStream;

  /// Byte counters while connected, roughly once per second.
  Stream<TrafficStats> get statsStream;

  /// Request OS permission to create tunnels. Returns true when granted.
  Future<bool> prepare();

  Future<void> connect(ConnectRequest request);

  Future<void> disconnect();

  Future<EngineStatus> currentStatus();

  /// Whether this install can run WireGuard tunnels.
  Future<bool> supportsWireGuard() async => false;

  /// Recent engine log lines (already scrubbed of secrets).
  Future<List<String>> recentLogs() async => const [];
}
