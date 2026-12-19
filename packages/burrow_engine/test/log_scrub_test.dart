import 'package:flutter_test/flutter_test.dart';
import 'package:burrow_engine/burrow_engine.dart';

void main() {
  test('redacts secrets and public IPs, keeps tunnel addresses', () {
    const input = '''
PrivateKey = aGVsbG8td29ybGQtcHJpdmF0ZS1rZXktYmFzZTY0PT0=
password=hunter2 Authorization: Bearer abc.def.ghi
-----BEGIN PRIVATE KEY-----
MIIEv...
-----END PRIVATE KEY-----
<auth-user-pass>
alice
s3cret
</auth-user-pass>
Peer Connection Initiated with [AF_INET]81.2.69.160:51234 tun 10.8.0.6 gw 10.100.0.1
v6 2a00:1450:4009:81f::200e and fd5b:8b:0:100::2
''';
    final out = scrubLogText(input);
    for (final secret in [
      'aGVsbG8',
      'hunter2',
      'abc.def',
      'MIIEv',
      's3cret',
      '81.2.69.160',
      '2a00:1450',
    ]) {
      expect(out, isNot(contains(secret)), reason: secret);
    }
    expect(out, contains('10.8.0.6'));
    expect(out, contains('10.100.0.1'));
    expect(out, contains('fd5b:8b:0:100::2'));
  });

  test('ring keeps the newest lines with timestamps', () {
    final ring = LogRing(capacity: 3);
    for (var i = 0; i < 5; i++) {
      ring.add('line $i', at: DateTime.utc(2026, 1, 1, 0, 0, i));
    }
    expect(ring.lines, hasLength(3));
    expect(ring.lines.first, endsWith('line 2'));
    expect(ring.lines.last, startsWith('2026-01-01T00:00:04'));
  });
}
