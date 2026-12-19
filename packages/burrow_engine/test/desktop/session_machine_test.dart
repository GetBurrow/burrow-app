import 'package:flutter_test/flutter_test.dart';
import 'package:burrow_engine/burrow_engine.dart';
import 'package:burrow_engine/src/desktop/management_client.dart';
import 'package:burrow_engine/src/desktop/session_machine.dart';

class Harness {
  Harness({
    String username = 'alice',
    String password = 'p"w\\1',
    String? keyPassword,
  }) {
    m = SessionMachine(
      serverId: 'nl-1',
      username: username,
      password: password,
      privateKeyPassword: keyPassword,
      sendCommand: commands.add,
      onStatus: statuses.add,
      onStats: stats.add,
      clock: () => DateTime.fromMillisecondsSinceEpoch(now),
    );
  }

  late final SessionMachine m;
  final commands = <String>[];
  final statuses = <EngineStatus>[];
  final stats = <TrafficStats>[];
  int now = 1000;

  List<VpnState> get states => statuses.map((s) => s.state).toList();
  EngineStatus get last => statuses.last;

  void line(String l) => m.onEvent(parseManagementLine(l));
  void state(String name, [String desc = '', String ip = '']) =>
      line('>STATE:1,$name,$desc,$ip,,,,');

  /// Launch + management attached.
  void start() {
    m.onLaunching();
    m.onManagementReady();
  }
}

void main() {
  test('happy path: connecting -> connected with tunnel ip and stats', () {
    final h = Harness()..start();
    expect(h.commands, ['state on', 'bytecount 1', 'log on', 'hold release']);

    h.state('CONNECTING');
    h.line(">PASSWORD:Need 'Auth' username/password");
    expect(h.commands.sublist(4), [
      'username "Auth" "alice"',
      r'password "Auth" "p\"w\\1"',
    ]);
    for (final s in ['WAIT', 'AUTH', 'GET_CONFIG']) {
      h.state(s);
    }
    h.state('ASSIGN_IP', '', '10.8.0.6');
    h.state('ADD_ROUTES');
    h.now = 5000;
    h.state('CONNECTED', 'SUCCESS', '10.8.0.6');
    h.line('>BYTECOUNT:100,50');

    expect(h.states, [VpnState.connecting, VpnState.connected]);
    expect(h.last.tunnelIp, '10.8.0.6');
    expect(h.last.connectedAtMillis, 5000);
    expect(h.last.serverId, 'nl-1');
    expect(h.stats.single.bytesIn, 100);
    expect(h.stats.single.bytesOut, 50);
  });

  test('CONNECTED,ERROR still counts as connected', () {
    final h = Harness()..start();
    h.state('CONNECTED', 'ERROR', '10.8.0.6');
    expect(h.last.state, VpnState.connected);
  });

  test('drop after connect -> reconnecting -> connected keeps start time', () {
    final h = Harness()..start();
    h.now = 2000;
    h.state('CONNECTED', 'SUCCESS', '10.8.0.6');
    h.now = 9000;
    h.state('RECONNECTING', 'ping-restart');
    expect(h.last.state, VpnState.reconnecting);
    h.state('WAIT');
    h.state('AUTH');
    expect(h.last.state, VpnState.reconnecting);
    h.state('CONNECTED', 'SUCCESS', '10.8.0.7');
    expect(h.last.state, VpnState.connected);
    expect(h.last.connectedAtMillis, 2000);
    expect(h.last.tunnelIp, '10.8.0.7');
    expect(h.states, [
      VpnState.connecting,
      VpnState.connected,
      VpnState.reconnecting,
      VpnState.connected,
    ]);
  });

  test('RECONNECTING before first connect stays connecting', () {
    final h = Harness()..start();
    h.state('RECONNECTING', 'tls-error');
    expect(h.states, [VpnState.connecting]);
  });

  test('hold after restart is released again', () {
    final h = Harness()..start();
    h.commands.clear();
    h.line('>HOLD:Waiting for hold release:5');
    expect(h.commands, ['hold release']);
  });

  test('auth failure via PASSWORD -> SIGTERM -> error auth_failed', () {
    final h = Harness()..start();
    h.line(">PASSWORD:Need 'Auth' username/password");
    h.line(">PASSWORD:Verification Failed: 'Auth'");
    expect(h.commands.last, 'signal SIGTERM');
    h.state('EXITING', 'auth-failure');
    expect(h.m.isFinished, isFalse);
    h.m.onProcessEnded();
    expect(h.last.state, VpnState.error);
    expect(h.last.errorCode, VpnErrorCode.authFailed);
    expect(h.m.isFinished, isTrue);
  });

  test('auth failure via RECONNECTING,auth-failure', () {
    final h = Harness()..start();
    h.state('RECONNECTING', 'auth-failure');
    h.m.onProcessEnded();
    expect(h.last.errorCode, VpnErrorCode.authFailed);
  });

  test('auth failure only visible in EXITING state', () {
    final h = Harness()..start();
    h.state('EXITING', 'auth-failure');
    h.m.onProcessEnded();
    expect(h.last.errorCode, VpnErrorCode.authFailed);
  });

  test('FATAL is reported with its message', () {
    final h = Harness()..start();
    h.line('>FATAL:Cannot open TUN/TAP dev /dev/net/tun: No such device');
    h.m.onProcessEnded();
    expect(h.last.state, VpnState.error);
    expect(h.last.errorCode, VpnErrorCode.engineMissing);
    expect(h.last.errorMessage, contains('TUN/TAP'));
  });

  test('FATAL with unknown text -> unknown', () {
    final h = Harness()..start();
    h.line('>FATAL:something odd');
    h.m.onProcessEnded();
    expect(h.last.errorCode, VpnErrorCode.unknown);
    expect(h.last.errorMessage, 'something odd');
  });

  test('private key passphrase prompt without one -> private_key_password', () {
    final h = Harness()..start();
    h.line(">PASSWORD:Need 'Private Key' password");
    expect(h.commands.last, 'signal SIGTERM');
    h.m.onProcessEnded();
    expect(h.last.errorCode, VpnErrorCode.privateKeyPassword);
  });

  test('private key passphrase is sent once', () {
    final h = Harness(keyPassword: 'open sesame')..start();
    h.line(">PASSWORD:Need 'Private Key' password");
    expect(h.commands.last, 'password "Private Key" "open sesame"');
    // Asked again: the passphrase was wrong.
    h.line(">PASSWORD:Need 'Private Key' password");
    expect(h.commands.last, 'signal SIGTERM');
    h.m.onProcessEnded();
    expect(h.last.errorCode, VpnErrorCode.privateKeyPassword);
  });

  test('dynamic challenge -> challenge error carrying CRV1', () {
    final h = Harness()..start();
    h.line(">PASSWORD:Need 'Auth' username/password");
    h.line(
      ">PASSWORD:Verification Failed: 'Auth' "
      "['CRV1:R,E:Om01u7Fh4LrGBS7uh0SWmzwabUiGiW6l:Y3Ix:Please enter token PIN']",
    );
    expect(h.commands.last, 'signal SIGTERM');
    h.m.onProcessEnded();
    expect(h.last.errorCode, VpnErrorCode.challenge);
    expect(
      h.last.errorMessage,
      'CRV1:R,E:Om01u7Fh4LrGBS7uh0SWmzwabUiGiW6l:Y3Ix:Please enter token PIN',
    );
  });

  test('user stop while connected -> disconnecting -> disconnected', () {
    final h = Harness()..start();
    h.state('CONNECTED', 'SUCCESS', '10.8.0.6');
    h.m.requestStop();
    expect(h.last.state, VpnState.disconnecting);
    expect(h.commands.last, 'signal SIGTERM');
    h.state('EXITING', 'SIGTERM');
    h.m.onProcessEnded();
    expect(h.states.sublist(1), [
      VpnState.connected,
      VpnState.disconnecting,
      VpnState.disconnected,
    ]);
    expect(h.last.errorCode, isNull);
  });

  test('stop before management is up: SIGTERM sent once attached', () {
    final h = Harness();
    h.m.onLaunching();
    h.m.requestStop();
    expect(h.commands, isEmpty);
    h.m.onManagementReady();
    expect(h.commands, contains('signal SIGTERM'));
    expect(h.commands, isNot(contains('hold release')));
    h.line('>HOLD:Waiting for hold release:0');
    expect(h.commands.last, 'signal SIGTERM');
    h.line(">PASSWORD:Need 'Auth' username/password");
    expect(h.commands.where((c) => c.startsWith('username')), isEmpty);
    h.m.onProcessEnded();
    expect(h.last.state, VpnState.disconnected);
  });

  test('states after stop do not flip back to connected', () {
    final h = Harness()..start();
    h.m.requestStop();
    h.state('CONNECTED', 'SUCCESS', '10.8.0.6');
    h.state('RECONNECTING', 'x');
    expect(h.last.state, VpnState.disconnecting);
  });

  test('unexpected exit while connected -> error', () {
    final h = Harness()..start();
    h.state('CONNECTED', 'SUCCESS', '10.8.0.6');
    h.m.onProcessEnded();
    expect(h.last.state, VpnState.error);
    expect(h.last.errorCode, VpnErrorCode.unknown);
  });

  test('exit before connecting uses log inference', () {
    final h = Harness()..start();
    h.line(
      '>LOG:1,W,RESOLVE: Cannot resolve host address: nl1.example: '
      'Temporary failure in name resolution',
    );
    h.m.onProcessEnded();
    expect(h.last.errorCode, VpnErrorCode.networkUnreachable);
  });

  test('process exit hint is used when nothing better is known', () {
    final h = Harness()..start();
    h.m.onProcessEnded(
      hint: (code: VpnErrorCode.permissionDenied, message: 'cancelled'),
    );
    expect(h.last.errorCode, VpnErrorCode.permissionDenied);
    expect(h.last.errorMessage, 'cancelled');
  });

  test('earlier specific error beats exit hint', () {
    final h = Harness()..start();
    h.line(">PASSWORD:Verification Failed: 'Auth'");
    h.m.onProcessEnded(
      hint: (code: VpnErrorCode.unknown, message: 'exit code 1'),
    );
    expect(h.last.errorCode, VpnErrorCode.authFailed);
  });

  test('connect timeout -> timeout error and SIGTERM', () {
    final h = Harness()..start();
    h.state('WAIT');
    h.m.onConnectTimeout();
    expect(h.commands.last, 'signal SIGTERM');
    h.m.onProcessEnded();
    expect(h.last.errorCode, VpnErrorCode.timeout);
  });

  test('connect timeout with unreachable network in log', () {
    final h = Harness()..start();
    h.line('>LOG:1,W,write UDP: Network is unreachable (code=101)');
    h.m.onConnectTimeout();
    h.m.onProcessEnded();
    expect(h.last.errorCode, VpnErrorCode.networkUnreachable);
  });

  test('timeout is ignored once connected', () {
    final h = Harness()..start();
    h.state('CONNECTED', 'SUCCESS', '10.8.0.6');
    h.commands.clear();
    h.m.onConnectTimeout();
    expect(h.commands, isEmpty);
    expect(h.m.pendingError, isNull);
  });

  test('launch failure', () {
    final h = Harness();
    h.m.onLaunching();
    h.m.onLaunchFailed(VpnErrorCode.engineMissing, 'install openvpn');
    expect(h.states, [VpnState.connecting, VpnState.error]);
    expect(h.last.errorCode, VpnErrorCode.engineMissing);
    expect(h.last.errorMessage, 'install openvpn');
  });

  test('finish is idempotent and later events are ignored', () {
    final h = Harness()..start();
    h.m.onProcessEnded();
    final n = h.statuses.length;
    h.m.onProcessEnded();
    h.state('CONNECTED', 'SUCCESS', '10.8.0.6');
    h.m.requestStop();
    expect(h.statuses.length, n);
  });

  test('duplicate states are not re-emitted', () {
    final h = Harness()..start();
    h.state('WAIT');
    h.state('AUTH');
    h.state('GET_CONFIG');
    expect(h.states, [VpnState.connecting]);
  });

  test('reattach to running connected session', () {
    final h = Harness(username: '', password: '');
    h.m.onManagementReady(reattached: true);
    expect(h.commands, isNot(contains('hold release')));
    h.m.onReattachedState(
      parseStatePayload('1700000000,CONNECTED,SUCCESS,10.8.0.9,1.2.3.4,1194,,'),
    );
    expect(h.last.state, VpnState.connected);
    expect(h.last.tunnelIp, '10.8.0.9');
    expect(h.last.connectedAtMillis, 1700000000000);
  });

  test('inferError mapping', () {
    expect(inferError(['AUTH_FAILED'])?.code, VpnErrorCode.authFailed);
    expect(
      inferError(['Options error: Unrecognized option or missing parameter'])
          ?.code,
      VpnErrorCode.configInvalid,
    );
    expect(
      inferError([
        'There are no TAP-Windows, Wintun or ovpn-dco adapters on this system.',
      ])?.code,
      VpnErrorCode.engineMissing,
    );
    expect(
      inferError(['ERROR: Cannot ioctl TUNSETIFF tun: Operation not permitted'])
          ?.code,
      VpnErrorCode.permissionDenied,
    );
    expect(
      inferError([
        'TLS Error: TLS key negotiation failed to occur within 60 seconds',
      ])?.code,
      VpnErrorCode.timeout,
    );
    // Root cause beats a later timeout line.
    expect(
      inferError([
        'TLS Error: TLS handshake failed',
        'write UDP: No route to host',
      ])?.code,
      VpnErrorCode.networkUnreachable,
    );
    expect(inferError(['all good']), isNull);
  });
}
