import 'dart:async';
import 'dart:io';

import 'package:burrow_engine/src/desktop/desktop_engine.dart';
import 'package:burrow_engine/src/desktop/management_client.dart';
import 'package:burrow_engine/src/desktop/ovpn_config.dart';
import 'package:burrow_engine/src/desktop/session_machine.dart';

/// In-memory management socket.
class FakeTransport implements ManagementTransport {
  final _in = StreamController<String>();
  final written = <String>[];
  void Function(String line)? onLine;
  String _partial = '';
  bool closed = false;

  /// Data from "OpenVPN" to the client.
  void serverSend(String s) {
    if (!_in.isClosed) _in.add(s);
  }

  Future<void> serverClose() async {
    closed = true;
    if (!_in.isClosed) await _in.close();
  }

  @override
  Stream<String> get chunks => _in.stream;

  @override
  void write(String data) {
    written.add(data);
    _partial += data;
    while (_partial.contains('\n')) {
      final i = _partial.indexOf('\n');
      final line = _partial.substring(0, i);
      _partial = _partial.substring(i + 1);
      onLine?.call(line);
    }
  }

  @override
  Future<void> close() => serverClose();

  /// Command lines written (without newline).
  List<String> get lines =>
      written.join().split('\n').where((l) => l.isNotEmpty).toList();
}

/// Scriptable fake of OpenVPN's management side.
class FakeOpenVpn {
  FakeOpenVpn({
    this.password = '',
    this.acceptCredentials = true,
    this.connectOnRelease = true,
  });

  /// Management password (taken from the pw file when attached to an engine).
  String password;
  bool acceptCredentials;
  bool connectOnRelease;
  FakeTransport? transport;
  final commands = <String>[];
  String? username;
  String? vpnPassword;
  final ended = Completer<void>();
  bool _released = false;

  /// Like Windows: after SIGTERM the management socket closes at once but
  /// the process keeps running this long (undoing routes, releasing the
  /// adapter) before it exits.
  Duration exitLinger = Duration.zero;

  /// Delay before each command's `SUCCESS` reply, and the number of commands
  /// that arrived while an earlier reply was still outstanding (OpenVPN on
  /// Windows can leave such a command unread).
  Duration replyDelay = Duration.zero;
  int overlappingCommands = 0;
  int _outstanding = 0;

  FakeTransport accept() {
    final t = FakeTransport();
    transport = t;
    var authed = false;
    t.onLine = (line) {
      if (!authed) {
        authed = true;
        if (line == password) {
          t.serverSend(
            'SUCCESS: password is correct\n'
            '>INFO:OpenVPN Management Interface Version 5 -- type \'help\' for more info\n'
            '>HOLD:Waiting for hold release:0\n',
          );
        } else {
          t.serverSend('ERROR: bad password\n');
          t.serverClose();
        }
        return;
      }
      commands.add(line);
      _onCommand(line);
    };
    scheduleMicrotask(() => t.serverSend('ENTER PASSWORD:'));
    return t;
  }

  void send(String s) => transport?.serverSend(s);

  void _onCommand(String line) {
    final t = transport!;
    if (line == 'state') {
      t.serverSend(
        '1700000000,CONNECTED,SUCCESS,10.8.0.9,198.51.100.1,1194,,\nEND\n',
      );
      return;
    }
    if (_outstanding > 0) overlappingCommands++;
    if (replyDelay > Duration.zero) {
      _outstanding++;
      Future<void>.delayed(replyDelay, () {
        _outstanding--;
        t.serverSend('SUCCESS: ok\n');
        _afterReply(line);
      });
      return;
    }
    t.serverSend('SUCCESS: ok\n');
    _afterReply(line);
  }

  void _afterReply(String line) {
    if (line == 'hold release' && connectOnRelease && !_released) {
      // Like OpenVPN, only the initial hold starts the connection.
      _released = true;
      send('>STATE:1700000001,CONNECTING,,,,,,\n');
      send(">PASSWORD:Need 'Auth' username/password\n");
    } else if (line.startsWith('username "Auth"')) {
      username = _unquote(line.substring('username "Auth" '.length));
    } else if (line.startsWith('password "Auth"')) {
      vpnPassword = _unquote(line.substring('password "Auth" '.length));
      if (acceptCredentials) {
        send('>STATE:1700000002,AUTH,,,,,,\n');
        send('>STATE:1700000003,GET_CONFIG,,,,,,\n');
        send('>STATE:1700000004,ASSIGN_IP,,10.8.0.6,,,,\n');
        send(
          '>STATE:1700000005,CONNECTED,SUCCESS,10.8.0.6,198.51.100.1,1194,,\n',
        );
        send('>BYTECOUNT:1000,200\n');
      } else {
        send(">PASSWORD:Verification Failed: 'Auth'\n");
        send('>STATE:1700000006,EXITING,auth-failure,,,,,\n');
        exit();
      }
    } else if (line == 'signal SIGTERM') {
      send('>STATE:1700000009,EXITING,SIGTERM,,,,,\n');
      exit();
    }
  }

  void exit() {
    scheduleMicrotask(() async {
      await transport?.serverClose();
      if (exitLinger > Duration.zero) await Future<void>.delayed(exitLinger);
      if (!ended.isCompleted) ended.complete();
    });
  }

  static String _unquote(String q) => q
      .substring(1, q.length - 1)
      .replaceAll(r'\"', '"')
      .replaceAll(r'\\', r'\');
}

class FakeProcess implements LaunchedOpenVpn {
  FakeProcess(this.vpn, {this.exitHint});
  final FakeOpenVpn vpn;
  final ErrorInfo? exitHint;
  bool forceStopped = false;
  final _out = StreamController<String>.broadcast();

  @override
  Future<ErrorInfo?> get exited => vpn.ended.future.then((_) => exitHint);

  @override
  Stream<String> get output => _out.stream;

  void log(String line) => _out.add(line);

  @override
  Future<void> forceStop() async {
    forceStopped = true;
    vpn.exit();
  }
}

class FakeLauncher implements OpenVpnLauncher {
  FakeLauncher(this.root, {this.vpnFactory});

  final Directory root;
  FakeOpenVpn Function()? vpnFactory;
  LaunchException? availabilityError;
  LaunchException? launchError;
  final launched = <FakeProcess>[];
  String? lastConfigText;
  File? lastConfig;
  FakeOpenVpn? current;

  @override
  DesktopPlatform platform = DesktopPlatform.linux;

  @override
  Duration managementConnectTimeout = const Duration(seconds: 2);

  @override
  Future<void> checkAvailable() async {
    if (availabilityError != null) throw availabilityError!;
  }

  @override
  Future<Directory> privateDir() async => Directory('${root.path}/run');

  @override
  Future<Directory> configDir() async =>
      Directory('${root.path}/run').create(recursive: true);

  @override
  Future<void> restrictPermissions(
    FileSystemEntity e, {
    bool dir = false,
  }) async {}

  @override
  Future<LaunchedOpenVpn> launch(File config) async {
    if (launchError != null) throw launchError!;
    lastConfig = config;
    lastConfigText = await config.readAsString();
    final vpn = (vpnFactory ?? FakeOpenVpn.new)();
    // Read the management password the engine generated.
    final pw = File(
      '${root.path}/run/${OpenVpnDesktopEngine.passwordFileName}',
    );
    vpn.password = (await pw.readAsString()).trim();
    current = vpn;
    final proc = FakeProcess(vpn);
    launched.add(proc);
    return proc;
  }

  /// Connector handed to the engine: connects to [current] if launched.
  Future<ManagementTransport> connect(int port, Duration timeout) async {
    final vpn = current;
    if (vpn == null || vpn.ended.isCompleted) {
      throw const SocketException('connection refused');
    }
    return vpn.accept();
  }
}
