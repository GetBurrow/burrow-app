import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:burrow_engine/burrow_engine.dart';
import 'package:burrow_engine/src/desktop/desktop_engine.dart';
import 'package:burrow_engine/src/desktop/hybrid_engine.dart';
import 'package:burrow_engine/src/desktop/wg_helper_protocol.dart';
import 'package:burrow_engine/src/desktop/wireguard_engine.dart';

import 'fakes.dart';

const wgConfig = '''
[Interface]
PrivateKey = yAnz5TF+lXXJte14tji3zlMNq+hd2rYUIgJBgB3fBmk=
Address = 10.100.0.2/32, fd00:100::2/128
DNS = 10.100.0.1

[Peer]
PublicKey = xTIBA5rboUvnH4htodjb6e697QjLERt1NAB4mZqp8Dg=
Endpoint = 136.244.76.164:51820
AllowedIPs = 0.0.0.0/0, ::/0
PersistentKeepalive = 25
''';

ConnectRequest wgRequest({bool killSwitch = true}) => ConnectRequest(
  vpnProtocol: VpnProtocol.wireguard,
  serverId: 'lon-1',
  serverName: 'London',
  config: wgConfig,
  username: '',
  password: '',
  killSwitch: killSwitch,
);

/// Scriptable backend; [now] drives handshake freshness.
class FakeWgBackend extends WireGuardBackend {
  FakeWgBackend(this.dir);
  final Directory dir;
  bool available = true;
  LaunchException? upError;
  Completer<void>? upGate;
  WgStatus current = WgStatus.down;
  final calls = <String>[];
  bool? lastKillSwitch;

  @override
  Future<bool> isAvailable() async => available;

  @override
  Future<void> up(String config, {required bool killSwitch}) async {
    calls.add('up');
    lastKillSwitch = killSwitch;
    if (upGate != null) await upGate!.future;
    if (upError != null) throw upError!;
    current = const WgStatus(running: true);
  }

  @override
  Future<void> cancelUp() async {
    calls.add('cancelUp');
    if (upGate != null && !upGate!.isCompleted) {
      upError = LaunchException(VpnErrorCode.permissionDenied, 'cancelled');
      upGate!.complete();
    }
  }

  @override
  Future<void> down() async {
    calls.add('down');
    current = WgStatus.down;
  }

  @override
  Future<WgStatus> status() async => current;

  @override
  Future<Directory> privateDir() async => dir;
}

void main() {
  late Directory tmp;
  late FakeWgBackend backend;
  late DateTime now;
  late List<EngineStatus> statuses;

  WireGuardDesktopEngine makeEngine({bool reattach = false}) {
    final e = WireGuardDesktopEngine(
      backend,
      pollInterval: const Duration(milliseconds: 10),
      handshakeTimeout: const Duration(seconds: 20),
      clock: () => now,
      reattach: reattach,
    );
    e.statusStream.listen(statuses.add);
    return e;
  }

  Future<EngineStatus> waitFor(
    VpnEngine e,
    bool Function(EngineStatus) pred,
  ) async {
    final cur = await e.currentStatus();
    if (pred(cur)) return cur;
    return e.statusStream.firstWhere(pred).timeout(const Duration(seconds: 5));
  }

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('burrow_wg_test');
    backend = FakeWgBackend(tmp);
    now = DateTime.utc(2026, 12, 3, 12);
    statuses = [];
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

  group('WireGuardDesktopEngine', () {
    test('connecting until the first handshake, then connected', () async {
      final e = makeEngine();
      await e.connect(wgRequest());
      expect(backend.lastKillSwitch, isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect((await e.currentStatus()).state, VpnState.connecting);

      backend.current = WgStatus(
        running: true,
        lastHandshake: now.subtract(const Duration(seconds: 2)),
        rxBytes: 1000,
        txBytes: 500,
      );
      final stats = e.statsStream.first;
      final s = await waitFor(e, (s) => s.state == VpnState.connected);
      expect(s.serverId, 'lon-1');
      expect(s.tunnelIp, '10.100.0.2');
      expect(s.connectedAtMillis, now.millisecondsSinceEpoch);
      final t = await stats;
      expect(t.bytesIn, 1000);
      expect(t.bytesOut, 500);
      // Session record for reattach.
      final rec = jsonDecode(
        File('${tmp.path}/wireguard.json').readAsStringSync(),
      );
      expect(rec['serverId'], 'lon-1');
      await e.disconnect();
    });

    test(
      'no handshake within the timeout: timeout error and tunnel down',
      () async {
        final e = makeEngine();
        await e.connect(wgRequest());
        now = now.add(const Duration(seconds: 21));
        final s = await waitFor(e, (s) => s.state == VpnState.error);
        expect(s.errorCode, VpnErrorCode.timeout);
        // Down before the error, so the fallback starts on a clean slate.
        expect(backend.calls, contains('down'));
        expect(backend.current.running, isFalse);
        expect(File('${tmp.path}/wireguard.json').existsSync(), isFalse);
      },
    );

    test('stale handshake after connecting: reconnecting, then back', () async {
      final e = makeEngine();
      await e.connect(wgRequest());
      backend.current = WgStatus(running: true, lastHandshake: now);
      await waitFor(e, (s) => s.state == VpnState.connected);
      now = now.add(const Duration(minutes: 4));
      await waitFor(e, (s) => s.state == VpnState.reconnecting);
      backend.current = WgStatus(running: true, lastHandshake: now);
      await waitFor(e, (s) => s.state == VpnState.connected);
      await e.disconnect();
    });

    test('helper failure maps to the error code (fallback input)', () async {
      backend.upError = LaunchException(
        VpnErrorCode.engineMissing,
        'no helper',
      );
      final e = makeEngine();
      await e.connect(wgRequest());
      final s = await waitFor(e, (s) => s.state == VpnState.error);
      expect(s.errorCode, VpnErrorCode.engineMissing);
      expect(s.errorMessage, 'no helper');
    });

    test('tunnel disappearing is an unexpected end', () async {
      final e = makeEngine();
      await e.connect(wgRequest());
      backend.current = WgStatus(running: true, lastHandshake: now);
      await waitFor(e, (s) => s.state == VpnState.connected);
      backend.current = const WgStatus(
        running: false,
        error: 'service crashed',
      );
      final s = await waitFor(e, (s) => s.state == VpnState.error);
      expect(s.errorCode, VpnErrorCode.unknown);
      expect(s.errorMessage, 'service crashed');
    });

    test('another user\'s tunnel is not ours', () async {
      final e = makeEngine();
      await e.connect(wgRequest());
      backend.current = WgStatus(
        running: true,
        mine: false,
        lastHandshake: now,
      );
      final s = await waitFor(e, (s) => s.state == VpnState.error);
      expect(s.errorCode, VpnErrorCode.unknown);
    });

    test('disconnect brings the tunnel down', () async {
      final e = makeEngine();
      await e.connect(wgRequest(killSwitch: false));
      expect(backend.lastKillSwitch, isFalse);
      backend.current = WgStatus(running: true, lastHandshake: now);
      await waitFor(e, (s) => s.state == VpnState.connected);
      await e.disconnect();
      expect(backend.calls.last, 'down');
      expect((await e.currentStatus()).state, VpnState.disconnected);
      expect(
        statuses.map((s) => s.state),
        containsAllInOrder([VpnState.disconnecting, VpnState.disconnected]),
      );
      expect(File('${tmp.path}/wireguard.json').existsSync(), isFalse);
    });

    test(
      'disconnect while the helper waits (password prompt) cancels it',
      () async {
        backend.upGate = Completer<void>();
        final e = makeEngine();
        final connecting = e.connect(wgRequest());
        await Future<void>.delayed(const Duration(milliseconds: 10));
        await e.disconnect();
        await connecting;
        expect(backend.calls, containsAllInOrder(['up', 'cancelUp', 'down']));
        expect((await e.currentStatus()).state, VpnState.disconnected);
        expect(statuses.where((s) => s.state == VpnState.error), isEmpty);
      },
    );

    test('re-attaches to a tunnel that survived an app restart', () async {
      final first = makeEngine();
      await first.connect(wgRequest());
      backend.current = WgStatus(running: true, lastHandshake: now);
      await waitFor(first, (s) => s.state == VpnState.connected);
      // The session record is written after "connected" is reported; a real
      // restart comes long after, so wait for it rather than race it on a
      // slow CI runner.
      final record = File('${tmp.path}/wireguard.json');
      // Up to 10 s: shared CI runners can be very slow (2 s was not enough).
      var written = false;
      for (var i = 0; i < 500 && !written; i++) {
        // Parse it: on Windows a read can land mid-write and see a prefix.
        try {
          final rec = jsonDecode(record.readAsStringSync()) as Map;
          written = rec['serverId'] == 'lon-1';
        } catch (_) {
          written = false;
        }
        if (!written) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
      }
      expect(written, isTrue, reason: 'session record was never written');
      // App quits without disconnecting; the tunnel stays up.
      final second = makeEngine(reattach: true);
      await second.ready;
      final s = await waitFor(second, (s) => s.state == VpnState.connected);
      expect(s.serverId, 'lon-1');
      expect(s.connectedAtMillis, now.millisecondsSinceEpoch);
      await second.disconnect();
      expect(backend.current.running, isFalse);
    });

    test('stale record without a tunnel is dropped', () async {
      File('${tmp.path}/wireguard.json').writeAsStringSync('{"serverId":"x"}');
      final e = makeEngine(reattach: true);
      await e.ready;
      expect((await e.currentStatus()).state, VpnState.disconnected);
      expect(File('${tmp.path}/wireguard.json').existsSync(), isFalse);
    });

    test('tunnel IP from the config', () {
      expect(wireGuardTunnelIp(wgConfig), '10.100.0.2');
      expect(
        wireGuardTunnelIp('[Interface]\nAddress=fd00::2/128\n'),
        'fd00::2',
      );
      expect(wireGuardTunnelIp('[Interface]\n'), isNull);
    });
  });

  group('DesktopVpnEngine', () {
    late FakeLauncher launcher;

    DesktopVpnEngine hybrid() {
      launcher = FakeLauncher(tmp);
      final e = DesktopVpnEngine(
        openVpn: OpenVpnDesktopEngine(
          launcher,
          connector: launcher.connect,
          retryInterval: const Duration(milliseconds: 10),
          stopTimeout: const Duration(milliseconds: 500),
          reattach: false,
        ),
        wireGuard: makeEngine(),
      );
      return e;
    }

    ConnectRequest ovpn() => ConnectRequest(
      vpnProtocol: VpnProtocol.openvpn,
      serverId: 'lon-1',
      serverName: 'London',
      config: 'client\ndev tun\nremote lon1.example 1194\nauth-user-pass\n',
      username: 'alice',
      password: 'pw',
      killSwitch: false,
    );

    test('supportsWireGuard follows the backend', () async {
      final e = hybrid();
      expect(await e.supportsWireGuard(), isTrue);
      backend.available = false;
      expect(await e.supportsWireGuard(), isFalse);
    });

    test('routes WireGuard requests to the WireGuard engine', () async {
      final e = hybrid();
      final seen = <VpnState>[];
      e.statusStream.listen((s) => seen.add(s.state));
      await e.connect(wgRequest());
      backend.current = WgStatus(running: true, lastHandshake: now);
      await waitFor(e, (s) => s.state == VpnState.connected);
      expect(backend.calls, ['up']);
      expect(launcher.launched, isEmpty);
      await e.disconnect();
      await Future<void>.delayed(Duration.zero);
      expect(seen.last, VpnState.disconnected);
    });

    test(
      'fallback: failed WireGuard then OpenVPN, without stray events',
      () async {
        final e = hybrid();
        backend.upError = LaunchException(
          VpnErrorCode.engineMissing,
          'module missing',
        );
        final seen = <EngineStatus>[];
        e.statusStream.listen(seen.add);
        await e.connect(wgRequest());
        await waitFor(e, (s) => s.state == VpnState.error);

        await e.connect(ovpn());
        await waitFor(e, (s) => s.state == VpnState.connected);
        expect(launcher.launched, hasLength(1));
        // After the WireGuard error nothing but the OpenVPN session's states.
        final after = seen.skipWhile((s) => s.state != VpnState.error).skip(1);
        expect(after.map((s) => s.state), isNot(contains(VpnState.error)));
        await e.disconnect();
      },
    );

    test('switching protocol stops the other tunnel first', () async {
      final e = hybrid();
      await e.connect(wgRequest());
      backend.current = WgStatus(running: true, lastHandshake: now);
      await waitFor(e, (s) => s.state == VpnState.connected);
      await e.connect(ovpn());
      expect(backend.calls, ['up', 'cancelUp', 'down']);
      await waitFor(e, (s) => s.state == VpnState.connected);
      expect(identical(e.active, e.openVpn), isTrue);
      await e.disconnect();
    });
  });

  group('Windows helper protocol', () {
    test('encodes requests with a length header', () {
      final bytes = encodeHelperRequest(
        'up',
        args: {'killswitch': 'on'},
        body: 'abc€',
      );
      final text = utf8.decode(bytes);
      expect(text, 'BRW1 up len=6 killswitch=on\nabc€');
      expect(utf8.decode(encodeHelperRequest('status')), 'BRW1 status len=0\n');
      expect(
        () => encodeHelperRequest('up', args: {'killswitch': 'on\nx'}),
        throwsArgumentError,
      );
    });

    test('parses replies', () {
      final r = parseHelperReply(
        '{"ok":true,"running":true,"mine":true,"state":"running","handshake":1764763200000,"rx":10,"tx":20}\n',
      );
      expect(r.ok, isTrue);
      final st = r.toStatus();
      expect(st.running, isTrue);
      expect(st.mine, isTrue);
      expect(st.lastHandshake!.millisecondsSinceEpoch, 1764763200000);
      expect(st.rxBytes, 10);
      expect(st.txBytes, 20);
      expect(st.error, isNull);

      final none = parseHelperReply(
        '{"ok":true,"running":false,"handshake":0,"error":"Unable to create network adapter"}',
      ).toStatus();
      expect(none.running, isFalse);
      expect(none.lastHandshake, isNull);
      expect(none.error, 'Unable to create network adapter');

      final err = parseHelperReply(
        '{"ok":false,"code":"config_invalid","error":"key not allowed: PostUp"}',
      );
      expect(err.ok, isFalse);
      expect(err.code, VpnErrorCode.configInvalid);

      final junk = parseHelperReply('not json');
      expect(junk.ok, isFalse);
      expect(junk.code, VpnErrorCode.unknown);
    });
  });
}
