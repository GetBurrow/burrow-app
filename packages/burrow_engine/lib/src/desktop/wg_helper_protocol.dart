/// Pure-Dart side of the Burrow Windows helper service protocol
/// (packaging/windows/helper, pipe `\\.\pipe\burrow-helper`). Kept free
/// of FFI so it can be unit-tested on any OS.
///
/// Request (client → service), one per connection:
///
///     BRW1 <command> len=<body bytes> [key=value ...]\n<body>
///
/// Commands: `up` (body: wg-quick config; `killswitch=on|off`), `down`,
/// `status`. The service answers with one JSON object and closes the pipe:
///
///     {"ok":true,"running":true,"mine":true,"state":"running",
///      "handshake":1764770000000,"rx":123,"tx":456}
///     {"ok":false,"code":"config_invalid","error":"..."}
///
/// `code` uses the engine's [VpnErrorCode] values. `handshake` is the
/// latest handshake in epoch milliseconds (0 = none yet).
library;

import 'dart:convert';
import 'dart:typed_data';

import '../../burrow_engine.dart';
import 'wireguard_engine.dart';

const helperPipeName = r'\\.\pipe\burrow-helper';

Uint8List encodeHelperRequest(
  String command, {
  Map<String, String> args = const {},
  String body = '',
}) {
  final bodyBytes = utf8.encode(body);
  final header = StringBuffer('BRW1 $command len=${bodyBytes.length}');
  args.forEach((k, v) {
    if (!RegExp(r'^[a-z]+$').hasMatch(k) ||
        !RegExp(r'^[a-z0-9]+$').hasMatch(v)) {
      throw ArgumentError('bad helper argument $k=$v');
    }
    header.write(' $k=$v');
  });
  header.write('\n');
  return Uint8List.fromList([...utf8.encode(header.toString()), ...bodyBytes]);
}

class HelperReply {
  const HelperReply({
    required this.ok,
    this.code,
    this.error,
    this.running = false,
    this.mine = false,
    this.state,
    this.handshakeMillis = 0,
    this.rx = 0,
    this.tx = 0,
  });

  final bool ok;
  final String? code;
  final String? error;
  final bool running;
  final bool mine;
  final String? state;
  final int handshakeMillis;
  final int rx;
  final int tx;

  WgStatus toStatus() => WgStatus(
    running: running,
    mine: mine,
    lastHandshake: handshakeMillis > 0
        ? DateTime.fromMillisecondsSinceEpoch(handshakeMillis, isUtc: true)
        : null,
    rxBytes: rx,
    txBytes: tx,
    error: (error == null || error!.isEmpty) ? null : error,
  );
}

HelperReply parseHelperReply(String text) {
  final Object? decoded;
  try {
    decoded = jsonDecode(text.trim());
  } on FormatException {
    return HelperReply(
      ok: false,
      code: VpnErrorCode.unknown,
      error: 'Unexpected reply from the Burrow service: ${text.trim()}',
    );
  }
  if (decoded is! Map) {
    return const HelperReply(
      ok: false,
      code: VpnErrorCode.unknown,
      error: 'Unexpected reply from the Burrow service.',
    );
  }
  int n(Object? v) => v is num ? v.toInt() : 0;
  return HelperReply(
    ok: decoded['ok'] == true,
    code: decoded['code'] as String?,
    error: decoded['error'] as String?,
    running: decoded['running'] == true,
    mine: decoded['mine'] == true,
    state: decoded['state'] as String?,
    handshakeMillis: n(decoded['handshake']),
    rx: n(decoded['rx']),
    tx: n(decoded['tx']),
  );
}
