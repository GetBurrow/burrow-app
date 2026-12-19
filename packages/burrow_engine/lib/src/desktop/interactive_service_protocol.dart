/// Pure-Dart parts of the OpenVPN 2.6 Interactive Service startup protocol
/// (openvpnserv.exe, see openvpn/src/openvpnserv/interactive.c and
/// openvpn-gui's StartOpenVPN). Kept free of FFI so it can be unit-tested on
/// any OS.
///
/// Client → service (one message on `\\.\pipe\openvpn<$instance>\service`):
///   UTF-16LE `workdir \0 options \0 stdin \0`
///
/// Service → client replies (UTF-16LE, no terminator):
///   success: `0x00000000\n0x<pid hex>\nProcess ID`
///   failure: `0x<error hex>\n<function or detail>\n<message>`
/// After a successful start, the service may later send another failure
/// message (e.g. `OpenVPN exited with error: exit code = 1`) and closes the
/// pipe when OpenVPN ends.
library;

import 'dart:typed_data';

/// Service-specific error codes (interactive.c).
abstract final class InteractiveServiceError {
  static const openvpnStartup = 0x20000000;
  static const startupData = 0x20000001;
  static const messageData = 0x20000002;
  static const messageType = 0x20000003;
}

/// Encodes the startup message as UTF-16LE including every NUL separator.
Uint8List encodeStartupMessage({
  required String workDir,
  required String options,
  String stdinData = '',
}) {
  final units = '$workDir\u0000$options\u0000$stdinData\u0000'.codeUnits;
  final bytes = Uint8List(units.length * 2);
  final view = ByteData.sublistView(bytes);
  for (var i = 0; i < units.length; i++) {
    view.setUint16(i * 2, units[i], Endian.little);
  }
  return bytes;
}

/// Decodes UTF-16LE [bytes], dropping trailing NULs.
String decodeUtf16le(List<int> bytes) {
  final units = <int>[];
  for (var i = 0; i + 1 < bytes.length; i += 2) {
    units.add(bytes[i] | (bytes[i + 1] << 8));
  }
  while (units.isNotEmpty && units.last == 0) {
    units.removeLast();
  }
  return String.fromCharCodes(units);
}

class ServiceReply {
  const ServiceReply({
    required this.error,
    this.pid,
    this.detail = '',
    this.message = '',
  });

  /// 0 on success, otherwise a Win32 or [InteractiveServiceError] code.
  final int error;

  /// OpenVPN process id when [error] is 0.
  final int? pid;
  final String detail;
  final String message;

  bool get ok => error == 0;

  /// The service refused our options/config because the user is not in the
  /// instance's admin group and the config is outside its config_dir.
  bool get needsAdminApproval =>
      message.contains('admin approval') || detail.contains('admin approval');

  @override
  String toString() =>
      'ServiceReply(0x${error.toRadixString(16)}, pid=$pid, $detail, $message)';
}

/// Parses a service reply. Unparsable text yields an error reply carrying
/// the raw text.
ServiceReply parseServiceReply(String text) {
  final lines = text.split('\n').map((l) => l.trim()).toList();
  int? hex(String s) {
    final t = s.toLowerCase().startsWith('0x') ? s.substring(2) : s;
    return int.tryParse(t, radix: 16);
  }

  final error = lines.isNotEmpty ? hex(lines[0]) : null;
  if (error == null) {
    return ServiceReply(error: -1, message: text.trim());
  }
  if (error == 0) {
    return ServiceReply(
      error: 0,
      pid: lines.length > 1 ? hex(lines[1]) : null,
      message: lines.length > 2 ? lines.sublist(2).join(' ') : '',
    );
  }
  return ServiceReply(
    error: error,
    detail: lines.length > 1 ? lines[1] : '',
    message: lines.length > 2 ? lines.sublist(2).join('\n') : '',
  );
}

/// Quotes one argument for CommandLineToArgvW (which the service uses to
/// split the options string).
String quoteWindowsArg(String arg) {
  if (arg.isNotEmpty && !arg.contains(RegExp(r'[\s"]'))) return arg;
  final b = StringBuffer('"');
  var backslashes = 0;
  for (final ch in arg.split('')) {
    if (ch == r'\') {
      backslashes++;
    } else if (ch == '"') {
      b.write(r'\' * (backslashes * 2 + 1));
      b.write('"');
      backslashes = 0;
    } else {
      b.write(r'\' * backslashes);
      b.write(ch);
      backslashes = 0;
    }
  }
  b.write(r'\' * (backslashes * 2));
  b.write('"');
  return b.toString();
}
