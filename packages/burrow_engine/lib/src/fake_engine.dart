import 'dart:async';

import '../burrow_engine.dart';

/// In-memory engine for widget tests, screenshots and running the UI without
/// a tunnel (`--dart-define=BURROW_FAKE_ENGINE=true`).
class FakeVpnEngine extends VpnEngine {
  FakeVpnEngine({
    this.connectDelay = const Duration(milliseconds: 1200),
    this.wireGuard = true,
  });

  final Duration connectDelay;

  /// Report WireGuard support.
  final bool wireGuard;

  /// Every request passed to [connect], for tests.
  final requests = <ConnectRequest>[];
  final _status = StreamController<EngineStatus>.broadcast();
  final _stats = StreamController<TrafficStats>.broadcast();
  EngineStatus _current = EngineStatus(state: VpnState.disconnected);
  Timer? _ticker;
  int _in = 0, _out = 0;

  /// Set to make the next [connect] fail with this error code.
  String? failNextWith;

  @override
  Stream<EngineStatus> get statusStream => _status.stream;

  @override
  Stream<TrafficStats> get statsStream => _stats.stream;

  /// Tests: report a status as if the native engine sent it (e.g. a tunnel
  /// that dropped and is reconnecting).
  void simulateStatus(EngineStatus s) => _emit(s);

  void _emit(EngineStatus s) {
    _current = s;
    _status.add(s);
  }

  @override
  Future<bool> prepare() async => true;

  @override
  Future<void> connect(ConnectRequest request) async {
    requests.add(request);
    _emit(EngineStatus(state: VpnState.connecting, serverId: request.serverId));
    await Future<void>.delayed(connectDelay);
    final failure = failNextWith;
    if (failure != null) {
      failNextWith = null;
      _emit(
        EngineStatus(
          state: VpnState.error,
          errorCode: failure,
          serverId: request.serverId,
        ),
      );
      return;
    }
    _emit(
      EngineStatus(
        state: VpnState.connected,
        serverId: request.serverId,
        connectedAtMillis: DateTime.now().millisecondsSinceEpoch,
        tunnelIp: '10.8.0.6',
      ),
    );
    _in = 0;
    _out = 0;
    _ticker?.cancel();
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      _in += 180000;
      _out += 24000;
      _stats.add(TrafficStats(bytesIn: _in, bytesOut: _out));
    });
  }

  /// Like the Android engine when nothing is running: disconnect() emits no
  /// status at all.
  bool silentWhenIdle = false;

  @override
  Future<void> disconnect() async {
    _ticker?.cancel();
    if (silentWhenIdle && _current.state == VpnState.disconnected) return;
    _emit(EngineStatus(state: VpnState.disconnecting));
    await Future<void>.delayed(const Duration(milliseconds: 300));
    _emit(EngineStatus(state: VpnState.disconnected));
  }

  @override
  Future<EngineStatus> currentStatus() async => _current;

  @override
  Future<bool> supportsWireGuard() async => wireGuard;
}
