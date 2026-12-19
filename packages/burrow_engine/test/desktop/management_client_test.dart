import 'package:flutter_test/flutter_test.dart';
import 'package:burrow_engine/src/desktop/management_client.dart';

import 'fakes.dart';

void main() {
  group('parseManagementLine', () {
    test('STATE with tunnel ip', () {
      final e = parseManagementLine(
        '>STATE:1700000005,CONNECTED,SUCCESS,10.8.0.6,198.51.100.1,1194,,,fd00::6\r',
      );
      expect(e, isA<StateEvent>());
      final s = e as StateEvent;
      expect(s.timestamp, 1700000005);
      expect(s.name, 'CONNECTED');
      expect(s.description, 'SUCCESS');
      expect(s.localIp, '10.8.0.6');
      expect(s.remoteIp, '198.51.100.1');
      expect(s.localIpv6, 'fd00::6');
    });

    test('all documented state names parse', () {
      for (final n in [
        'CONNECTING',
        'WAIT',
        'AUTH',
        'GET_CONFIG',
        'ASSIGN_IP',
        'ADD_ROUTES',
        'CONNECTED',
        'RECONNECTING',
        'EXITING',
        'RESOLVE',
        'TCP_CONNECT',
      ]) {
        final e = parseManagementLine('>STATE:1,$n,,,,,,') as StateEvent;
        expect(e.name, n);
      }
    });

    test('short STATE line does not throw', () {
      final e = parseManagementLine('>STATE:1,WAIT') as StateEvent;
      expect(e.name, 'WAIT');
      expect(e.localIp, '');
    });

    test('BYTECOUNT', () {
      final e = parseManagementLine('>BYTECOUNT:123456,7890') as ByteCountEvent;
      expect(e.bytesIn, 123456);
      expect(e.bytesOut, 7890);
    });

    test('malformed BYTECOUNT is ignored', () {
      expect(parseManagementLine('>BYTECOUNT:abc'), isA<OtherEvent>());
    });

    test('PASSWORD need auth', () {
      expect(
        parseManagementLine(">PASSWORD:Need 'Auth' username/password"),
        isA<NeedAuthEvent>(),
      );
      expect(
        parseManagementLine(
          ">PASSWORD:Need 'Auth' username/password SC:1,Enter PIN",
        ),
        isA<NeedAuthEvent>(),
      );
    });

    test('PASSWORD verification failed', () {
      final e = parseManagementLine(">PASSWORD:Verification Failed: 'Auth'");
      expect(e, isA<AuthFailedEvent>());
      expect(
        parseManagementLine(
          ">PASSWORD:Verification Failed: 'Auth' ['account expired']",
        ),
        isA<AuthFailedEvent>(),
      );
    });

    test('PASSWORD need other secret', () {
      final e = parseManagementLine(
        ">PASSWORD:Need 'Private Key' password",
      ) as NeedOtherPasswordEvent;
      expect(e.what, 'Private Key');
      expect(
        parseManagementLine(">PASSWORD:Need 'HTTP Proxy' username/password"),
        isA<NeedOtherPasswordEvent>(),
      );
    });

    test('auth token is not an auth prompt', () {
      expect(
        parseManagementLine('>PASSWORD:Auth-Token:abcdef'),
        isA<OtherEvent>(),
      );
    });

    test('HOLD, FATAL, LOG, INFO', () {
      expect(
        parseManagementLine('>HOLD:Waiting for hold release:0'),
        isA<HoldEvent>(),
      );
      expect(
        (parseManagementLine(
          '>FATAL:Cannot open TUN/TAP dev',
        ) as FatalEvent).message,
        'Cannot open TUN/TAP dev',
      );
      final log =
          parseManagementLine('>LOG:1700000000,W,RESOLVE: x, y, z') as LogEvent;
      expect(log.flags, 'W');
      expect(log.message, 'RESOLVE: x, y, z');
      expect(
        parseManagementLine('>INFO:OpenVPN Management'),
        isA<OtherEvent>(),
      );
    });

    test('replies and prompt', () {
      expect(parseManagementLine('SUCCESS: ok'), isA<ReplyLine>());
      expect(parseManagementLine('END'), isA<ReplyLine>());
      expect(
        parseManagementLine('ENTER PASSWORD:'),
        isA<PasswordPromptEvent>(),
      );
    });
  });

  group('quoteManagementArg', () {
    test('escapes quotes and backslashes', () {
      expect(quoteManagementArg('plain'), '"plain"');
      expect(quoteManagementArg(r'a"b\c'), r'"a\"b\\c"');
      expect(quoteManagementArg(r'C:\Users\x'), r'"C:\\Users\\x"');
    });

    test('rejects newlines (command injection)', () {
      expect(
        () => quoteManagementArg('pw\nsignal SIGTERM'),
        throwsArgumentError,
      );
      expect(() => quoteManagementArg('pw\r'), throwsArgumentError);
    });
  });

  group('ManagementClient', () {
    late FakeTransport t;
    late ManagementClient c;

    setUp(() {
      t = FakeTransport();
      c = ManagementClient(t, managementPassword: 's3cret');
    });

    test('answers password prompt without trailing newline', () async {
      t.serverSend('ENTER PASS');
      t.serverSend('WORD:');
      await pumpEventQueue();
      expect(t.lines, ['s3cret']);
      t.serverSend('SUCCESS: password is correct\n');
      await c.ready;
    });

    test('ready fails on wrong management password', () async {
      t.serverSend('ENTER PASSWORD:');
      await pumpEventQueue();
      t.serverSend('ERROR: bad password\n');
      await expectLater(c.ready, throwsA(isA<ManagementCommandException>()));
    });

    test('events split across chunks and replies matched in order', () async {
      t.serverSend('ENTER PASSWORD:');
      await pumpEventQueue();
      t.serverSend('SUCCESS: password is correct\n');
      await c.ready;

      final events = <ManagementEvent>[];
      c.events.listen(events.add);

      final r1 = c.command('state on');
      final r2 = c.command('bytecount 1');
      t.serverSend('>STATE:1,CONNE');
      t.serverSend('CTING,,,,,,\r\nSUCCESS: real-time state ');
      t.serverSend('notification set to ON\n>BYTECOUNT:1,2\nERROR: bad\n');
      expect(await r1, ['SUCCESS: real-time state notification set to ON']);
      await expectLater(r2, throwsA(isA<ManagementCommandException>()));
      await pumpEventQueue();
      expect(events.whereType<StateEvent>().single.name, 'CONNECTING');
      expect(events.whereType<ByteCountEvent>().single.bytesOut, 2);
    });

    test(
      'multi-line reply up to END, with interleaved notifications',
      () async {
        t.serverSend('ENTER PASSWORD:');
        await pumpEventQueue();
        t.serverSend('SUCCESS: password is correct\n');
        await c.ready;
        final events = <ManagementEvent>[];
        c.events.listen(events.add);
        final r = c.command('state');
        t.serverSend('1,CONNECTED,SUCCESS,10.8.0.6,1.2.3.4,1194,,\n');
        t.serverSend('>BYTECOUNT:5,6\n');
        t.serverSend('END\n');
        expect(await r, ['1,CONNECTED,SUCCESS,10.8.0.6,1.2.3.4,1194,,']);
        expect(events.single, isA<ByteCountEvent>());
      },
    );

    test('no password configured: first > line marks ready', () async {
      t.serverSend('>INFO:OpenVPN Management Interface Version 5\n');
      await c.ready;
    });

    test('pending commands fail when the socket closes', () async {
      t.serverSend('>INFO:x\n');
      await c.ready;
      final r = c.command('hold release');
      await t.serverClose();
      await expectLater(r, throwsA(isA<ManagementCommandException>()));
      await c.done;
      expect(c.isClosed, isTrue);
      await expectLater(
        c.command('state on'),
        throwsA(isA<ManagementCommandException>()),
      );
    });

    test('command timeout', () async {
      t.serverSend('>INFO:x\n');
      await c.ready;
      await expectLater(
        c.command('hold release', timeout: const Duration(milliseconds: 20)),
        throwsA(isA<ManagementCommandException>()),
      );
    });

    test('rejects multi-line commands', () {
      expect(() => c.command('a\nb'), throwsArgumentError);
    });

    test('isMultiLineCommand', () {
      expect(ManagementClient.isMultiLineCommand('state'), isTrue);
      expect(ManagementClient.isMultiLineCommand('state on'), isFalse);
      expect(ManagementClient.isMultiLineCommand('state on all'), isTrue);
      expect(ManagementClient.isMultiLineCommand('status 3'), isTrue);
      expect(ManagementClient.isMultiLineCommand('log on'), isFalse);
      expect(ManagementClient.isMultiLineCommand('hold release'), isFalse);
      expect(ManagementClient.isMultiLineCommand('version'), isTrue);
    });
  });
}
