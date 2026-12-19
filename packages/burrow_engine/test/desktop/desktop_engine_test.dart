import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:burrow_engine/burrow_engine.dart';
import 'package:burrow_engine/src/desktop/desktop_engine.dart';

import 'fakes.dart';

ConnectRequest request({
  bool killSwitch = false,
  String serverId = 'nl-1',
  String config =
      'client\ndev tun\nremote nl1.example.com 1194\nauth-user-pass\n',
  String? privateKeyPassword,
}) => ConnectRequest(
  vpnProtocol: VpnProtocol.openvpn,
  serverId: serverId,
  serverName: 'Amsterdam',
  config: config,
  privateKeyPassword: privateKeyPassword,
  username: 'alice',
  password: 'hunter2',
  killSwitch: killSwitch,
);

Future<void> settle([int ms = 50]) =>
    Future<void>.delayed(Duration(milliseconds: ms));

Future<EngineStatus> waitFor(
  OpenVpnDesktopEngine e,
  bool Function(EngineStatus) pred,
) async {
  final now = await e.currentStatus();
  if (pred(now)) return now;
  return e.statusStream.firstWhere(pred).timeout(const Duration(seconds: 5));
}

void main() {
  late Directory tmp;
  late FakeLauncher launcher;
  late OpenVpnDesktopEngine engine;
  late List<EngineStatus> statuses;

  OpenVpnDesktopEngine makeEngine({bool reattach = false}) {
    final e = OpenVpnDesktopEngine(
      launcher,
      connector: launcher.connect,
      retryInterval: const Duration(milliseconds: 10),
      stopTimeout: const Duration(milliseconds: 500),
      reattach: reattach,
    );
    e.statusStream.listen(statuses.add);
    return e;
  }

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('burrow_engine_test');
    launcher = FakeLauncher(tmp);
    statuses = [];
    engine = makeEngine();
  });

  tearDown(() async {
    // The engine may still be removing its own files under tmp (e.g. after a
    // timeout), so a file vanishing mid-delete is not a failure.
    try {
      if (tmp.existsSync()) await tmp.delete(recursive: true);
    } on FileSystemException {
      // already gone
    }
  });

  test('connect -> connected -> disconnect, files cleaned up', () async {
    final stats = <TrafficStats>[];
    engine.statsStream.listen(stats.add);

    await engine.connect(request(killSwitch: true));
    final connected = await waitFor(
      engine,
      (s) => s.state == VpnState.connected,
    );
    expect(connected.tunnelIp, '10.8.0.6');
    expect(connected.serverId, 'nl-1');
    expect(connected.connectedAtMillis, isNotNull);

    final vpn = launcher.current!;
    expect(vpn.username, 'alice');
    expect(vpn.vpnPassword, 'hunter2');
    expect(vpn.commands.take(4), [
      'state on',
      'bytecount 1',
      'log on',
      'hold release',
    ]);
    await settle();
    expect(stats.single.bytesIn, 1000);

    // Config handed to OpenVPN had management + kill switch directives and
    // was removed once OpenVPN attached; credentials never hit the disk.
    expect(launcher.lastConfigText, contains('management 127.0.0.1 '));
    expect(launcher.lastConfigText, contains('persist-tun'));
    expect(launcher.lastConfigText, isNot(contains('hunter2')));
    expect(launcher.lastConfig!.existsSync(), isFalse);
    final record = File('${tmp.path}/run/session.json');
    expect(record.existsSync(), isTrue);
    expect(record.readAsStringSync(), isNot(contains('hunter2')));

    await engine.disconnect();
    expect(vpn.commands, contains('signal SIGTERM'));
    final s = await engine.currentStatus();
    expect(s.state, VpnState.disconnected);
    expect(statuses.map((s) => s.state), [
      VpnState.connecting,
      VpnState.connected,
      VpnState.disconnecting,
      VpnState.disconnected,
    ]);
    expect(record.existsSync(), isFalse);
    expect(File('${tmp.path}/run/mgmt.pw').existsSync(), isFalse);
  });

  test('wrong credentials -> error auth_failed', () async {
    launcher.vpnFactory = () => FakeOpenVpn(acceptCredentials: false);
    await engine.connect(request());
    final s = await waitFor(engine, (s) => s.state == VpnState.error);
    expect(s.errorCode, VpnErrorCode.authFailed);
  });

  test('engine missing is reported without launching', () async {
    launcher.availabilityError = LaunchException(
      VpnErrorCode.engineMissing,
      'OpenVPN is not installed',
    );
    await engine.connect(request());
    final s = await engine.currentStatus();
    expect(s.state, VpnState.error);
    expect(s.errorCode, VpnErrorCode.engineMissing);
    expect(s.errorMessage, 'OpenVPN is not installed');
    expect(launcher.launched, isEmpty);
  });

  test('invalid config (unterminated block) -> config_invalid', () async {
    final r = request(config: 'client\n<ca>\nxx\n');
    await engine.connect(r);
    final s = await engine.currentStatus();
    expect(s.errorCode, VpnErrorCode.configInvalid);
  });

  test('launch error code is surfaced', () async {
    launcher.launchError = LaunchException(
      VpnErrorCode.permissionDenied,
      'denied',
    );
    await engine.connect(request());
    expect(
      (await engine.currentStatus()).errorCode,
      VpnErrorCode.permissionDenied,
    );
  });

  test('management socket comes up after a few retries', () async {
    var attempts = 0;
    final e = OpenVpnDesktopEngine(
      launcher,
      connector: (port, timeout) async {
        if (++attempts < 4) throw const SocketException('refused');
        return launcher.connect(port, timeout);
      },
      retryInterval: const Duration(milliseconds: 5),
      reattach: false,
    );
    await e.connect(request());
    await waitFor(e, (s) => s.state == VpnState.connected);
    expect(attempts, 4);
  });

  test('management never comes up -> error and process stopped', () async {
    launcher.managementConnectTimeout = const Duration(milliseconds: 100);
    final e = OpenVpnDesktopEngine(
      launcher,
      connector: (_, _) async => throw const SocketException('refused'),
      retryInterval: const Duration(milliseconds: 10),
      reattach: false,
    );
    await e.connect(request());
    final s = await waitFor(e, (s) => s.state == VpnState.error);
    expect(s.errorCode, VpnErrorCode.timeout);
    expect(launcher.launched.single.forceStopped, isTrue);
  });

  test('tunnel never connects -> timeout', () async {
    launcher.vpnFactory = () => FakeOpenVpn(connectOnRelease: false);
    final e = OpenVpnDesktopEngine(
      launcher,
      connector: launcher.connect,
      connectTimeout: const Duration(milliseconds: 100),
      retryInterval: const Duration(milliseconds: 5),
      reattach: false,
    );
    await e.connect(request());
    final s = await waitFor(e, (s) => s.state == VpnState.error);
    expect(s.errorCode, VpnErrorCode.timeout);
    expect(launcher.current!.commands, contains('signal SIGTERM'));
  });

  test('OpenVPN dies unexpectedly while connected -> error', () async {
    await engine.connect(request());
    await waitFor(engine, (s) => s.state == VpnState.connected);
    launcher.current!.send('>FATAL:Fatal TLS error\n');
    launcher.current!.exit();
    final s = await waitFor(engine, (s) => s.state == VpnState.error);
    expect(s.errorCode, VpnErrorCode.unknown);
    expect(s.errorMessage, 'Fatal TLS error');
  });

  test('reconnect cycle is reported', () async {
    await engine.connect(request());
    await waitFor(engine, (s) => s.state == VpnState.connected);
    launcher.current!.send('>STATE:1,RECONNECTING,ping-restart,,,,,\n');
    await waitFor(engine, (s) => s.state == VpnState.reconnecting);
    launcher.current!.send('>STATE:2,CONNECTED,SUCCESS,10.8.0.8,,,,\n');
    final s = await waitFor(
      engine,
      (s) => s.state == VpnState.connected && s.tunnelIp == '10.8.0.8',
    );
    expect(s.tunnelIp, '10.8.0.8');
  });

  test('connect while connected switches servers', () async {
    await engine.connect(request());
    await waitFor(engine, (s) => s.state == VpnState.connected);
    final first = launcher.current!;
    final r2 = request(serverId: 'de-1');
    await engine.connect(r2);
    expect(first.commands, contains('signal SIGTERM'));
    final s = await waitFor(
      engine,
      (s) => s.state == VpnState.connected && s.serverId == 'de-1',
    );
    expect(s.serverId, 'de-1');
    expect(launcher.launched.length, 2);
  });

  test('reconnecting waits for the previous OpenVPN to really exit', () async {
    await engine.connect(request());
    await waitFor(engine, (s) => s.state == VpnState.connected);
    final first = launcher.current!..exitLinger = const Duration(seconds: 4);
    await engine.disconnect();
    expect(first.ended.isCompleted, isFalse); // still tearing down
    await engine.connect(request());
    // The second launch only happened once the first process had exited.
    expect(first.ended.isCompleted, isTrue);
    expect(launcher.launched.length, 2);
    await waitFor(engine, (s) => s.state == VpnState.connected);
  });

  test(
    'sends management commands one at a time (username, then password)',
    () async {
      launcher.vpnFactory = () =>
          FakeOpenVpn()..replyDelay = const Duration(milliseconds: 30);
      await engine.connect(request());
      await waitFor(engine, (s) => s.state == VpnState.connected);
      final vpn = launcher.current!;
      expect(vpn.username, 'alice');
      expect(vpn.vpnPassword, 'hunter2');
      expect(vpn.overlappingCommands, 0);
    },
  );

  test('disconnect when idle is a no-op', () async {
    await engine.disconnect();
    expect((await engine.currentStatus()).state, VpnState.disconnected);
    expect(statuses, isEmpty);
  });

  test(
    'disconnect while OpenVPN ignores SIGTERM falls back to forceStop',
    () async {
      await engine.connect(request());
      await waitFor(engine, (s) => s.state == VpnState.connected);
      final vpn = launcher.current!;
      // Swallow SIGTERM: no EXITING, no close.
      vpn.transport!.onLine = (l) => vpn.commands.add(l);
      await engine.disconnect();
      expect(launcher.launched.single.forceStopped, isTrue);
      expect((await engine.currentStatus()).state, VpnState.disconnected);
    },
  );

  test('reattaches to a running session after app restart', () async {
    await engine.connect(request());
    await waitFor(engine, (s) => s.state == VpnState.connected);
    final vpn = launcher.current!;
    final rec = jsonDecode(
      File('${tmp.path}/run/session.json').readAsStringSync(),
    ) as Map<String, dynamic>;
    expect(rec['serverId'], 'nl-1');

    // "Restart": a new engine instance finds the record and re-attaches.
    final e2 = OpenVpnDesktopEngine(
      launcher,
      connector: launcher.connect,
      stopTimeout: const Duration(milliseconds: 500),
    );
    await e2.ready;
    final s = await e2.currentStatus();
    expect(s.state, VpnState.connected);
    expect(s.serverId, 'nl-1');
    expect(s.tunnelIp, '10.8.0.9');

    await e2.disconnect();
    expect(vpn.commands, contains('signal SIGTERM'));
    expect((await e2.currentStatus()).state, VpnState.disconnected);
  });

  test('works over a real loopback TCP management socket', () async {
    final tcp = TcpFakeLauncher(tmp);
    final e = OpenVpnDesktopEngine(
      tcp,
      retryInterval: const Duration(milliseconds: 10),
      reattach: false,
    );
    await e.connect(request());
    final s = await waitFor(e, (s) => s.state == VpnState.connected);
    expect(s.tunnelIp, '10.8.0.6');
    expect(tcp.current!.vpnPassword, 'hunter2');
    await e.disconnect();
    expect((await e.currentStatus()).state, VpnState.disconnected);
  });

  test('stale session record is removed when nothing is listening', () async {
    final run = Directory('${tmp.path}/run')..createSync(recursive: true);
    File('${run.path}/session.json').writeAsStringSync(
      jsonEncode({'port': 1, 'password': 'x', 'serverId': 'nl-1'}),
    );
    final e2 = OpenVpnDesktopEngine(launcher, connector: launcher.connect);
    await e2.ready;
    expect((await e2.currentStatus()).state, VpnState.disconnected);
    expect(File('${run.path}/session.json').existsSync(), isFalse);
  });
}

/// Launcher whose "OpenVPN" listens on the real loopback port written into
/// the generated config, exercising SocketManagementTransport end to end.
class TcpFakeLauncher extends FakeLauncher {
  TcpFakeLauncher(super.root);
  ServerSocket? server;

  @override
  Future<LaunchedOpenVpn> launch(File config) async {
    final proc = await super.launch(config) as FakeProcess;
    final m = RegExp(
      r'^management 127\.0\.0\.1 (\d+) ',
      multiLine: true,
    ).firstMatch(lastConfigText!)!;
    server = await ServerSocket.bind(
      InternetAddress.loopbackIPv4,
      int.parse(m.group(1)!),
    );
    server!.listen((sock) {
      final t = proc.vpn.accept();
      t.chunks.listen(
        (d) => sock.add(utf8.encode(d)),
        onDone: () => sock.destroy(),
      );
      sock.listen(
        (bytes) => t.write(utf8.decode(bytes)),
        onDone: () => proc.vpn.exit(),
      );
    });
    unawaited(proc.vpn.ended.future.then((_) => server?.close()));
    return proc;
  }
}
