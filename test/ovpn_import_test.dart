import 'dart:convert';
import 'dart:typed_data';

import 'package:burrow/profiles/import_result.dart';
import 'package:burrow/profiles/ovpn_import.dart';
import 'package:burrow/profiles/profile.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

const dir = r'C:\profiles';

ImportResult run(String text, [Map<String, String> files = const {}]) =>
    importOvpn(
      text,
      fileName: 'Office VPN.ovpn',
      sourceDir: dir,
      readFile: (path) {
        for (final e in files.entries) {
          if (p.equals(p.join(dir, e.key), path)) {
            return Uint8List.fromList(utf8.encode(e.value));
          }
        }
        return null;
      },
    );

void main() {
  test('inlines referenced files and keeps the direction of tls-auth', () {
    final r = run(
      'client\ndev tun\nproto udp\nremote vpn.example.com 1194\n'
      'ca ca.crt\ncert "my cert.crt"\nkey keys\\client.key\ntls-auth ta.key 1\n',
      {
        'ca.crt':
            '-----BEGIN CERTIFICATE-----\nCA\n-----END CERTIFICATE-----\n',
        'my cert.crt': 'CERT',
        r'keys\client.key': 'KEY',
        'ta.key': 'TA',
      },
    );
    expect(r.type, ProfileType.openvpn);
    expect(r.suggestedName, 'Office VPN');
    expect(
      r.config,
      contains(
        '<ca>\n-----BEGIN CERTIFICATE-----\nCA\n-----END CERTIFICATE-----\n</ca>',
      ),
    );
    expect(r.config, contains('<cert>\nCERT\n</cert>'));
    expect(r.config, contains('<key>\nKEY\n</key>'));
    expect(r.config, contains('<tls-auth>\nTA\n</tls-auth>\nkey-direction 1'));
    expect(r.config, isNot(contains('ca.crt')));
    expect(r.needsCredentials, isFalse);
    expect(r.endpoints.single.toString(), 'vpn.example.com:1194/UDP');
  });

  test('missing referenced files are an error that names them', () {
    expect(
      () => run('client\nremote a 1194\nca ca.crt\nkey client.key\n', {
        'ca.crt': 'x',
      }),
      throwsA(
        isA<ImportException>().having((e) => e.missingFiles, 'missing', [
          'client.key',
        ]),
      ),
    );
  });

  test('reads credentials files and Access Server hints', () {
    final r = run(
      '# OVPN_ACCESS_SERVER_FRIENDLY_NAME=Acme HQ\nclient\nremote a 443 tcp\nauth-user-pass login.txt\n'
      'static-challenge "Enter your OTP" 1\n',
      {'login.txt': 'alice\ns3cret\n'},
    );
    expect(r.suggestedName, 'Acme HQ');
    expect(r.needsCredentials, isTrue);
    expect(r.username, 'alice');
    expect(r.password, 's3cret');
    expect(r.staticChallenge?.text, 'Enter your OTP');
    expect(r.staticChallenge?.echo, isTrue);
    expect(r.config, contains('\nauth-user-pass\n'));
    expect(r.config, isNot(contains('login.txt')));
    expect(r.endpoints.single.protocol, 'tcp');
  });

  test(
    'remotes take defaults from proto and port, including <connection> blocks',
    () {
      final r = run(
        'client\nproto tcp-client\nport 443\nremote a\nremote b 1195 udp\n'
        '<connection>\nremote c 1196\n</connection>\n',
      );
      expect(r.endpoints.map((e) => e.toString()), [
        'a:443/TCP',
        'b:1195/UDP',
        'c:1196/TCP',
      ]);
    },
  );

  test('inline blocks are untouched and encrypted keys detected', () {
    final r = run(
      'client\nremote a 1194\n<key>\n-----BEGIN ENCRYPTED PRIVATE KEY-----\nup evil\n-----END ENCRYPTED PRIVATE KEY-----\n</key>\n',
    );
    expect(r.keyEncrypted, isTrue);
    expect(r.config, contains('up evil'));
    expect(r.warnings.where((w) => w.contains('Ignored')), isEmpty);
  });

  test('reports scripts and legacy options', () {
    final r = run(
      'client\nremote a 1194\nscript-security 2\nup /etc/up.sh\ncomp-lzo\n',
    );
    expect(r.warnings.join('\n'), contains('Ignored for your safety: scripts'));
    expect(r.warnings.join('\n'), contains('TAP adapter'));
  });

  test('pkcs12 becomes base64 and implies a passphrase', () {
    final r = run('client\nremote a 1194\npkcs12 bundle.p12\n', {
      'bundle.p12': 'BIN',
    });
    expect(
      r.config,
      contains('<pkcs12>\n${base64.encode(utf8.encode('BIN'))}\n</pkcs12>'),
    );
    expect(r.keyEncrypted, isTrue);
  });

  test('askpass file supplies the key passphrase', () {
    final r = run('client\nremote a 1194\naskpass pass.txt\n', {
      'pass.txt': 'hunter2\n',
    });
    expect(r.keyEncrypted, isTrue);
    expect(r.keyPassword, 'hunter2');
    expect(r.config, isNot(contains('askpass')));
  });

  test('no remote is an error', () {
    expect(() => run('client\ndev tun\n'), throwsA(isA<ImportException>()));
  });

  test('unterminated block is an error', () {
    expect(
      () => run('client\nremote a 1194\n<ca>\nxx\n'),
      throwsA(isA<ImportException>()),
    );
  });

  test('splitOvpnLine handles quotes and escapes', () {
    expect(splitOvpnLine(r'ca "C:\\My Files\\ca.crt"'), [
      'ca',
      r'C:\My Files\ca.crt',
    ]);
    expect(splitOvpnLine('remote  a   1194 '), ['remote', 'a', '1194']);
    expect(splitOvpnLine(r'ca C:\vpn\ca.crt'), ['ca', r'C:\vpn\ca.crt']);
    expect(splitOvpnLine('setenv FRIENDLY_NAME "Home VPN"'), [
      'setenv',
      'FRIENDLY_NAME',
      'Home VPN',
    ]);
  });
}
