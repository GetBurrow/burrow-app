/// Data types shared by the app and the engines.
library;

enum VpnState {
  /// No tunnel, idle.
  disconnected,

  /// Tunnel is being set up.
  connecting,

  /// Tunnel is up and routing traffic.
  connected,

  /// Tunnel dropped and the engine is retrying on its own.
  reconnecting,

  /// Tunnel is being torn down.
  disconnecting,

  /// Last attempt failed; see [EngineStatus.errorCode].
  error,
}

/// Tunnel protocol of a [ConnectRequest].
enum VpnProtocol {
  /// [ConnectRequest.config] is an OpenVPN config.
  openvpn,

  /// [ConnectRequest.config] is a wg-quick config including the PrivateKey.
  wireguard,
}

class EngineStatus {
  EngineStatus({
    required this.state,
    this.errorCode,
    this.errorMessage,
    this.connectedAtMillis,
    this.serverId,
    this.tunnelIp,
  });

  final VpnState state;

  /// One of [VpnErrorCode].
  final String? errorCode;
  final String? errorMessage;

  /// Epoch millis when the tunnel reached [VpnState.connected].
  final int? connectedAtMillis;

  /// Opaque id echoed back from [ConnectRequest.serverId] (Burrow: the
  /// profile id).
  final String? serverId;

  /// Address assigned inside the tunnel, if the engine knows it.
  final String? tunnelIp;

  @override
  String toString() =>
      'EngineStatus($state, $serverId, $errorCode${errorMessage == null ? '' : ': $errorMessage'})';
}

class TrafficStats {
  TrafficStats({required this.bytesIn, required this.bytesOut});
  final int bytesIn;
  final int bytesOut;
}

class ConnectRequest {
  ConnectRequest({
    required this.vpnProtocol,
    required this.serverId,
    required this.serverName,
    required this.config,
    this.username = '',
    this.password = '',
    this.privateKeyPassword,
    this.killSwitch = false,
  });

  final VpnProtocol vpnProtocol;

  /// Opaque id echoed back in [EngineStatus.serverId].
  final String serverId;

  /// Display name (logs).
  final String serverName;

  /// OpenVPN: the profile with every referenced file inlined. The engine
  /// strips unsafe directives and adds its own management setup; it only
  /// asks for credentials when the profile has `auth-user-pass`.
  /// WireGuard: canonical wg-quick text.
  final String config;

  /// OpenVPN `auth-user-pass` credentials. For a static challenge the app
  /// passes the `SCRV1:` encoded password; after a dynamic challenge the
  /// `CRV1::` response.
  final String username;
  final String password;

  /// Passphrase for an encrypted private key (`Need 'Private Key'`).
  final String? privateKeyPassword;

  /// Block traffic outside the tunnel while connecting / reconnecting.
  final bool killSwitch;
}
