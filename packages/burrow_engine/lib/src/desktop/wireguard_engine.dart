/// WireGuard on Windows and Linux: a platform [WireGuardBackend] brings the
/// tunnel up through a privileged helper, and [WireGuardDesktopEngine] turns
/// its handshake / byte counters into [EngineStatus] and [TrafficStats], the
/// same way the Android engine does (no handshake within the timeout means
/// the connection failed; a handshake older than three minutes means the
/// tunnel stalled and is reconnecting).
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:meta/meta.dart';
import 'package:path/path.dart' as p;

import '../../burrow_engine.dart';
import 'desktop_engine.dart' show LaunchException;

/// What a backend knows about the running tunnel.
class WgStatus {
  const WgStatus({
    required this.running,
    this.mine = true,
    this.lastHandshake,
    this.rxBytes = 0,
    this.txBytes = 0,
    this.error,
  });

  static const down = WgStatus(running: false);

  /// The tunnel interface / service exists.
  final bool running;

  /// The tunnel belongs to the current user (another user may have one up).
  final bool mine;

  /// Latest handshake with the server; null before the first one.
  final DateTime? lastHandshake;
  final int rxBytes;
  final int txBytes;

  /// Why the tunnel stopped, when the backend knows (Windows service exit).
  final String? error;

  @override
  String toString() =>
      'WgStatus(running: $running, mine: $mine, handshake: $lastHandshake, '
      'rx: $rxBytes, tx: $txBytes, error: $error)';
}

/// Platform part of the WireGuard engine.
abstract class WireGuardBackend {
  /// Whether WireGuard can run here (helper / tools / kernel support).
  Future<bool> isAvailable();

  /// Brings the tunnel up with the wg-quick style [config]. Returns once the
  /// interface is configured (not once the handshake completed). Throws
  /// [LaunchException] when it cannot.
  Future<void> up(String config, {required bool killSwitch});

  /// Takes the tunnel down (and undoes routes / DNS / firewall rules).
  Future<void> down();

  /// Aborts an [up] that is still waiting (e.g. on a password prompt).
  Future<void> cancelUp() async {}

  Future<WgStatus> status();

  /// User-private directory for the session record (reattach after restart).
  Future<Directory> privateDir();
}

/// First interface address of a wg-quick config (shown as the tunnel IP).
String? wireGuardTunnelIp(String config) {
  for (final raw in const LineSplitter().convert(config)) {
    final m = RegExp(r'^\s*Address\s*=\s*(.+)$').firstMatch(raw);
    if (m == null) continue;
    final first = m.group(1)!.split(',').first.trim();
    return first.split('/').first;
  }
  return null;
}

class _WgSession {
  _WgSession(this.serverId, this.tunnelIp);
  final String serverId;
  final String? tunnelIp;
  DateTime? upAt;
  int? connectedAt;
  bool everConnected = false;
  bool stopRequested = false;
  bool finished = false;

  /// Tearing down after a failure; the error is reported once down.
  bool failing = false;
}

class WireGuardDesktopEngine extends VpnEngine {
  WireGuardDesktopEngine(
    this.backend, {
    this.pollInterval = const Duration(seconds: 1),
    this.handshakeTimeout = const Duration(seconds: 20),
    this.staleHandshake = const Duration(minutes: 3),
    this.stopTimeout = const Duration(seconds: 15),
    DateTime Function()? clock,
    bool reattach = true,
  }) : _clock = clock ?? DateTime.now {
    _ready = reattach ? _tryReattach() : Future.value();
  }

  final WireGuardBackend backend;
  final Duration pollInterval;

  /// No handshake this long after the interface came up = failure. Nodes
  /// pick up a newly registered key within ~5 s, and WireGuard retries the
  /// handshake every 5 s.
  final Duration handshakeTimeout;

  /// WireGuard re-handshakes every 2 minutes while traffic flows.
  final Duration staleHandshake;
  final Duration stopTimeout;
  final DateTime Function() _clock;

  static const recordName = 'wireguard.json';

  late final Future<void> _ready;
  final _status = StreamController<EngineStatus>.broadcast();
  final _stats = StreamController<TrafficStats>.broadcast();
  final _log = LogRing(capacity: 300);
  EngineStatus _current = EngineStatus(state: VpnState.disconnected);
  _WgSession? _session;
  Timer? _timer;
  bool _polling = false;

  @visibleForTesting
  Future<void> get ready => _ready;

  @override
  Stream<EngineStatus> get statusStream => _status.stream;

  @override
  Stream<TrafficStats> get statsStream => _stats.stream;

  @override
  Future<bool> prepare() async => true;

  @override
  Future<bool> supportsWireGuard() async {
    try {
      final ok = await backend.isAvailable();
      if (!ok) _noteUnavailable('WireGuard unavailable on this system');
      return ok;
    } catch (e) {
      _noteUnavailable('$e');
      return false;
    }
  }

  String? _lastUnavailable;

  /// Logged once per distinct reason, so support can see why the app used
  /// OpenVPN instead.
  void _noteUnavailable(String reason) {
    if (reason == _lastUnavailable) return;
    _lastUnavailable = reason;
    _log.add('wireguard: $reason');
  }

  @override
  Future<List<String>> recentLogs() async => _log.lines;

  @override
  Future<EngineStatus> currentStatus() async {
    await _ready;
    return _current;
  }

  /// True while a session is starting, up or stopping.
  bool get isActive => _session != null && !_session!.finished;

  void _emit(EngineStatus s) {
    _current = s;
    if (!_status.isClosed) _status.add(s);
  }

  void _emitState(_WgSession s, VpnState state) {
    final next = EngineStatus(
      state: state,
      serverId: s.serverId,
      connectedAtMillis:
          state == VpnState.connected || state == VpnState.reconnecting
          ? s.connectedAt
          : null,
      tunnelIp: state == VpnState.connected ? s.tunnelIp : null,
    );
    if (next.state == _current.state &&
        next.serverId == _current.serverId &&
        next.connectedAtMillis == _current.connectedAtMillis &&
        next.tunnelIp == _current.tunnelIp &&
        _current.errorCode == null) {
      return;
    }
    _emit(next);
  }

  // ----------------------------------------------------------------- connect

  @override
  Future<void> connect(ConnectRequest request) async {
    await _ready;
    if (isActive) await disconnect();

    final s = _WgSession(request.serverId, wireGuardTunnelIp(request.config));
    _session = s;
    _emitState(s, VpnState.connecting);
    _log.add(
      'wireguard: bringing tunnel up (kill switch ${request.killSwitch ? 'on' : 'off'})',
    );
    try {
      await backend.up(request.config, killSwitch: request.killSwitch);
    } on LaunchException catch (e) {
      _log.add('wireguard: bring-up failed: ${e.code} ${e.message}');
      if (s.stopRequested) return; // disconnect() reports the outcome
      _finish(s, error: (code: e.code, message: e.message));
      return;
    } catch (e) {
      _log.add('wireguard: bring-up failed: $e');
      if (s.stopRequested) return;
      _finish(s, error: (code: VpnErrorCode.unknown, message: '$e'));
      return;
    }
    if (s.stopRequested || s.finished) {
      // disconnect() arrived while the helper was working.
      await _safeDown();
      return;
    }
    s.upAt = _clock();
    _log.add('wireguard: interface up; waiting for handshake');
    await _writeRecord(s);
    _startPolling(s);
  }

  void _startPolling(_WgSession s) {
    _timer?.cancel();
    _timer = Timer.periodic(pollInterval, (_) => unawaited(_tick(s)));
    unawaited(_tick(s));
  }

  Future<void> _tick(_WgSession s) async {
    if (_polling || s.finished || s.stopRequested || s.failing) return;
    _polling = true;
    try {
      final WgStatus st;
      try {
        st = await backend.status();
      } catch (e) {
        _log.add('wireguard: status failed: $e');
        return;
      }
      if (s.finished || s.stopRequested || !identical(_session, s)) return;
      _apply(s, st);
    } finally {
      _polling = false;
    }
  }

  void _apply(_WgSession s, WgStatus st) {
    if (!st.running || !st.mine) {
      _log.add(
        'wireguard: tunnel is gone (${st.error ?? 'no error reported'})',
      );
      _finish(
        s,
        error: (
          code: VpnErrorCode.unknown,
          message: st.error ?? 'The WireGuard tunnel stopped unexpectedly.',
        ),
      );
      unawaited(_deleteRecord());
      return;
    }
    if (!_stats.isClosed) {
      _stats.add(TrafficStats(bytesIn: st.rxBytes, bytesOut: st.txBytes));
    }
    final now = _clock();
    final hs = st.lastHandshake;
    final fresh = hs != null && now.difference(hs) < staleHandshake;
    if (fresh) {
      if (!s.everConnected) {
        s.everConnected = true;
        _log.add('wireguard: handshake completed');
      }
      if (s.connectedAt == null) {
        s.connectedAt = now.millisecondsSinceEpoch;
        unawaited(_writeRecord(s));
      }
      _emitState(s, VpnState.connected);
    } else if (s.everConnected) {
      _emitState(s, VpnState.reconnecting);
    } else if (s.upAt != null && now.difference(s.upAt!) > handshakeTimeout) {
      _log.add(
        'wireguard: no handshake within ${handshakeTimeout.inSeconds} s',
      );
      // Take the tunnel (and, on Windows, its block-all firewall rules) down
      // before reporting, so the OpenVPN fallback starts on a clean slate.
      s.failing = true;
      _timer?.cancel();
      unawaited(() async {
        await _safeDown();
        await _deleteRecord();
        _finish(
          s,
          error: (
            code: VpnErrorCode.timeout,
            message:
                'No WireGuard handshake within ${handshakeTimeout.inSeconds} seconds.',
          ),
        );
      }());
    }
  }

  void _finish(_WgSession s, {({String code, String message})? error}) {
    if (s.finished) return;
    s.finished = true;
    _timer?.cancel();
    _timer = null;
    if (error != null && !s.stopRequested) {
      _emit(
        EngineStatus(
          state: VpnState.error,
          serverId: s.serverId,
          errorCode: error.code,
          errorMessage: error.message,
        ),
      );
    } else {
      _emit(EngineStatus(state: VpnState.disconnected));
    }
  }

  Future<void> _safeDown() async {
    try {
      await backend.down().timeout(stopTimeout);
    } catch (e) {
      _log.add('wireguard: down failed: $e');
    }
  }

  // -------------------------------------------------------------- disconnect

  @override
  Future<void> disconnect() async {
    await _ready;
    final s = _session;
    if (s == null || s.finished) {
      if (_current.state != VpnState.disconnected &&
          _current.state != VpnState.error) {
        _emit(EngineStatus(state: VpnState.disconnected));
      }
      return;
    }
    s.stopRequested = true;
    _timer?.cancel();
    _emitState(s, VpnState.disconnecting);
    _log.add('wireguard: disconnecting');
    try {
      await backend.cancelUp();
    } catch (_) {}
    await _safeDown();
    await _deleteRecord();
    _finish(s);
  }

  // ---------------------------------------------------------------- reattach

  /// Record writes and deletes run one after another, in call order.
  Future<void> _recordOps = Future.value();

  Future<void> _serial(Future<void> Function() op) =>
      _recordOps = _recordOps.then((_) => op()).catchError((_) {});

  Future<void> _writeRecord(_WgSession s) => _serial(() async {
    if (s.stopRequested || s.finished) return;
    try {
      final dir = await backend.privateDir();
      await dir.create(recursive: true);
      await File(p.join(dir.path, recordName)).writeAsString(
        jsonEncode({
          'serverId': s.serverId,
          'tunnelIp': s.tunnelIp,
          'connectedAt': s.connectedAt,
        }),
        flush: true,
      );
    } catch (_) {}
  });

  Future<void> _deleteRecord() => _serial(() async {
    try {
      final f = File(p.join((await backend.privateDir()).path, recordName));
      if (f.existsSync()) await f.delete();
    } catch (_) {}
  });

  /// The tunnel outlives the app (it is owned by root / a service): pick it
  /// up again so the UI shows it and can disconnect.
  Future<void> _tryReattach() async {
    try {
      final dir = await backend.privateDir();
      final f = File(p.join(dir.path, recordName));
      if (!f.existsSync()) return;
      final rec = jsonDecode(await f.readAsString()) as Map<String, dynamic>;
      final st = await backend.status();
      if (!st.running || !st.mine) {
        await f.delete();
        return;
      }
      final s =
          _WgSession(
              (rec['serverId'] as String?) ?? '',
              rec['tunnelIp'] as String?,
            )
            ..upAt = _clock()
            ..connectedAt = rec['connectedAt'] as int?;
      s.everConnected = s.connectedAt != null;
      _session = s;
      _log.add('wireguard: re-attached to a running tunnel');
      _emitState(
        s,
        s.everConnected ? VpnState.reconnecting : VpnState.connecting,
      );
      _apply(s, st);
      if (!s.finished) _startPolling(s);
    } catch (_) {
      // Best effort.
    }
  }
}
