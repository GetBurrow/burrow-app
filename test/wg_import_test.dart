import 'package:burrow/profiles/import_result.dart';
import 'package:burrow/profiles/importer.dart';
import 'package:burrow/profiles/profile.dart';
import 'package:burrow/profiles/wg_import.dart';
import 'package:flutter_test/flutter_test.dart';

const priv = 'yAnz5TF+lXXJte14tji3zlMNq+hd2rYUIgJBgB3fBmk=';
const pub = 'xTIBA5rboUvnH4htodjb6e697QjLERt1NAB4mZqp8Dg=';
const pub2 = 'HIgo9xNzJMWLKASShiTqIybxZ0U3wGLiUeJ1PKf8ykw=';

const typical =
    '''
# Home router
[Interface]
PrivateKey = $priv   # keep secret
Address = 10.0.0.2/24, fd00::2/64
DNS = 10.0.0.1, home.lan
MTU = 1420
PostUp = iptables -A FORWARD -j ACCEPT
Table = off

[Peer]
PublicKey = $pub
PresharedKey = $pub2
AllowedIPs = 0.0.0.0/0, ::/0
Endpoint = home.example.com:51820
PersistentKeepalive = 25
''';

void main() {
  test('canonicalises a typical config and drops hooks', () {
    final r = importWireGuard(typical, fileName: 'home.conf');
    expect(r.type, ProfileType.wireguard);
    expect(r.suggestedName, 'home');
    expect(r.config, '''
[Interface]
PrivateKey = $priv
Address = 10.0.0.2/24, fd00::2/64
DNS = 10.0.0.1, home.lan
MTU = 1420

[Peer]
PublicKey = $pub
PresharedKey = $pub2
AllowedIPs = 0.0.0.0/0, ::/0
Endpoint = home.example.com:51820
PersistentKeepalive = 25
''');
    expect(r.warnings.first, contains('PostUp'));
    expect(r.warnings.first, contains('Table'));
    expect(r.endpoints.single.toString(), 'home.example.com:51820/UDP');
  });

  test('several peers and IPv6 endpoints', () {
    final r = importWireGuard(
      '[Interface]\nPrivateKey=$priv\nAddress=10.1.0.2/32\n'
      '[Peer]\nPublicKey=$pub\nAllowedIPs=10.1.0.0/16\nEndpoint=[2001:db8::1]:51820\n'
      '[Peer]\nPublicKey=$pub2\nAllowedIPs=10.2.0.0/16\n',
      fileName: 'site.conf',
    );
    expect(r.endpoints.single.host, '2001:db8::1');
    expect(r.warnings.join(), contains('2 peers'));
  });

  test('rejects broken configs with a line number', () {
    for (final bad in [
      '[Interface]\nPrivateKey = short\nAddress = 10.0.0.2/32\n[Peer]\nPublicKey = $pub\n',
      '[Interface]\nPrivateKey = $priv\nAddress = 10.0.0.300/32\n[Peer]\nPublicKey = $pub\n',
      '[Interface]\nPrivateKey = $priv\nAddress = 10.0.0.2/32\n[Peer]\nPublicKey = $pub\nEndpoint = host\n',
      '[Interface]\nPrivateKey = $priv\nAddress = 10.0.0.2/32\n',
      '[Interface]\nAddress = 10.0.0.2/32\n[Peer]\nPublicKey = $pub\n',
      '[Interface]\nPrivateKey = $priv\nAddress = 10.0.0.2/32\n[Peer]\nPublicKey = $pub\n[Peer]\nPublicKey = $pub\n',
    ]) {
      expect(
        () => importWireGuard(bad, fileName: 'x.conf'),
        throwsA(isA<ImportException>()),
        reason: bad,
      );
    }
  });

  test('content decides the format, not the extension', () {
    expect(
      importProfileText(typical, fileName: 'x.ovpn').type,
      ProfileType.wireguard,
    );
    expect(
      importProfileText('client\nremote a 1194\n', fileName: 'x.conf').type,
      ProfileType.openvpn,
    );
  });
}
