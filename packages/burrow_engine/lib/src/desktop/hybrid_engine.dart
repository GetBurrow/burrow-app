/// Windows / Linux engine that runs OpenVPN or WireGuard tunnels, depending
/// on [ConnectRequest.vpnProtocol], and presents them as one [VpnEngine].
library;

import 'dart:async';

import 'package:meta/meta.dart';

import '../../burrow_engine.dart';
import 'desktop_engine.dart';
import 'wireguard_engine.dart';

class DesktopVpnEngine extends VpnEngine {
  DesktopVpnEngine({required this.openVpn, this.wireGuard}) {
    _active = openVpn;
    openVpn.statusStream.listen((s) => _forwardStatus(openVpn, s));
    openVpn.statsStream.listen((s) => _forwardStats(openVpn, s));
    final wg = wireGuard;
    if (wg != null) {
      wg.statusStream.listen((s) => _forwardStatus(wg, s));
      wg.statsStream.listen((s) => _forwardStats(wg, s));
    }
    _ready = _pickActive();
  }

  final OpenVpnDesktopEngine openVpn;
  final WireGuardDesktopEngine? wireGuard;

  late VpnEngine _active;
  late final Future<void> _ready;
  final _status = StreamController<EngineStatus>.broadcast();
  final _stats = StreamController<TrafficStats>.broadcast();

  @visibleForTesting
  VpnEngine get active => _active;

  /// After an app restart either engine may have re-attached to a tunnel.
  Future<void> _pickActive() async {
    final wg = wireGuard;
    if (wg == null) return;
    try {
      final s = await wg.currentStatus();
      if (s.state != VpnState.disconnected && s.state != VpnState.error) {
        _active = wg;
      }
    } catch (_) {}
  }

  void _forwardStatus(VpnEngine from, EngineStatus s) {
    if (!identical(from, _active) || _status.isClosed) return;
    _status.add(s);
  }

  void _forwardStats(VpnEngine from, TrafficStats s) {
    if (!identical(from, _active) || _stats.isClosed) return;
    _stats.add(s);
  }

  @override
  Stream<EngineStatus> get statusStream => _status.stream;

  @override
  Stream<TrafficStats> get statsStream => _stats.stream;

  @override
  Future<bool> prepare() async => true;

  @override
  Future<EngineStatus> currentStatus() async {
    await _ready;
    return _active.currentStatus();
  }

  @override
  Future<void> connect(ConnectRequest request) async {
    await _ready;
    final VpnEngine target =
        request.vpnProtocol == VpnProtocol.wireguard && wireGuard != null
        ? wireGuard!
        : openVpn;
    if (request.vpnProtocol == VpnProtocol.wireguard && wireGuard == null) {
      _status.add(
        EngineStatus(
          state: VpnState.error,
          serverId: request.serverId,
          errorCode: VpnErrorCode.engineMissing,
          errorMessage: 'WireGuard is not available on this computer.',
        ),
      );
      return;
    }
    final previous = _active;
    if (!identical(previous, target)) {
      // Switch first so the old engine's "disconnected" is not forwarded in
      // the middle of the new connection attempt.
      _active = target;
      final st = await previous.currentStatus();
      if (st.state != VpnState.disconnected && st.state != VpnState.error) {
        await previous.disconnect();
      }
    }
    await target.connect(request);
  }

  @override
  Future<void> disconnect() async {
    await _ready;
    await _active.disconnect();
  }

  @override
  Future<bool> supportsWireGuard() async =>
      await wireGuard?.supportsWireGuard() ?? false;

  @override
  Future<List<String>> recentLogs() async =>
      [...await openVpn.recentLogs(), ...?await wireGuard?.recentLogs()]
        ..sort(); // lines start with an ISO-8601 timestamp
}
