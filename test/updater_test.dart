import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:burrow/update/updater.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

/// Minimal HttpClientResponse for the updater (status, length, body stream).
class _Res extends Stream<List<int>> implements HttpClientResponse {
  _Res(this.statusCode, List<int> body) : _body = body;
  @override
  final int statusCode;
  final List<int> _body;

  @override
  int get contentLength => _body.length;

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int>)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) =>
      Stream.fromIterable([
        _body.sublist(0, _body.length ~/ 2),
        _body.sublist(_body.length ~/ 2),
      ]).listen(
        onData,
        onError: onError,
        onDone: onDone,
        cancelOnError: cancelOnError,
      );

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

Map<String, Object?> release({
  String exe = 'Burrow-Setup-1.2.0-7-UNSIGNED.exe',
  bool draft = false,
  bool withSum = true,
}) => {
  'draft': draft,
  'prerelease': false,
  'html_url': 'https://github.com/GetBurrow/burrow-app/releases/tag/v1.2.0',
  'body': 'Notes',
  'assets': [
    {'name': exe, 'browser_download_url': 'https://dl/$exe'},
    if (withSum)
      {'name': '$exe.sha256', 'browser_download_url': 'https://dl/$exe.sha256'},
  ],
};

void main() {
  group('AppVersion', () {
    test('parses and orders by version then build', () {
      final a = AppVersion.tryParse('1.0.0', 1)!;
      expect(a, const AppVersion(1, 0, 0, 1));
      expect(AppVersion.tryParse('1.0.0+2')! > a, isTrue);
      expect(
        AppVersion.tryParse('v1.0.1-1')! > AppVersion.tryParse('1.0.0+9')!,
        isTrue,
      );
      expect(
        AppVersion.tryParse('1.10.0')! > AppVersion.tryParse('1.9.9')!,
        isTrue,
      );
      expect(AppVersion.tryParse('dev'), isNull);
      expect(
        const AppVersion(1, 2, 3, 4).label(withBuild: true),
        '1.2.3 (build 4)',
      );
    });
  });

  group('parseRelease', () {
    test('finds the installer, its version and checksum', () {
      final r = parseRelease(release())!;
      expect(r.version, const AppVersion(1, 2, 0, 7));
      expect(r.installerUrl, 'https://dl/Burrow-Setup-1.2.0-7-UNSIGNED.exe');
      expect(r.sha256Url, endsWith('.exe.sha256'));
    });
    test('signed installer name works too', () {
      expect(
        parseRelease(release(exe: 'Burrow-Setup-2.0.0-9.exe'))!.version,
        const AppVersion(2, 0, 0, 9),
      );
    });
    test('ignores drafts, releases without checksum and other files', () {
      expect(parseRelease(release(draft: true)), isNull);
      expect(parseRelease(release(withSum: false)), isNull);
      expect(parseRelease(release(exe: 'Something-else.exe')), isNull);
    });
    test('sha256 file parsing', () {
      final h = 'A' * 64;
      expect(parseSha256File('$h  Burrow-Setup.exe\n'), 'a' * 64);
      expect(parseSha256File('nope'), isNull);
    });
  });

  group('Updater', () {
    late Directory tmp;
    setUp(
      () async => tmp = await Directory.systemTemp.createTemp('burrow_upd'),
    );
    tearDown(() async {
      try {
        await tmp.delete(recursive: true);
      } on FileSystemException {
        // ignore
      }
    });

    Updater make({
      required String installer,
      String? sum,
      AppVersion current = const AppVersion(1, 0, 0, 1),
      Map<String, Object?>? latest,
      int apiStatus = 200,
      List<List<Object>>? launched,
      List<String>? events,
    }) {
      final bytes = utf8.encode(installer);
      final digest = sum ?? sha256.convert(bytes).toString();
      return Updater(
        current: current,
        downloadDir: tmp,
        fetch: (uri) async {
          final u = uri.toString();
          if (u == releasesApi) {
            return _Res(
              apiStatus,
              utf8.encode(jsonEncode(latest ?? release())),
            );
          }
          if (u.endsWith('.sha256')) {
            return _Res(200, utf8.encode('$digest  x.exe\n'));
          }
          return _Res(200, bytes);
        },
        beforeInstall: () async => events?.add('disconnect'),
        launch: (exe, args) async {
          events?.add('launch');
          launched?.add([exe, args]);
        },
        quit: () async => events?.add('quit'),
      );
    }

    test('offers a newer release', () async {
      final u = make(installer: 'x');
      await u.check();
      expect(u.state, UpdateState.available);
      expect(u.release!.version.label(), '1.2.0');
    });

    test('same or older release is up to date', () async {
      final u = make(installer: 'x', current: const AppVersion(1, 2, 0, 7));
      await u.check();
      expect(u.state, UpdateState.upToDate);
      expect(u.release, isNull);
    });

    test('no releases yet (404) is up to date', () async {
      final u = make(installer: 'x', apiStatus: 404);
      await u.check();
      expect(u.state, UpdateState.upToDate);
    });

    test('background check failure stays quiet, manual one reports', () async {
      final u = make(installer: 'x', apiStatus: 500);
      await u.check();
      expect(u.state, UpdateState.idle);
      await u.check(userAsked: true);
      expect(u.state, UpdateState.failed);
      expect(u.error, contains('500'));
    });

    test('development builds never check', () async {
      final u = Updater(
        current: null,
        downloadDir: tmp,
        fetch: (_) => throw StateError('no'),
      );
      await u.check(userAsked: true);
      expect(u.enabled, isFalse);
      expect(u.state, UpdateState.idle);
    });

    test(
      'install verifies, disconnects, runs the installer silently, quits',
      () async {
        final launched = <List<Object>>[];
        final events = <String>[];
        final u = make(
          installer: 'INSTALLER BYTES',
          launched: launched,
          events: events,
        );
        await u.check();
        await u.install();
        expect(events, ['disconnect', 'launch', 'quit']);
        final exe = launched.single[0] as String;
        expect(File(exe).readAsStringSync(), 'INSTALLER BYTES');
        expect(launched.single[1], containsAll(['/SILENT', '/RELAUNCH=1']));
        expect(u.state, UpdateState.installing);
      },
    );

    test('checksum mismatch refuses to run anything', () async {
      final events = <String>[];
      final u = make(installer: 'tampered', sum: 'b' * 64, events: events);
      await u.check();
      await u.install();
      expect(events, isEmpty);
      expect(u.state, UpdateState.failed);
      expect(u.error, contains('checksum'));
      expect(tmp.listSync().whereType<File>(), isEmpty);
    });
  });
}
