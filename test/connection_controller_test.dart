import 'dart:convert';
import 'dart:io';

import 'package:burrow/connection/connection_controller.dart';
import 'package:burrow/platform/dpapi.dart';
import 'package:burrow/profiles/import_result.dart';
import 'package:burrow/profiles/profile.dart';
import 'package:burrow/profiles/profile_store.dart';
import 'package:burrow/settings.dart';
import 'package:burrow_engine/burrow_engine.dart';
import 'package:flutter_test/flutter_test.dart';

class FakePrompter implements Prompter {
  final credentials = <CredentialAnswer?>[];
  final challenges = <String?>[];
  final keys = <SecretAnswer?>[];
  final asked = <String>[];

  @override
  Future<CredentialAnswer?> askCredentials(
    Profile profile, {
    String? username,
    bool passwordSaved = false,
    String? error,
  }) async {
    asked.add('credentials${error == null ? '' : ' (error)'}');
    return credentials.removeAt(0);
  }

  @override
  Future<String?> askChallenge(
    Profile profile,
    String text, {
    required bool echo,
  }) async {
    asked.add('challenge: $text');
    return challenges.removeAt(0);
  }

  @override
  Future<SecretAnswer?> askKeyPassword(Profile profile, {String? error}) async {
    asked.add('key');
    return keys.removeAt(0);
  }
}

ImportResult result({
  bool creds = true,
  StaticChallenge? challenge,
  bool key = false,
}) => ImportResult(
  type: ProfileType.openvpn,
  suggestedName: 'Work',
  config: 'client\nremote a 1194\n${creds ? 'auth-user-pass\n' : ''}',
  endpoints: const [Endpoint('a', 1194, 'udp')],
  needsCredentials: creds,
  staticChallenge: challenge,
  keyEncrypted: key,
);

Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 30));

void main() {
  late Directory tmp;
  late ProfileStore store;
  late FakeVpnEngine engine;
  late ConnectionController c;
  late FakePrompter prompter;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('burrow_test');
    store = ProfileStore(tmp, codec: const PlainCodec());
    engine = FakeVpnEngine(connectDelay: const Duration(milliseconds: 5));
    c = ConnectionController(engine, store, Settings(tmp));
    prompter = FakePrompter();
    c.prompter = prompter;
    await c.init();
  });

  tearDown(() async {
    await engine.disconnect();
    await tmp.delete(recursive: true);
  });

  test('asks for credentials once and saves them when asked to', () async {
    final p = await store.add(result(), name: 'Work');
    prompter.credentials.add(
      const CredentialAnswer(username: 'alice', password: 'pw', save: true),
    );
    await c.connect(p);
    await settle();
    expect(c.state, VpnState.connected);
    expect(engine.requests.last.username, 'alice');
    expect(engine.requests.last.password, 'pw');
    expect(store.secretsFor(p.id).password, 'pw');
    expect(store.byId(p.id)!.username, 'alice');

    await c.disconnect();
    await settle();
    await c.connect(store.byId(p.id)!);
    expect(prompter.asked, ['credentials'], reason: 'saved password is reused');
  });

  test('cancelling the prompt does not connect', () async {
    final p = await store.add(result(), name: 'Work');
    prompter.credentials.add(null);
    await c.connect(p);
    expect(engine.requests, isEmpty);
    expect(c.activeId, isNull);
  });

  test('static challenge is encoded as SCRV1', () async {
    final p = await store.add(
      result(challenge: const StaticChallenge('OTP', echo: true)),
      name: 'Work',
    );
    prompter.credentials.add(
      const CredentialAnswer(
        username: 'u',
        password: 'pw',
        challengeResponse: '123456',
      ),
    );
    await c.connect(p);
    expect(
      engine.requests.last.password,
      'SCRV1:${base64.encode(utf8.encode('pw'))}:${base64.encode(utf8.encode('123456'))}',
    );
  });

  test('dynamic challenge reconnects with the CRV1 response', () async {
    final p = await store.add(result(), name: 'Work');
    prompter.credentials.add(
      const CredentialAnswer(username: 'alice', password: 'pw'),
    );
    prompter.challenges.add('987654');
    engine.failNextWith = VpnErrorCode.challenge;
    await c.connect(p);
    // FakeVpnEngine reports the code without a message; feed the CRV1 text.
    engine.simulateStatus(
      EngineStatus(
        state: VpnState.error,
        serverId: p.id,
        errorCode: VpnErrorCode.challenge,
        errorMessage:
            'CRV1:R,E:abc123:${base64.encode(utf8.encode('alice'))}:Enter PIN',
      ),
    );
    await settle();
    expect(prompter.asked.last, 'challenge: Enter PIN');
    expect(engine.requests.last.username, 'alice');
    expect(engine.requests.last.password, 'CRV1::abc123::987654');
  });

  test('rejected saved password is forgotten', () async {
    final p = await store.add(result(), name: 'Work');
    prompter.credentials.add(
      const CredentialAnswer(username: 'alice', password: 'old', save: true),
    );
    engine.failNextWith = VpnErrorCode.authFailed;
    await c.connect(p);
    await settle();
    expect(c.error, contains('rejected'));
    expect(store.secretsFor(p.id).password, isNull);
  });

  test('encrypted key asks for the passphrase', () async {
    final p = await store.add(result(creds: false, key: true), name: 'Work');
    prompter.keys.add(const SecretAnswer('open', save: true));
    await c.connect(p);
    expect(engine.requests.last.privateKeyPassword, 'open');
    expect(store.secretsFor(p.id).keyPassword, 'open');
  });

  test('certificate-only profiles connect without prompts', () async {
    final p = await store.add(result(creds: false), name: 'Work');
    await c.connect(p);
    expect(prompter.asked, isEmpty);
    expect(engine.requests.single.username, '');
  });

  test('store survives a reload and keeps names unique', () async {
    await store.add(result(), name: 'Work');
    await store.add(result(), name: 'Work');
    final again = ProfileStore(tmp, codec: const PlainCodec());
    await again.load();
    expect(again.profiles.map((p) => p.name), ['Work', 'Work (2)']);
  });

  test('DynamicChallenge.parse', () {
    final c = DynamicChallenge.parse(
      'CRV1:R:id:${base64.encode(utf8.encode('bob'))}:Code: please',
    )!;
    expect(c.username, 'bob');
    expect(c.text, 'Code: please');
    expect(c.echo, isFalse);
    expect(DynamicChallenge.parse('nope'), isNull);
  });

  test('DPAPI round trip', () {
    const codec = DpapiCodec();
    final data = utf8.encode('secret key material');
    final enc = codec.protect(data);
    expect(enc, isNot(equals(data)));
    expect(codec.unprotect(enc), data);
  }, skip: Platform.isWindows ? null : 'Windows only');

  test('unreadable store is moved aside, not overwritten', () async {
    File('${tmp.path}/profiles.dat').writeAsStringSync('not json');
    final s = ProfileStore(tmp, codec: const PlainCodec());
    await s.load();
    expect(s.loadError, isNotNull);
    expect(tmp.listSync().any((e) => e.path.contains('unreadable')), isTrue);
  });
}
