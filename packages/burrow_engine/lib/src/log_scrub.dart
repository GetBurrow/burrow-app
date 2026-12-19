/// Removes secrets and personal network details from log lines before they
/// are shown to support. Shared by the desktop engines and the app.
///
/// Redacts: inline auth-user-pass / PEM / tls-crypt blocks, WireGuard
/// PrivateKey/PresharedKey, password/token fields, bearer tokens and public
/// IPv4/IPv6 addresses. Private/tunnel ranges (10/8, 172.16/12, 192.168/16,
/// 100.64/10, fd00::/8) and loopback are kept because they help diagnosis.
library;

final _pem = RegExp(r'-----BEGIN [A-Z ]+-----[\s\S]*?-----END [A-Z ]+-----');
final _keyValue = RegExp(
  r'((?:private[-_ ]?key|preshared[-_ ]?key|password|passwd|secret|token|authorization)\s*[=:]\s*)\S+',
  caseSensitive: false,
);
final _bearer = RegExp(r'(Bearer\s+)[A-Za-z0-9._~+/=-]+', caseSensitive: false);
final _ipv4 = RegExp(r'\b(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})\b');
final _ipv6 = RegExp(r'\b(?:[0-9a-fA-F]{1,4}:){2,7}[0-9a-fA-F]{1,4}\b');

bool _privateV4(int a, int b) =>
    a == 10 ||
    a == 127 ||
    (a == 172 && b >= 16 && b <= 31) ||
    (a == 192 && b == 168) ||
    (a == 100 && b >= 64 && b <= 127) ||
    a == 0;

String scrubLogText(String text) {
  var out = text.replaceAll(_pem, '[redacted key material]');
  out = out.replaceAllMapped(
    RegExp(r'<(auth-user-pass|tls-crypt|tls-auth|key|secret)>[\s\S]*?</\1>'),
    (m) => '<${m[1]}>[redacted]</${m[1]}>',
  );
  // Bearer first, so "Authorization: Bearer x" loses the token, not the word.
  out = out.replaceAllMapped(_bearer, (m) => '${m[1]}[redacted]');
  out = out.replaceAllMapped(
    _keyValue,
    (m) => m[0]!.endsWith('[redacted]') ? m[0]! : '${m[1]}[redacted]',
  );
  out = out.replaceAllMapped(_ipv4, (m) {
    final parts = [for (var i = 1; i <= 4; i++) int.tryParse(m[i]!) ?? 999];
    if (parts.any((p) => p > 255)) return m[0]!;
    return _privateV4(parts[0], parts[1]) ? m[0]! : '[ip]';
  });
  out = out.replaceAllMapped(_ipv6, (m) {
    final v = m[0]!.toLowerCase();
    return v.startsWith('fd') || v.startsWith('fe80') || v == '::1'
        ? m[0]!
        : '[ipv6]';
  });
  return out;
}

/// Size-capped ring of timestamped, scrubbed lines.
class LogRing {
  LogRing({this.capacity = 2000});
  final int capacity;
  final _lines = <String>[];

  void add(String line, {DateTime? at}) {
    final ts = (at ?? DateTime.now()).toUtc().toIso8601String();
    for (final part in scrubLogText(line).split('\n')) {
      if (part.trim().isEmpty) continue;
      _lines.add('$ts $part');
    }
    if (_lines.length > capacity) {
      _lines.removeRange(0, _lines.length - capacity);
    }
  }

  /// Re-adds lines that already carry a timestamp (restored from disk).
  void restore(Iterable<String> timestamped) {
    for (final line in timestamped) {
      if (line.trim().isNotEmpty) _lines.add(scrubLogText(line));
    }
    if (_lines.length > capacity) {
      _lines.removeRange(0, _lines.length - capacity);
    }
  }

  List<String> get lines => List.unmodifiable(_lines);
}
