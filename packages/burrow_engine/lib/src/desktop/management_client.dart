/// Client for the OpenVPN management interface
/// (https://openvpn.net/community-resources/management-interface/).
///
/// OpenVPN is started with
/// `management 127.0.0.1 <port> <pwfile>`, `management-query-passwords` and
/// `management-hold`, so it waits for us before connecting and asks for the
/// VPN credentials over this socket (they are never written to disk).
///
/// This file is pure Dart: the parser ([parseManagementLine]) and the
/// [ManagementClient] only depend on a [ManagementTransport], which is a real
/// TCP socket in production and an in-memory fake in tests.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

// ---------------------------------------------------------------------------
// Events
// ---------------------------------------------------------------------------

/// A real-time notification (`>...` line) or prompt from OpenVPN.
sealed class ManagementEvent {
  const ManagementEvent();
}

/// `ENTER PASSWORD:` — the management password prompt (sent without a
/// trailing newline as soon as the TCP connection is accepted).
final class PasswordPromptEvent extends ManagementEvent {
  const PasswordPromptEvent();
}

/// `>STATE:time,NAME,description,localIp,remoteIp,remotePort,localAddr,localPort,localIpv6`
final class StateEvent extends ManagementEvent {
  const StateEvent({
    required this.timestamp,
    required this.name,
    this.description = '',
    this.localIp = '',
    this.remoteIp = '',
    this.localIpv6 = '',
  });

  /// Seconds since epoch as reported by OpenVPN (0 if unparsable).
  final int timestamp;

  /// CONNECTING, WAIT, AUTH, GET_CONFIG, ASSIGN_IP, ADD_ROUTES, CONNECTED,
  /// RECONNECTING, EXITING, RESOLVE, TCP_CONNECT, AUTH_PENDING.
  final String name;
  final String description;

  /// Tunnel IPv4 address (CONNECTED / ASSIGN_IP).
  final String localIp;
  final String remoteIp;
  final String localIpv6;

  @override
  String toString() => 'StateEvent($name, $description, $localIp)';
}

/// `>BYTECOUNT:in,out` (totals since the process started).
final class ByteCountEvent extends ManagementEvent {
  const ByteCountEvent(this.bytesIn, this.bytesOut);
  final int bytesIn;
  final int bytesOut;
}

/// `>PASSWORD:Need 'Auth' username/password` (possibly with `SC:`/`CRV1:`
/// suffixes we cannot satisfy; we still send username/password).
final class NeedAuthEvent extends ManagementEvent {
  const NeedAuthEvent();
}

/// `>PASSWORD:Need '<other>' ...` — e.g. a private key passphrase or HTTP
/// proxy credentials. The app never supplies these.
final class NeedOtherPasswordEvent extends ManagementEvent {
  const NeedOtherPasswordEvent(this.what);
  final String what;
}

/// `>PASSWORD:Verification Failed: 'Auth'` — wrong username/password.
final class AuthFailedEvent extends ManagementEvent {
  const AuthFailedEvent(this.detail);
  final String detail;
}

/// `>HOLD:Waiting for hold release:<n>`.
final class HoldEvent extends ManagementEvent {
  const HoldEvent();
}

/// `>FATAL:message` — OpenVPN is about to exit.
final class FatalEvent extends ManagementEvent {
  const FatalEvent(this.message);
  final String message;
}

/// `>LOG:time,flags,message` (after `log on`).
final class LogEvent extends ManagementEvent {
  const LogEvent(this.flags, this.message);
  final String flags;
  final String message;
}

/// `>INFO:...` (banner) and anything else we don't act on.
final class OtherEvent extends ManagementEvent {
  const OtherEvent(this.kind, this.payload);
  final String kind;
  final String payload;
}

/// A non-`>` line: part of a command reply (`SUCCESS: ...`, `ERROR: ...`,
/// multi-line output terminated by `END`).
final class ReplyLine extends ManagementEvent {
  const ReplyLine(this.line);
  final String line;
}

// ---------------------------------------------------------------------------
// Parser
// ---------------------------------------------------------------------------

/// Parses one line (without trailing CR/LF) from the management socket.
ManagementEvent parseManagementLine(String raw) {
  final line = raw.endsWith('\r') ? raw.substring(0, raw.length - 1) : raw;
  if (line.startsWith('ENTER PASSWORD:')) return const PasswordPromptEvent();
  if (!line.startsWith('>')) return ReplyLine(line);

  final colon = line.indexOf(':');
  if (colon < 0) return OtherEvent(line.substring(1), '');
  final kind = line.substring(1, colon);
  final payload = line.substring(colon + 1);

  switch (kind) {
    case 'STATE':
      return parseStatePayload(payload);
    case 'BYTECOUNT':
      final parts = payload.split(',');
      if (parts.length >= 2) {
        final i = int.tryParse(parts[0].trim());
        final o = int.tryParse(parts[1].trim());
        if (i != null && o != null) return ByteCountEvent(i, o);
      }
      return OtherEvent(kind, payload);
    case 'PASSWORD':
      return _parsePassword(payload);
    case 'HOLD':
      return const HoldEvent();
    case 'FATAL':
      return FatalEvent(payload.trim());
    case 'LOG':
      // time,flags,message — message may itself contain commas.
      final first = payload.indexOf(',');
      final second = first < 0 ? -1 : payload.indexOf(',', first + 1);
      if (second < 0) return LogEvent('', payload);
      return LogEvent(
        payload.substring(first + 1, second),
        payload.substring(second + 1),
      );
    default:
      return OtherEvent(kind, payload);
  }
}

/// Parses the body of a `>STATE:` notification, which is also the format of
/// each line returned by the `state` command.
StateEvent parseStatePayload(String payload) {
  final p = payload.split(',');
  String at(int i) => i < p.length ? p[i].trim() : '';
  return StateEvent(
    timestamp: int.tryParse(at(0)) ?? 0,
    name: at(1).toUpperCase(),
    description: at(2),
    localIp: at(3),
    remoteIp: at(4),
    localIpv6: at(8),
  );
}

ManagementEvent _parsePassword(String payload) {
  if (payload.startsWith('Verification Failed')) {
    return AuthFailedEvent(payload);
  }
  final need = RegExp(r"^Need '([^']+)'").firstMatch(payload);
  if (need != null) {
    final what = need.group(1)!;
    // `Need 'Auth' username/password` — also with `SC:` (static challenge).
    // `Need 'Auth' password` alone is not used by OpenVPN for user auth.
    if (what == 'Auth' && payload.contains('username')) {
      return const NeedAuthEvent();
    }
    return NeedOtherPasswordEvent(what);
  }
  return OtherEvent('PASSWORD', payload);
}

/// Quotes [value] for the management protocol / OpenVPN config parser:
/// wraps in double quotes and escapes `\` and `"`. Newlines are rejected
/// because they would terminate the command and allow injection.
String quoteManagementArg(String value) {
  if (value.contains('\n') || value.contains('\r') || value.contains('\x00')) {
    throw ArgumentError('Value must not contain line breaks or NUL');
  }
  final escaped = value.replaceAll(r'\', r'\\').replaceAll('"', r'\"');
  return '"$escaped"';
}

// ---------------------------------------------------------------------------
// Transport
// ---------------------------------------------------------------------------

/// A bidirectional byte/line channel to OpenVPN.
abstract interface class ManagementTransport {
  /// Raw text chunks as received (not necessarily line-aligned).
  Stream<String> get chunks;

  void write(String data);

  Future<void> close();
}

/// [ManagementTransport] over a TCP [Socket].
class SocketManagementTransport implements ManagementTransport {
  SocketManagementTransport(this._socket);

  final Socket _socket;

  static Future<SocketManagementTransport> connect(
    int port, {
    Duration timeout = const Duration(seconds: 2),
  }) async {
    final s = await Socket.connect(
      InternetAddress.loopbackIPv4,
      port,
      timeout: timeout,
    );
    s.setOption(SocketOption.tcpNoDelay, true);
    return SocketManagementTransport(s);
  }

  @override
  Stream<String> get chunks => _socket.cast<List<int>>().transform(
    const Utf8Decoder(allowMalformed: true),
  );

  @override
  void write(String data) => _socket.add(utf8.encode(data));

  @override
  Future<void> close() async {
    try {
      await _socket.close();
    } catch (_) {}
    _socket.destroy();
  }
}

// ---------------------------------------------------------------------------
// Client
// ---------------------------------------------------------------------------

class ManagementCommandException implements Exception {
  ManagementCommandException(this.command, this.message);
  final String command;
  final String message;
  @override
  String toString() => 'ManagementCommandException($command): $message';
}

class _Pending {
  _Pending(this.command, this.multiLine);
  final String command;
  final bool multiLine;
  final completer = Completer<List<String>>();
  final lines = <String>[];
}

/// Line-oriented management client.
///
/// * Answers the `ENTER PASSWORD:` prompt with [managementPassword].
/// * Exposes real-time notifications on [events].
/// * [command] sends a command and completes with its reply
///   (`SUCCESS:`/`ERROR:` single line, or multi-line output up to `END`).
class ManagementClient {
  ManagementClient(this._transport, {required this.managementPassword}) {
    _sub = _transport.chunks.listen(
      _onChunk,
      onError: (Object e) => _finish(e),
      onDone: () => _finish(null),
      cancelOnError: true,
    );
    _authenticated.future.ignore();
  }

  final ManagementTransport _transport;
  final String managementPassword;
  late final StreamSubscription<String> _sub;
  final _events = StreamController<ManagementEvent>.broadcast(sync: true);
  final _pending = <_Pending>[];
  final _closed = Completer<void>();
  final _authenticated = Completer<void>();
  String _buffer = '';
  bool _isClosed = false;

  /// Whether the reply to [cmd] is multi-line and terminated by `END`.
  static bool isMultiLineCommand(String cmd) {
    final t = cmd.trim().split(RegExp(r'\s+'));
    switch (t.first) {
      case 'state' || 'log' || 'echo':
        return t.length == 1 || t.last == 'all' || int.tryParse(t.last) != null;
      case 'status' || 'version' || 'help':
        return true;
    }
    return false;
  }

  /// Real-time notifications (never [ReplyLine]s).
  Stream<ManagementEvent> get events => _events.stream;

  /// Completes when the socket closes (for any reason).
  Future<void> get done => _closed.future;

  bool get isClosed => _isClosed;

  /// Completes once the management password was accepted (or immediately
  /// after the first non-prompt line when no password was requested).
  Future<void> get ready => _authenticated.future;

  void _onChunk(String chunk) {
    _buffer += chunk;
    while (true) {
      final nl = _buffer.indexOf('\n');
      if (nl < 0) break;
      final line = _buffer.substring(0, nl);
      _buffer = _buffer.substring(nl + 1);
      _handleLine(line);
    }
    // The password prompt has no newline.
    if (_buffer.startsWith('ENTER PASSWORD:')) {
      _buffer = _buffer.substring('ENTER PASSWORD:'.length);
      _handleLine('ENTER PASSWORD:');
    }
  }

  bool _awaitingPasswordReply = false;

  void _handleLine(String line) {
    final event = parseManagementLine(line);
    switch (event) {
      case PasswordPromptEvent():
        _awaitingPasswordReply = true;
        _transport.write('$managementPassword\n');
        return;
      case ReplyLine(:final line):
        if (_awaitingPasswordReply) {
          _awaitingPasswordReply = false;
          if (line.startsWith('SUCCESS')) {
            if (!_authenticated.isCompleted) _authenticated.complete();
          } else if (!_authenticated.isCompleted) {
            _authenticated.completeError(
              ManagementCommandException('password', line),
            );
          }
          return;
        }
        _onReply(line);
        return;
      default:
        // A `>` line before any prompt means no management password is set.
        if (!_authenticated.isCompleted && !_awaitingPasswordReply) {
          _authenticated.complete();
        }
        _events.add(event);
    }
  }

  void _onReply(String line) {
    if (line.isEmpty) return;
    if (_pending.isEmpty) return; // Unsolicited; ignore.
    final p = _pending.first;
    if (p.multiLine) {
      if (line == 'END') {
        _pending.removeAt(0);
        p.completer.complete(p.lines);
      } else if (line.startsWith('ERROR:') && p.lines.isEmpty) {
        _pending.removeAt(0);
        p.completer.completeError(
          ManagementCommandException(p.command, line.substring(6).trim()),
        );
      } else {
        p.lines.add(line);
      }
      return;
    }
    _pending.removeAt(0);
    if (line.startsWith('ERROR:')) {
      p.completer.completeError(
        ManagementCommandException(p.command, line.substring(6).trim()),
      );
    } else {
      p.completer.complete([line]);
    }
  }

  /// Sends [cmd] and waits for its reply.
  Future<List<String>> command(
    String cmd, {
    Duration timeout = const Duration(seconds: 10),
  }) {
    if (_isClosed) {
      return Future.error(ManagementCommandException(cmd, 'socket closed'));
    }
    if (cmd.contains('\n') || cmd.contains('\r')) {
      throw ArgumentError('Command must be a single line');
    }
    final multi = isMultiLineCommand(cmd);
    final p = _Pending(cmd, multi);
    _pending.add(p);
    _transport.write('$cmd\n');
    return p.completer.future.timeout(
      timeout,
      onTimeout: () {
        _pending.remove(p);
        throw ManagementCommandException(cmd, 'timeout');
      },
    );
  }

  /// Fire-and-forget variant that swallows errors (used for cleanup paths).
  void send(String cmd) {
    unawaited(command(cmd).then((_) {}, onError: (_) {}));
  }

  void _finish(Object? error) {
    if (_isClosed) return;
    _isClosed = true;
    for (final p in _pending) {
      p.completer.completeError(
        ManagementCommandException(p.command, error?.toString() ?? 'closed'),
      );
    }
    _pending.clear();
    if (!_authenticated.isCompleted) {
      _authenticated.completeError(
        ManagementCommandException('password', 'closed before ready'),
      );
    }
    _closed.complete();
    _events.close();
  }

  Future<void> close() async {
    await _sub.cancel();
    _finish(null);
    await _transport.close();
  }
}
