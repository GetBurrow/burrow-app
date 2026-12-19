import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;
import 'package:win32/win32.dart';

import '../../burrow_engine.dart';
import 'desktop_engine.dart';
import 'hybrid_engine.dart';
import 'interactive_service_protocol.dart';
import 'ovpn_config.dart';
import 'session_machine.dart';
import 'wg_helper_protocol.dart';
import 'wireguard_engine.dart';

/// Windows engine: starts OpenVPN 2.6 through Burrow's dedicated
/// OpenVPN Interactive Service instance (`openvpnserv.exe -instance
/// interactive $Burrow`, installed by packaging/windows/burrow.iss),
/// so the app itself runs unelevated. The service launches `openvpn.exe`
/// with the user's token and performs privileged network changes (routes,
/// DNS, adapter config, block-outside-dns WFP filters) on its behalf.
///
/// WireGuard tunnels go through the Burrow helper service
/// (packaging/windows/helper), see [WindowsWireGuardBackend].
class WindowsVpnEngine extends DesktopVpnEngine {
  WindowsVpnEngine({
    OpenVpnLauncher? launcher,
    WireGuardBackend? wireGuardBackend,
    ManagementConnector? connector,
    bool reattach = true,
  }) : super(
         openVpn: OpenVpnDesktopEngine(
           launcher ?? WindowsOpenVpnLauncher(),
           connector: connector,
           reattach: reattach,
         ),
         wireGuard: WireGuardDesktopEngine(
           wireGuardBackend ?? WindowsWireGuardBackend(),
           reattach: reattach,
         ),
       );
}

class WindowsOpenVpnLauncher implements OpenVpnLauncher {
  WindowsOpenVpnLauncher({this.instance = defaultInstance});

  /// Service instance suffix. Service name `OpenVPNServiceInteractive$Burrow`,
  /// registry `HKLM\SOFTWARE\OpenVPN$Burrow`.
  static const defaultInstance = r'$Burrow';

  final String instance;

  /// Adapter names created by the installer (burrow.iss).
  static const dcoAdapterName = 'Burrow';
  static const tapAdapterName = 'Burrow TAP';

  String get pipeName => '\\\\.\\pipe\\openvpn$instance\\service';
  String get registryKey => 'SOFTWARE\\OpenVPN$instance';

  @override
  DesktopPlatform get platform => DesktopPlatform.windows;

  @override
  Duration get managementConnectTimeout => const Duration(seconds: 30);

  /// `<app dir>\openvpn\bin` — where the installer puts openvpn.exe,
  /// openvpnserv.exe, wintun.dll and the OpenSSL / pkcs11-helper DLLs.
  String get bundledBinDir =>
      p.join(p.dirname(Platform.resolvedExecutable), 'openvpn', 'bin');

  String get _localAppData =>
      Platform.environment['LOCALAPPDATA'] ??
      p.join(Platform.environment['USERPROFILE'] ?? r'C:\', 'AppData', 'Local');

  @override
  Future<void> checkAvailable() async {
    final exe = p.join(bundledBinDir, 'openvpn.exe');
    final registered = readHklmString(registryKey, 'exe_path');
    if (!File(exe).existsSync() &&
        (registered == null || !File(registered).existsSync())) {
      throw LaunchException(
        VpnErrorCode.engineMissing,
        'OpenVPN components are missing. Please reinstall Burrow.',
      );
    }
  }

  @override
  Future<Directory> privateDir() async =>
      Directory(p.join(_localAppData, 'Burrow', 'run'));

  /// A fresh, randomly named directory inside the service's `config_dir`
  /// (default `C:\ProgramData\Burrow\profiles`). The service only runs
  /// configs from there for users outside the OpenVPN admin group, and the
  /// installer's ACL gives each user-created subdirectory CREATOR OWNER
  /// rights only, so other users cannot read or swap our config.
  @override
  Future<Directory> configDir() async {
    final base =
        readHklmString(registryKey, 'config_dir') ??
        p.join(
          Platform.environment['ProgramData'] ?? r'C:\ProgramData',
          'Burrow',
          'profiles',
        );
    final dir = Directory(base);
    if (!dir.existsSync()) {
      throw LaunchException(
        VpnErrorCode.engineMissing,
        'Burrow profile directory "$base" is missing. Please reinstall Burrow.',
      );
    }
    // Keep the exact registry spelling: the service compares the prefix
    // case-sensitively.
    return Directory('$base${base.endsWith(r'\') ? '' : r'\'}').createTemp('s');
  }

  /// Files live under %LOCALAPPDATA% (user-only ACL) or a CREATOR OWNER
  /// directory; inherited ACLs are already restrictive.
  @override
  Future<void> restrictPermissions(
    FileSystemEntity entity, {
    bool dir = false,
  }) async {}

  File get logFile =>
      File(p.join(_localAppData, 'Burrow', 'logs', 'openvpn.log'));

  @override
  Future<LaunchedOpenVpn> launch(File config) async {
    await logFile.parent.create(recursive: true);
    // Our own adapters (created by the installer), never another OpenVPN
    // app's (e.g. OpenVPN Connect's). Profiles ovpn-dco can't run
    // (compression, fragment, dev tap, ...) use the tap-windows6 adapter.
    final driver = windowsDriverFor(await config.readAsString());
    final options = [
      '--config',
      quoteWindowsArg(config.path),
      '--log',
      quoteWindowsArg(logFile.path),
      if (driver == WindowsDriver.dco) ...[
        '--dev-node',
        quoteWindowsArg(dcoAdapterName),
      ] else ...[
        '--windows-driver',
        'tap-windows6',
        '--dev-node',
        quoteWindowsArg(tapAdapterName),
      ],
    ].join(' ');
    final payload = encodeStartupMessage(
      workDir: config.parent.path,
      options: options,
    );

    final rp = ReceivePort();
    await Isolate.spawn(
      _servicePipeIsolate,
      [rp.sendPort, pipeName, payload],
      errorsAreFatal: true,
      onExit: rp.sendPort,
    );
    final messages = rp.asBroadcastStream();
    final first = await messages.first.timeout(
      const Duration(seconds: 20),
      onTimeout: () => {'kind': 'error', 'code': -1, 'message': 'timeout'},
    );
    final m = first is Map ? first : const {'kind': 'closed'};
    switch (m['kind']) {
      case 'started':
        return _WindowsProcess(m['pid'] as int?, messages, rp, logFile);
      case 'missing':
        rp.close();
        throw LaunchException(
          VpnErrorCode.engineMissing,
          'The Burrow background service is not running. Reinstall '
          'Burrow or start the "OpenVPNServiceInteractive$instance" '
          'service.',
        );
      case 'error':
        rp.close();
        final reply = ServiceReply(
          error: (m['code'] as int?) ?? -1,
          detail: (m['detail'] as String?) ?? '',
          message: (m['message'] as String?) ?? '',
        );
        if (reply.needsAdminApproval || reply.error == 5 /* ACCESS_DENIED */ ) {
          throw LaunchException(
            VpnErrorCode.permissionDenied,
            'The Burrow service refused to start OpenVPN: '
            '${reply.message.isEmpty ? reply.detail : reply.message}',
          );
        }
        throw LaunchException(
          VpnErrorCode.unknown,
          'Could not start OpenVPN: ${reply.message.isEmpty ? reply.detail : reply.message} '
          '(0x${reply.error.toUnsigned(32).toRadixString(16)})',
        );
      default:
        rp.close();
        throw LaunchException(
          VpnErrorCode.unknown,
          'The Burrow service closed the connection unexpectedly.',
        );
    }
  }
}

class _WindowsProcess implements LaunchedOpenVpn {
  _WindowsProcess(this.pid, Stream<Object?> messages, this._port, this._log) {
    _sub = messages.listen((msg) {
      if (msg is Map && msg['kind'] == 'exit') {
        _exitMessage = msg['message'] as String?;
      } else if (msg == null || (msg is Map && msg['kind'] == 'closed')) {
        _done();
      }
    });
  }

  final int? pid;
  final ReceivePort _port;
  final File _log;
  late final StreamSubscription<Object?> _sub;
  final _exited = Completer<ErrorInfo?>();
  String? _exitMessage;

  void _done() {
    if (_exited.isCompleted) return;
    _sub.cancel();
    _port.close();
    ErrorInfo? hint;
    final msg = _exitMessage;
    if (msg != null) {
      hint =
          inferError(_tailLog()) ?? (code: VpnErrorCode.unknown, message: msg);
    }
    _exited.complete(hint);
  }

  List<String> _tailLog() {
    try {
      final lines = _log.readAsLinesSync();
      return lines.length > 40 ? lines.sublist(lines.length - 40) : lines;
    } catch (_) {
      return const [];
    }
  }

  @override
  Future<ErrorInfo?> get exited => _exited.future;

  @override
  Stream<String> get output => const Stream.empty();

  /// OpenVPN runs with the user's token, so we may terminate it ourselves.
  /// The interactive service undoes routes/DNS/WFP filters when it exits.
  @override
  Future<void> forceStop() async {
    final id = pid;
    if (id == null) return;
    final h = OpenProcess(PROCESS_TERMINATE, FALSE, id);
    if (h == 0) return;
    try {
      TerminateProcess(h, 1);
    } finally {
      CloseHandle(h);
    }
  }
}

// ---------------------------------------------------------------------------
// WireGuard through the Burrow helper service
// ---------------------------------------------------------------------------

/// Talks to the Burrow helper service (LocalSystem, installed by
/// burrow.iss) over `\\.\pipe\burrow-helper`. The service runs
/// the tunnel as its own `WireGuardTunnel$Burrow-WireGuard` service with
/// WireGuard's tunnel code and the official wireguard.dll (wireguard-nt).
class WindowsWireGuardBackend extends WireGuardBackend {
  WindowsWireGuardBackend({this.pipeName = helperPipeName});

  final String pipeName;

  String get _localAppData =>
      Platform.environment['LOCALAPPDATA'] ??
      p.join(Platform.environment['USERPROFILE'] ?? r'C:\', 'AppData', 'Local');

  /// wireguard.dll ships next to the helper in `<app>\wireguard\`.
  String get bundledDir =>
      p.join(p.dirname(Platform.resolvedExecutable), 'wireguard');

  Future<HelperReply> _request(
    String command, {
    Map<String, String> args = const {},
    String body = '',
    Duration timeout = const Duration(seconds: 10),
  }) async {
    final payload = encodeHelperRequest(command, args: args, body: body);
    final name = pipeName;
    final Object? r;
    try {
      r = await Isolate.run(() => _pipeTransact(name, payload))
          .timeout(timeout);
    } on TimeoutException {
      return const HelperReply(
        ok: false,
        code: VpnErrorCode.timeout,
        error: 'The Burrow service did not answer in time.',
      );
    }
    if (r is int) {
      if (r == ERROR_FILE_NOT_FOUND || r == ERROR_PATH_NOT_FOUND) {
        return const HelperReply(
          ok: false,
          code: VpnErrorCode.engineMissing,
          error:
              'The Burrow helper service is not running. Reinstall '
              'Burrow or start the "Burrow Helper" service.',
        );
      }
      if (r == ERROR_ACCESS_DENIED) {
        return const HelperReply(
          ok: false,
          code: VpnErrorCode.permissionDenied,
          error: 'Access to the Burrow helper service was denied.',
        );
      }
      return HelperReply(
        ok: false,
        code: VpnErrorCode.unknown,
        error: 'Could not talk to the Burrow service (error $r).',
      );
    }
    return parseHelperReply(r as String);
  }

  @override
  Future<bool> isAvailable() async {
    final dll = p.join(bundledDir, 'wireguard.dll');
    if (!File(dll).existsSync()) {
      throw StateError('WireGuard unavailable: $dll is missing');
    }
    final r = await _request('status', timeout: const Duration(seconds: 3));
    if (!r.ok) {
      throw StateError(
        'WireGuard unavailable: helper service ($pipeName) answered '
        '${r.code ?? ''} ${r.error ?? 'not ok'}',
      );
    }
    return true;
  }

  @override
  Future<Directory> privateDir() async =>
      Directory(p.join(_localAppData, 'Burrow', 'run'));

  @override
  Future<void> up(String config, {required bool killSwitch}) async {
    final r = await _request(
      'up',
      args: {'killswitch': killSwitch ? 'on' : 'off'},
      body: config,
      timeout: const Duration(seconds: 45),
    );
    if (!r.ok) {
      throw LaunchException(
        r.code ?? VpnErrorCode.unknown,
        r.error ?? 'Could not start WireGuard.',
      );
    }
  }

  @override
  Future<void> down() async {
    final r = await _request('down', timeout: const Duration(seconds: 30));
    if (!r.ok && r.code != VpnErrorCode.engineMissing) {
      throw LaunchException(
        r.code ?? VpnErrorCode.unknown,
        r.error ?? 'down failed',
      );
    }
  }

  @override
  Future<WgStatus> status() async {
    final r = await _request('status', timeout: const Duration(seconds: 5));
    if (!r.ok) {
      // Helper gone (uninstalled / stopped): its tunnel service is stopped
      // with it.
      if (r.code == VpnErrorCode.engineMissing) return WgStatus.down;
      throw LaunchException(
        r.code ?? VpnErrorCode.unknown,
        r.error ?? 'status failed',
      );
    }
    return r.toStatus();
  }
}

/// Isolate body: sends [payload] to the helper pipe and reads the reply until
/// the service closes the pipe. Returns the reply text, or a Win32 error code
/// when the pipe could not be opened.
const _fileWriteData = 0x0002; // FILE_WRITE_DATA

Object _pipeTransact(String name, Uint8List payload) {
  final kernel32 = DynamicLibrary.open('kernel32.dll');
  final waitNamedPipe = kernel32
      .lookupFunction<_WaitNamedPipeNative, _WaitNamedPipeDart>(
        'WaitNamedPipeW',
      );
  final namePtr = name.toNativeUtf16();
  var handle = INVALID_HANDLE_VALUE;
  try {
    for (var attempt = 0; attempt < 5; attempt++) {
      handle = CreateFile(
        namePtr,
        // Read + write data only. GENERIC_WRITE would also ask for
        // FILE_APPEND_DATA (= create pipe instance) and FILE_WRITE_EA, which
        // the helper's pipe ACL deliberately doesn't grant to users, so
        // Windows refused the whole open (non-elevated users had no WireGuard).
        GENERIC_READ | _fileWriteData,
        0,
        nullptr,
        OPEN_EXISTING,
        0,
        NULL,
      );
      if (handle != INVALID_HANDLE_VALUE) break;
      final err = GetLastError();
      if (err != ERROR_PIPE_BUSY) return err;
      waitNamedPipe(namePtr, 2000);
    }
    if (handle == INVALID_HANDLE_VALUE) return ERROR_PIPE_BUSY;
  } finally {
    calloc.free(namePtr);
  }
  final data = calloc<Uint8>(payload.length);
  final written = calloc<Uint32>();
  final buf = calloc<Uint8>(4096);
  final read = calloc<Uint32>();
  final reply = BytesBuilder();
  try {
    data.asTypedList(payload.length).setAll(0, payload);
    var off = 0;
    while (off < payload.length) {
      if (WriteFile(
            handle,
            data + off,
            payload.length - off,
            written,
            nullptr,
          ) ==
          0) {
        return GetLastError();
      }
      off += written.value;
    }
    while (true) {
      final ok = ReadFile(handle, buf, 4096, read, nullptr);
      if (read.value > 0) reply.add(buf.asTypedList(read.value));
      if (ok == 0 && GetLastError() != ERROR_MORE_DATA) break;
      if (ok != 0 && read.value == 0) break;
    }
    return utf8.decode(reply.takeBytes(), allowMalformed: true);
  } finally {
    CloseHandle(handle);
    calloc.free(data);
    calloc.free(written);
    calloc.free(buf);
    calloc.free(read);
  }
}

// ---------------------------------------------------------------------------
// FFI: registry + named pipe (blocking calls run in a helper isolate)
// ---------------------------------------------------------------------------

/// Reads a REG_SZ value from HKLM, or null.
String? readHklmString(String subKey, String value) {
  if (!Platform.isWindows) return null;
  final sk = subKey.toNativeUtf16();
  final v = value.toNativeUtf16();
  final size = calloc<Uint32>();
  Pointer<Uint8> buf = nullptr;
  try {
    if (RegGetValue(
          HKEY_LOCAL_MACHINE,
          sk,
          v,
          RRF_RT_REG_SZ,
          nullptr,
          nullptr,
          size,
        ) !=
        ERROR_SUCCESS) {
      return null;
    }
    buf = calloc<Uint8>(size.value + 2);
    if (RegGetValue(
          HKEY_LOCAL_MACHINE,
          sk,
          v,
          RRF_RT_REG_SZ,
          nullptr,
          buf,
          size,
        ) !=
        ERROR_SUCCESS) {
      return null;
    }
    final s = buf.cast<Utf16>().toDartString();
    return s.isEmpty ? null : s;
  } finally {
    calloc.free(sk);
    calloc.free(v);
    calloc.free(size);
    if (buf != nullptr) calloc.free(buf);
  }
}

typedef _WaitNamedPipeNative = Int32 Function(Pointer<Utf16>, Uint32);
typedef _WaitNamedPipeDart = int Function(Pointer<Utf16>, int);

/// Isolate entry point. Messages sent back:
///   {'kind': 'started', 'pid': int?}
///   {'kind': 'missing'}                      pipe does not exist
///   {'kind': 'error', 'code', 'detail', 'message'}
///   {'kind': 'exit', 'message'}              later failure report
///   {'kind': 'closed'}                       pipe closed (OpenVPN ended)
void _servicePipeIsolate(List<Object?> args) {
  final out = args[0]! as SendPort;
  final name = args[1]! as String;
  final payload = args[2]! as Uint8List;

  final kernel32 = DynamicLibrary.open('kernel32.dll');
  final waitNamedPipe = kernel32
      .lookupFunction<_WaitNamedPipeNative, _WaitNamedPipeDart>(
        'WaitNamedPipeW',
      );

  final namePtr = name.toNativeUtf16();
  var handle = INVALID_HANDLE_VALUE;
  try {
    for (var attempt = 0; attempt < 5; attempt++) {
      handle = CreateFile(
        namePtr,
        GENERIC_READ | GENERIC_WRITE,
        0,
        nullptr,
        OPEN_EXISTING,
        0,
        NULL,
      );
      if (handle != INVALID_HANDLE_VALUE) break;
      final err = GetLastError();
      if (err == ERROR_PIPE_BUSY) {
        waitNamedPipe(namePtr, 5000);
        continue;
      }
      if (err == ERROR_FILE_NOT_FOUND || err == ERROR_PATH_NOT_FOUND) {
        out.send({'kind': 'missing'});
        return;
      }
      out.send({
        'kind': 'error',
        'code': err,
        'detail': 'CreateFile',
        'message': '',
      });
      return;
    }
    if (handle == INVALID_HANDLE_VALUE) {
      out.send({
        'kind': 'error',
        'code': ERROR_PIPE_BUSY,
        'detail': 'CreateFile',
        'message': 'service busy',
      });
      return;
    }
  } finally {
    calloc.free(namePtr);
  }

  final mode = calloc<Uint32>()..value = PIPE_READMODE_MESSAGE;
  SetNamedPipeHandleState(handle, mode, nullptr, nullptr);
  calloc.free(mode);

  final data = calloc<Uint8>(payload.length);
  final written = calloc<Uint32>();
  try {
    data.asTypedList(payload.length).setAll(0, payload);
    if (WriteFile(handle, data, payload.length, written, nullptr) == 0) {
      out.send({
        'kind': 'error',
        'code': GetLastError(),
        'detail': 'WriteFile',
        'message': '',
      });
      CloseHandle(handle);
      return;
    }
  } finally {
    calloc.free(data);
    calloc.free(written);
  }

  var first = true;
  while (true) {
    final msg = _readPipeMessage(handle);
    if (msg == null) break;
    final reply = parseServiceReply(decodeUtf16le(msg));
    if (first) {
      first = false;
      if (reply.ok) {
        out.send({'kind': 'started', 'pid': reply.pid});
        continue;
      }
      out.send({
        'kind': 'error',
        'code': reply.error,
        'detail': reply.detail,
        'message': reply.message,
      });
      CloseHandle(handle);
      return;
    }
    if (!reply.ok) {
      out.send({
        'kind': 'exit',
        'message': reply.message.isEmpty ? reply.detail : reply.message,
      });
    }
  }
  CloseHandle(handle);
  out.send(
    first
        ? {
            'kind': 'error',
            'code': -1,
            'detail': 'ReadFile',
            'message': 'no reply from service',
          }
        : {'kind': 'closed'},
  );
}

/// Reads one complete pipe message, or null when the pipe is closed/broken.
Uint8List? _readPipeMessage(int handle) {
  const chunk = 4096;
  final buf = calloc<Uint8>(chunk);
  final read = calloc<Uint32>();
  final builder = BytesBuilder();
  try {
    while (true) {
      final ok = ReadFile(handle, buf, chunk, read, nullptr);
      if (read.value > 0) builder.add(buf.asTypedList(read.value));
      if (ok != 0) return builder.takeBytes();
      if (GetLastError() == ERROR_MORE_DATA) continue;
      return null;
    }
  } finally {
    calloc.free(buf);
    calloc.free(read);
  }
}
