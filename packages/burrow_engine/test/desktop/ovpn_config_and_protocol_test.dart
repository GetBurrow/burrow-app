import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:burrow_engine/src/desktop/interactive_service_protocol.dart';
import 'package:burrow_engine/src/desktop/ovpn_config.dart';

const base = '''
client
dev tun
proto udp
remote nl1.example.com 1194
auth-user-pass /etc/creds.txt
up /tmp/evil.sh
--script-security 2
  plugin /tmp/x.so
log /etc/passwd
management 0.0.0.0 7505
remote-cert-tls server
<ca>
-----BEGIN CERTIFICATE-----
up this-is-cert-data-not-a-directive
-----END CERTIFICATE-----
</ca>
verb 3
''';

void main() {
  group('buildSessionConfig', () {
    SessionConfig build({
      DesktopPlatform platform = DesktopPlatform.linux,
      bool killSwitch = false,
      String config = base,
    }) => buildSessionConfig(
      config,
      platform: platform,
      managementPort: 51234,
      managementPasswordFile: '/run/user/1000/burrow/mgmt.pw',
      killSwitch: killSwitch,
    );

    test('strips dangerous and conflicting directives', () {
      final c = build();
      expect(
        c.removed,
        containsAll([
          'auth-user-pass',
          'up',
          'script-security',
          'plugin',
          'log',
          'management',
        ]),
      );
      expect(c.text, isNot(contains('/tmp/evil.sh')));
      expect(c.text, isNot(contains('x.so')));
      expect(c.text, isNot(contains('/etc/creds.txt')));
      expect(c.text, isNot(contains('0.0.0.0 7505')));
    });

    test('keeps inline blocks verbatim', () {
      final c = build();
      expect(c.text, contains('up this-is-cert-data-not-a-directive'));
      expect(c.text, contains('remote nl1.example.com 1194'));
      expect(c.text, contains('remote-cert-tls server'));
    });

    test('appends management directives and bare auth-user-pass', () {
      final lines = build().text.split('\n');
      expect(
        lines,
        contains('management 127.0.0.1 51234 "/run/user/1000/burrow/mgmt.pw"'),
      );
      expect(lines, contains('management-query-passwords'));
      expect(lines, contains('management-hold'));
      expect(lines, contains('auth-user-pass'));
      expect(lines, contains('auth-retry none'));
      expect(lines.where((l) => l.startsWith('dev ')), ['dev tun']);
    });

    test('adds dev tun when missing', () {
      final c = build(config: 'client\nremote a 1194\n');
      expect(c.text, contains('dev tun'));
    });

    test('windows adds block-outside-dns; linux does not', () {
      expect(
        build(platform: DesktopPlatform.windows).text,
        contains('block-outside-dns'),
      );
      expect(build().text, isNot(contains('block-outside-dns')));
    });

    test('kill switch adds persist-tun', () {
      expect(build(killSwitch: true).text, contains('persist-tun'));
      expect(build().text, isNot(contains('persist-tun')));
    });

    test('windows paths are escaped', () {
      final c = buildSessionConfig(
        'client\n',
        platform: DesktopPlatform.windows,
        managementPort: 1,
        managementPasswordFile:
            r'C:\Users\a b\AppData\Local\Burrow\run\mgmt.pw',
        killSwitch: false,
      );
      expect(
        c.text,
        contains(r'"C:\\Users\\a b\\AppData\\Local\\Burrow\\run\\mgmt.pw"'),
      );
    });

    test('CRLF input and comments', () {
      final c = build(config: 'client\r\n# up /x\r\nup /x\r\nremote a\r\n');
      expect(c.text, isNot(contains('\r')));
      expect(c.text, contains('# up /x'));
      expect(c.removed, ['up']);
    });

    test('unterminated inline block is rejected', () {
      expect(() => build(config: 'client\n<ca>\nabc\n'), throwsFormatException);
    });
  });

  group('interactive service protocol', () {
    test('startup message is UTF-16LE with NUL separators', () {
      final b = encodeStartupMessage(
        workDir: r'C:\w',
        options: '--config x',
        stdinData: '',
      );
      // "C:\w\0--config x\0\0" = 4 + 1 + 10 + 1 + 1 = 17 units
      expect(b.length, 34);
      expect(b.sublist(0, 4), [0x43, 0, 0x3a, 0]);
      expect(b.sublist(8, 10), [0, 0]);
      expect(b.sublist(32, 34), [0, 0]);
      expect(decodeUtf16le(b), 'C:\\w\u0000--config x');
    });

    test('non-ASCII paths round trip', () {
      final b = encodeStartupMessage(workDir: r'C:\Users\Zoë', options: 'ü');
      expect(decodeUtf16le(b).split('\u0000').take(2), [r'C:\Users\Zoë', 'ü']);
    });

    Uint8List utf16(String s) => Uint8List.fromList([
      for (final u in s.codeUnits) ...[u & 0xff, u >> 8],
    ]);

    test('success reply with pid', () {
      final r = parseServiceReply(
        decodeUtf16le(utf16('0x00000000\n0x00001a2b\nProcess ID')),
      );
      expect(r.ok, isTrue);
      expect(r.pid, 0x1a2b);
    });

    test('error reply', () {
      final r = parseServiceReply(
        '0x20000001\nStartup data validation\nYou have specified a config '
        'file location (x relative to y) that requires admin approval.',
      );
      expect(r.ok, isFalse);
      expect(r.error, InteractiveServiceError.startupData);
      expect(r.needsAdminApproval, isTrue);
    });

    test('openvpn exit report', () {
      final r = parseServiceReply(
        '0x20000000\nOpenVPN exited with error: exit code = 1\n',
      );
      expect(r.error, InteractiveServiceError.openvpnStartup);
      expect(r.detail, contains('exit code = 1'));
    });

    test('garbage reply', () {
      final r = parseServiceReply('hello');
      expect(r.ok, isFalse);
      expect(r.message, 'hello');
    });

    test('quoteWindowsArg', () {
      expect(quoteWindowsArg(r'C:\a\b.ovpn'), r'C:\a\b.ovpn');
      expect(quoteWindowsArg(r'C:\a b\c.ovpn'), r'"C:\a b\c.ovpn"');
      expect(quoteWindowsArg(r'C:\a b\'), r'"C:\a b\\"');
      expect(quoteWindowsArg('a"b'), r'"a\"b"');
      expect(quoteWindowsArg(''), '""');
    });
  });

  group('credentials', () {
    String build(String config) => buildSessionConfig(
      config,
      platform: DesktopPlatform.windows,
      managementPort: 1,
      managementPasswordFile: r'C:\x\mgmt.pw',
      killSwitch: false,
    ).text;

    test('certificate-only profiles get no auth-user-pass', () {
      final text = build('client\ndev tun\nremote vpn.example.com 1194\n');
      expect(text, isNot(contains('auth-user-pass')));
      expect(text, isNot(contains('auth-retry')));
    });

    test('profiles with auth-user-pass keep a bare one', () {
      final text = build('client\nauth-user-pass creds.txt\n');
      expect(text, contains('\nauth-user-pass\n'));
      expect(text, isNot(contains('creds.txt')));
      expect(text, contains('auth-retry none'));
    });

    test('windows-driver is owned by the engine', () {
      expect(
        build('client\nwindows-driver wintun\n'),
        isNot(contains('wintun')),
      );
    });
  });

  group('windowsDriverFor', () {
    test('modern tun profiles run on ovpn-dco', () {
      expect(
        windowsDriverFor('client\ndev tun\nremote a 1194\n'),
        WindowsDriver.dco,
      );
      expect(
        windowsDriverFor('client\ncipher AES-256-CBC\nremote a 1194\n'),
        WindowsDriver.dco,
      );
      expect(
        windowsDriverFor('data-ciphers AES-256-GCM:AES-128-CBC\n'),
        WindowsDriver.dco,
      );
      expect(
        windowsDriverFor('<tls-auth>\ncomp-lzo\n</tls-auth>\n'),
        WindowsDriver.dco,
        reason: 'inline block contents are not directives',
      );
    });

    test('legacy profiles need tap-windows6', () {
      for (final c in [
        'comp-lzo\n',
        'comp-lzo no\n',
        'compress lz4-v2\n',
        'fragment 1300\n',
        'dev tap\n',
        'dev tap0\n',
        'dev-type tap\n',
        'disable-dco\n',
        'secret static.key\n',
        '<secret>\nxx\n</secret>\n',
        'data-ciphers AES-256-CBC:BF-CBC\n',
        'data-ciphers-fallback BF-CBC\n',
        'cipher none\n',
      ]) {
        expect(windowsDriverFor('client\n$c'), WindowsDriver.tap, reason: c);
      }
    });
  });
}
