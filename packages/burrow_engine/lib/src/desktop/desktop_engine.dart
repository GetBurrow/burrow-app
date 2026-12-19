/// Shared Windows/Linux engine: writes the session config, starts OpenVPN via
/// a platform [OpenVpnLauncher], drives it over the management interface and
/// translates everything into [EngineStatus] / [TrafficStats].
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:meta/meta.dart';
import 'package:path/path.dart' as p;

import '../../burrow_engine.dart';
import 'management_client.dart';
import 'ovpn_config.dart';
import 'session_machine.dart';

/// Thrown by launchers for failures that map to a stable error code.
class LaunchException implements Exception {
  LaunchException(this.code, this.message);
  final String code;
  final String message;
  @override
  String toString() => 'LaunchException($code): $message';
}

/// A running OpenVPN started by an [OpenVpnLauncher].
abstract class LaunchedOpenVpn {
  /// Completes when OpenVPN (or the helper/service wrapping it) has ended.
  /// May carry an error derived from exit codes / service replies.
  Future<ErrorInfo?> get exited;

  /// Diagnostic output (stdout/stderr) if the platform exposes it.
  Stream<String> get output;

  /// Best-effort hard stop when the management interface is unreachable.
  Future<void> forceStop();
}

/// Platform-specific part of the desktop engine.
abstract class OpenVpnLauncher {
  DesktopPlatform get platform;

  /// How long to wait for OpenVPN's management socket after [launch]
  /// (on Linux this includes the user answering the polkit dialog).
  Duration get managementConnectTimeout;

  /// Throws [LaunchException] with [VpnErrorCode.engineMissing] when the
  /// OpenVPN binary / service / helper is not installed.
  Future<void> checkAvailable();

  /// User-private directory for the management password file and the
  /// session record. Must not be readable by other users.
  Future<Directory> privateDir();

  /// Directory in which to create the per-session config file.
  Future<Directory> configDir();

  /// Starts OpenVPN with [config]. Throws [LaunchException] on failure.
  Future<LaunchedOpenVpn> launch(File config);

  /// Restricts [entity] to the current user (no-op where ACLs are inherited
  /// from a private parent directory).
  Future<void> restrictPermissions(FileSystemEntity entity, {bool dir = false});
}

typedef ManagementConnector = Future<ManagementTransport> Function(
  int port,
  Duration timeout,
);

Future<ManagementTransport> _tcpConnector(int port, Duration timeout) =>
    SocketManagementTransport.connect(port, timeout: timeout);

class _Session {
  _Session(this.request, this.machine);
  final ConnectRequest? request;
  final SessionMachine machine;
  ManagementClient? client;
  LaunchedOpenVpn? process;
  File? configFile;
  Directory? configDir;
  File? passwordFile;
  Timer? connectTimer;

  /// Set as soon as the session starts tearing down.
  bool ending = false;

  /// Completes once teardown (including file cleanup) has finished.
  final ended = Completer<void>();
  bool cleanedUp = false;

  /// Management commands go out one at a time, each after the previous
  /// reply. OpenVPN on Windows can leave a second command that arrived in
  /// the same read sitting unprocessed (seen with `username` + `password`:
  /// the password was never read and the connect hung).
  Future<void> _commands = Future<void>.value();

  void sendCommand(String cmd) {
    if (cmd.startsWith('signal ')) {
      // Stopping must never wait behind a slow reply.
      client?.send(cmd);
      return;
    }
    _commands = _commands.then((_) async {
      final c = client;
      if (c == null) return;
      try {
        await c.command(cmd);
      } catch (_) {
        // Errors surface through management events / process exit.
      }
    });
  }
}

class OpenVpnDesktopEngine extends VpnEngine {
  /// Scrubbed OpenVPN + engine lines for "Send logs to support".
  final _supportLog = LogRing();

  @override
  Future<List<String>> recentLogs() async => _supportLog.lines;

  OpenVpnDesktopEngine(
    this.launcher, {
    ManagementConnector? connector,
    this.connectTimeout = const Duration(seconds: 60),
    this.stopTimeout = const Duration(seconds: 10),
    this.retryInterval = const Duration(milliseconds: 250),
    bool reattach = true,
  }) : _connector = connector ?? _tcpConnector {
    _ready = reattach ? _tryReattach() : Future.value();
  }

  final OpenVpnLauncher launcher;
  final ManagementConnector _connector;

  /// Max time from management connection to CONNECTED.
  final Duration connectTimeout;

  /// Max time to wait for OpenVPN to exit after `signal SIGTERM`.
  final Duration stopTimeout;
  final Duration retryInterval;

  late final Future<void> _ready;
  final _status = StreamController<EngineStatus>.broadcast();
  final _stats = StreamController<TrafficStats>.broadcast();
  EngineStatus _current = EngineStatus(state: VpnState.disconnected);
  _Session? _session;

  static const sessionRecordName = 'session.json';
  static const passwordFileName = 'mgmt.pw';

  @override
  Stream<EngineStatus> get statusStream => _status.stream;

  @override
  Stream<TrafficStats> get statsStream => _stats.stream;

  @override
  Future<bool> prepare() async => true;

  @override
  Future<EngineStatus> currentStatus() async {
    await _ready;
    return _current;
  }

  @visibleForTesting
  Future<void> get ready => _ready;

  void _emit(EngineStatus s) {
    _current = s;
    if (!_status.isClosed) _status.add(s);
  }

  SessionMachine _newMachine(_Session Function() session, ConnectRequest? r) =>
      SessionMachine(
        serverId: r?.serverId ?? _current.serverId ?? '',
        username: r?.username ?? '',
        password: r?.password ?? '',
        privateKeyPassword: r?.privateKeyPassword,
        sendCommand: (cmd) => session().sendCommand(cmd),
        onStatus: _emit,
        onLog: _supportLog.add,
        onStats: (s) {
          if (!_stats.isClosed) _stats.add(s);
        },
      );

  // ----------------------------------------------------------------- connect

  @override
  Future<void> connect(ConnectRequest request) async {
    await _ready;
    final previous = _session;
    if (previous != null && !previous.machine.isFinished) {
      await disconnect();
    }
    // The session can end (management closed) while the previous OpenVPN is
    // still undoing routes and releasing the adapter; on Windows that takes a
    // few seconds, and a new instance started meanwhile can't open the
    // adapter and hangs. Wait for the old process to really exit first.
    await _waitForExit(previous?.process);

    late final _Session s;
    s = _Session(request, _newMachine(() => s, request));
    _session = s;
    s.machine.onLaunching();

    try {
      await launcher.checkAvailable();

      final port = await _freePort();
      final mgmtPassword = _randomHex(24);

      final priv = await launcher.privateDir();
      await priv.create(recursive: true);
      await launcher.restrictPermissions(priv, dir: true);
      final pw = File(p.join(priv.path, passwordFileName));
      await pw.writeAsString('$mgmtPassword\n', flush: true);
      await launcher.restrictPermissions(pw);
      s.passwordFile = pw;

      final String text;
      try {
        text = buildSessionConfig(
          request.config,
          platform: launcher.platform,
          managementPort: port,
          managementPasswordFile: pw.path,
          killSwitch: request.killSwitch,
        ).text;
      } on FormatException catch (e) {
        throw LaunchException(VpnErrorCode.configInvalid, e.message);
      }

      final dir = await launcher.configDir();
      s.configDir = dir;
      final cfg = File(p.join(dir.path, 'burrow.ovpn'));
      await cfg.writeAsString(text, flush: true);
      await launcher.restrictPermissions(cfg);
      s.configFile = cfg;

      await _writeRecord(priv, port: port, password: mgmtPassword, s: s);

      if (s.machine.stopRequested) {
        throw LaunchException(VpnErrorCode.unknown, 'cancelled');
      }
      final proc = await launcher.launch(cfg);
      s.process = proc;
      proc.output.listen(s.machine.addLogLine, onError: (_) {});
      unawaited(
        proc.exited.then(
          (hint) => _end(s, hint: hint),
          onError: (Object e) => _end(
            s,
            hint: (code: VpnErrorCode.unknown, message: e.toString()),
          ),
        ),
      );
      unawaited(_attachManagement(s, port, mgmtPassword));
    } on LaunchException catch (e) {
      s.machine.onLaunchFailed(e.code, e.message);
      await _cleanup(s);
    } catch (e) {
      s.machine.onLaunchFailed(VpnErrorCode.unknown, e.toString());
      await _cleanup(s);
    }
  }

  Future<void> _attachManagement(_Session s, int port, String password) async {
    final deadline = DateTime.now().add(launcher.managementConnectTimeout);
    while (!s.ending) {
      try {
        final t = await _connector(port, const Duration(seconds: 2));
        final client = ManagementClient(t, managementPassword: password);
        try {
          await client.ready.timeout(const Duration(seconds: 5));
        } catch (_) {
          await client.close();
          rethrow;
        }
        if (s.ending) {
          await client.close();
          return;
        }
        s.client = client;
        _wireClient(s, client);
        s.machine.onManagementReady();
        // OpenVPN has parsed its config by now; remove it from disk.
        await _deleteConfig(s);
        s.connectTimer = Timer(connectTimeout, s.machine.onConnectTimeout);
        return;
      } catch (_) {
        if (DateTime.now().isAfter(deadline)) {
          s.machine.addLogLine('management interface did not come up');
          s.machine.onConnectTimeout();
          await s.process?.forceStop();
          await _end(s);
          return;
        }
        await Future<void>.delayed(retryInterval);
      }
    }
  }

  void _wireClient(_Session s, ManagementClient client) {
    client.events.listen((e) {
      s.machine.onEvent(e);
      if (e is StateEvent && e.name == 'CONNECTED') s.connectTimer?.cancel();
    });
    unawaited(
      client.done.then((_) async {
        // Give the process-exit path a moment to deliver a better error.
        final proc = s.process;
        ErrorInfo? hint;
        if (proc != null) {
          hint = await proc.exited
              .timeout(const Duration(seconds: 3), onTimeout: () => null)
              .catchError((_) => null);
        }
        await _end(s, hint: hint);
      }),
    );
  }

  Future<void> _end(_Session s, {ErrorInfo? hint}) async {
    if (s.ending) return;
    s.ending = true;
    s.connectTimer?.cancel();
    s.machine.onProcessEnded(hint: hint);
    await _cleanup(s);
  }

  Future<void> _cleanup(_Session s) async {
    if (s.cleanedUp) return;
    s.cleanedUp = true;
    s.ending = true;
    s.connectTimer?.cancel();
    try {
      await s.client?.close();
    } catch (_) {}
    await _deleteConfig(s);
    for (final f in [
      s.passwordFile,
      if (s.passwordFile != null)
        File(p.join(p.dirname(s.passwordFile!.path), sessionRecordName)),
    ]) {
      try {
        if (f != null && f.existsSync()) await f.delete();
      } catch (_) {}
    }
    if (!s.ended.isCompleted) s.ended.complete();
  }

  Future<void> _deleteConfig(_Session s) async {
    try {
      final f = s.configFile;
      if (f != null && f.existsSync()) await f.delete();
      final d = s.configDir;
      // Only remove per-session temp directories (Windows), never the
      // shared private dir (Linux uses the same dir for both).
      if (d != null &&
          s.passwordFile != null &&
          !p.equals(d.path, p.dirname(s.passwordFile!.path)) &&
          d.existsSync() &&
          d.listSync().isEmpty) {
        await d.delete();
      }
    } catch (_) {}
  }

  /// How long [connect] waits for a previous OpenVPN process to exit before
  /// terminating it.
  static const previousExitTimeout = Duration(seconds: 10);

  Future<void> _waitForExit(LaunchedOpenVpn? proc) async {
    if (proc == null) return;
    try {
      await proc.exited.timeout(previousExitTimeout);
    } on TimeoutException {
      await proc.forceStop();
      await proc.exited
          .timeout(const Duration(seconds: 3), onTimeout: () => null)
          .catchError((_) => null);
    } catch (_) {
      // exited completing with an error still means the process is gone.
    }
  }

  // -------------------------------------------------------------- disconnect

  @override
  Future<void> disconnect() async {
    await _ready;
    final s = _session;
    if (s == null || s.machine.isFinished) {
      if (_current.state != VpnState.disconnected &&
          _current.state != VpnState.error) {
        _emit(EngineStatus(state: VpnState.disconnected));
      }
      return;
    }
    s.machine.requestStop();
    if (s.client == null) {
      // Not attached yet (process starting / polkit prompt open).
      await s.process?.forceStop();
    }
    try {
      await s.ended.future.timeout(stopTimeout);
    } on TimeoutException {
      await s.process?.forceStop();
      await _end(s);
    }
  }

  // ---------------------------------------------------------------- reattach

  Future<void> _writeRecord(
    Directory priv, {
    required int port,
    required String password,
    required _Session s,
  }) async {
    final f = File(p.join(priv.path, sessionRecordName));
    await f.writeAsString(
      jsonEncode({
        'port': port,
        'password': password,
        'serverId': s.request?.serverId,
      }),
      flush: true,
    );
    await launcher.restrictPermissions(f);
  }

  /// If the app was closed while a tunnel was up, OpenVPN keeps running
  /// (it is owned by root / the service). Re-attach to it so the UI shows
  /// the right state and can disconnect.
  Future<void> _tryReattach() async {
    try {
      final priv = await launcher.privateDir();
      final f = File(p.join(priv.path, sessionRecordName));
      if (!f.existsSync()) return;
      final rec = jsonDecode(await f.readAsString()) as Map<String, dynamic>;
      final port = rec['port'] as int;
      final password = rec['password'] as String;
      final serverId = rec['serverId'] as String?;
      ManagementTransport t;
      try {
        t = await _connector(port, const Duration(seconds: 1));
      } catch (_) {
        await f.delete();
        final pw = File(p.join(priv.path, passwordFileName));
        if (pw.existsSync()) await pw.delete();
        return;
      }
      final client = ManagementClient(t, managementPassword: password);
      try {
        await client.ready.timeout(const Duration(seconds: 3));
      } catch (_) {
        await client.close();
        return;
      }
      late final _Session s;
      s = _Session(
        null,
        _newMachine(
          () => s,
          ConnectRequest(
            vpnProtocol: VpnProtocol.openvpn,
            serverId: serverId ?? '',
            serverName: '',
            config: '',
            username: '',
            password: '',
            killSwitch: false,
          ),
        ),
      );
      s.client = client;
      s.passwordFile = File(p.join(priv.path, passwordFileName));
      _session = s;
      _wireClient(s, client);
      s.machine.onManagementReady(reattached: true);
      final lines = await client.command('state');
      if (lines.isNotEmpty) {
        s.machine.onReattachedState(parseStatePayload(lines.last));
      }
      // Release the hold in case OpenVPN restarted into it while detached.
      client.send('hold release');
    } catch (_) {
      // Reattach is best effort.
    }
  }

  // ----------------------------------------------------------------- helpers

  static Future<int> _freePort() async {
    final s = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = s.port;
    await s.close();
    return port;
  }

  static String _randomHex(int bytes) {
    final r = Random.secure();
    return List.generate(
      bytes,
      (_) => r.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
  }
}
