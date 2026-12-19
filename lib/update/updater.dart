/// In-app updates from the public GitHub releases of GetBurrow/burrow-app.
///
/// At launch and every 6 hours Burrow reads the latest release. When its
/// installer (`Burrow-Setup-X.Y.Z-B[-UNSIGNED].exe`) is newer than the
/// running build, the UI offers it. Installing downloads it, checks it
/// against the release's `.sha256` file, runs it as a silent in-place
/// upgrade (UAC prompt; it restarts Burrow afterwards) and quits.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

const releasesApi =
    'https://api.github.com/repos/GetBurrow/burrow-app/releases/latest';

/// X.Y.Z plus build number, compared in that order.
@immutable
class AppVersion implements Comparable<AppVersion> {
  const AppVersion(this.major, this.minor, this.patch, [this.build = 0]);

  final int major;
  final int minor;
  final int patch;
  final int build;

  /// `1.2.3`, `1.2.3+4` or `1.2.3-4`. Null for anything else (e.g. `dev`).
  static AppVersion? tryParse(String text, [int build = 0]) {
    final m = RegExp(r'^v?(\d+)\.(\d+)\.(\d+)(?:[+-](\d+))?$')
        .firstMatch(text.trim());
    if (m == null) return null;
    return AppVersion(
      int.parse(m[1]!),
      int.parse(m[2]!),
      int.parse(m[3]!),
      m[4] == null ? build : int.parse(m[4]!),
    );
  }

  @override
  int compareTo(AppVersion o) {
    for (final d in [
      major - o.major,
      minor - o.minor,
      patch - o.patch,
      build - o.build,
    ]) {
      if (d != 0) return d.sign;
    }
    return 0;
  }

  bool operator >(AppVersion o) => compareTo(o) > 0;

  @override
  bool operator ==(Object other) =>
      other is AppVersion && compareTo(other) == 0;

  @override
  int get hashCode => Object.hash(major, minor, patch, build);

  /// `1.2.3`, or `1.2.3 (build 4)` when [withBuild].
  String label({bool withBuild = false}) =>
      '$major.$minor.$patch${withBuild && build > 0 ? ' (build $build)' : ''}';

  @override
  String toString() => '$major.$minor.$patch+$build';
}

/// A release that has a Windows installer.
@immutable
class Release {
  const Release({
    required this.version,
    required this.installerUrl,
    required this.installerName,
    required this.sha256Url,
    required this.pageUrl,
    this.notes = '',
  });

  final AppVersion version;
  final String installerUrl;
  final String installerName;
  final String sha256Url;
  final String pageUrl;
  final String notes;
}

final _installerName = RegExp(
  r'^Burrow-Setup-(\d+\.\d+\.\d+)-(\d+)(-UNSIGNED)?\.exe$',
);

/// Picks the installer and its checksum out of a GitHub "latest release"
/// response. Null when the release has no usable installer.
Release? parseRelease(Map<String, Object?> json) {
  if (json['draft'] == true || json['prerelease'] == true) return null;
  final assets =
      (json['assets'] as List?)?.whereType<Map<String, Object?>>() ?? const [];
  String? url(String name) => assets
      .where((a) => a['name'] == name)
      .map((a) => a['browser_download_url'] as String?)
      .firstOrNull;
  for (final a in assets) {
    final name = a['name'] as String? ?? '';
    final m = _installerName.firstMatch(name);
    if (m == null) continue;
    final exe = a['browser_download_url'] as String?;
    final sum = url('$name.sha256');
    final version = AppVersion.tryParse('${m[1]}+${m[2]}');
    if (exe == null || sum == null || version == null) continue;
    return Release(
      version: version,
      installerUrl: exe,
      installerName: name,
      sha256Url: sum,
      pageUrl: json['html_url'] as String? ?? '',
      notes: json['body'] as String? ?? '',
    );
  }
  return null;
}

/// First hex SHA-256 in a `sha256sum`-style file.
String? parseSha256File(String text) =>
    RegExp(r'\b[0-9a-fA-F]{64}\b').firstMatch(text)?[0]?.toLowerCase();

enum UpdateState {
  idle,
  checking,
  upToDate,
  available,
  downloading,
  installing,
  failed,
}

/// Fetches a URL's body. Injectable for tests.
typedef Fetch = Future<HttpClientResponse> Function(Uri uri);

class Updater extends ChangeNotifier {
  Updater({
    required this.current,
    required this.downloadDir,
    Fetch? fetch,
    this.beforeInstall,
    Future<void> Function(String exe, List<String> args)? launch,
    Future<void> Function()? quit,
  }) : _fetch = fetch ?? _defaultFetch,
       _launch = launch ?? _defaultLaunch,
       _quit = quit ?? _defaultQuit;

  /// Null for development builds, which never update.
  final AppVersion? current;
  final Directory downloadDir;
  final Fetch _fetch;

  /// Runs just before the installer starts (e.g. to disconnect the VPN).
  final Future<void> Function()? beforeInstall;
  final Future<void> Function(String, List<String>) _launch;
  final Future<void> Function() _quit;

  UpdateState _state = UpdateState.idle;
  UpdateState get state => _state;
  Release? _release;

  /// The newer release, once [state] is [UpdateState.available] or later.
  Release? get release => _release;
  double? _progress;

  /// Download progress 0..1 while downloading (null if the size is unknown).
  double? get progress => _progress;
  String? _error;
  String? get error => _error;
  DateTime? _checkedAt;
  DateTime? get checkedAt => _checkedAt;
  Timer? _timer;

  bool get enabled => current != null;

  void start() {
    if (!enabled) return;
    unawaited(check());
    _timer = Timer.periodic(const Duration(hours: 6), (_) => check());
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  void _set(UpdateState s, {String? error}) {
    _state = s;
    _error = error;
    notifyListeners();
  }

  /// Looks for a newer release. Quiet on network errors unless [userAsked].
  Future<void> check({bool userAsked = false}) async {
    if (!enabled ||
        _state == UpdateState.checking ||
        _state == UpdateState.downloading ||
        _state == UpdateState.installing) {
      return;
    }
    final previous = _state;
    _set(UpdateState.checking);
    try {
      final res = await _fetch(Uri.parse(releasesApi));
      final body = await utf8.decodeStream(res);
      _checkedAt = DateTime.now();
      if (res.statusCode == 404) {
        _release = null;
        _set(UpdateState.upToDate); // no releases yet
        return;
      }
      if (res.statusCode != 200) {
        throw HttpException('GitHub answered ${res.statusCode}');
      }
      final r = parseRelease(jsonDecode(body) as Map<String, Object?>);
      if (r != null && r.version > current!) {
        _release = r;
        _set(UpdateState.available);
      } else {
        _release = null;
        _set(UpdateState.upToDate);
      }
    } catch (e) {
      if (userAsked) {
        _set(
          UpdateState.failed,
          error: 'Could not check for updates: ${_describe(e)}',
        );
      } else {
        _set(previous == UpdateState.checking ? UpdateState.idle : previous);
      }
    }
  }

  /// Downloads, verifies and runs the installer, then quits Burrow.
  Future<void> install() async {
    final r = _release;
    if (r == null ||
        _state == UpdateState.downloading ||
        _state == UpdateState.installing) {
      return;
    }
    _progress = 0;
    _set(UpdateState.downloading);
    try {
      await downloadDir.create(recursive: true);
      final expected = parseSha256File(
        await utf8.decodeStream(await _ok(Uri.parse(r.sha256Url))),
      );
      if (expected == null) {
        throw const FormatException('the release has no valid checksum');
      }

      final target = File(p.join(downloadDir.path, 'Burrow-Setup.exe'));
      final part = File('${target.path}.part');
      final res = await _ok(Uri.parse(r.installerUrl));
      final total = res.contentLength;
      var received = 0;
      final sink = part.openWrite();
      final digestSink = _DigestSink();
      final hasher = sha256.startChunkedConversion(digestSink);
      try {
        await for (final chunk in res) {
          sink.add(chunk);
          hasher.add(chunk);
          received += chunk.length;
          _progress = total > 0 ? received / total : null;
          notifyListeners();
        }
      } finally {
        await sink.close();
        hasher.close();
      }
      if (digestSink.value.toString() != expected) {
        await part.delete();
        throw const FormatException(
          'the download is damaged (checksum mismatch)',
        );
      }
      if (target.existsSync()) await target.delete();
      await part.rename(target.path);

      _set(UpdateState.installing);
      await beforeInstall?.call();
      await _launch(target.path, [
        '/SILENT',
        '/SUPPRESSMSGBOXES',
        '/NORESTART',
        '/CLOSEAPPLICATIONS',
        '/RELAUNCH=1',
        '/LOG=${p.join(downloadDir.path, 'install.log')}',
      ]);
      await _quit();
    } catch (e) {
      _set(
        UpdateState.failed,
        error: 'The update could not be installed: ${_describe(e)}',
      );
    }
  }

  Future<HttpClientResponse> _ok(Uri uri) async {
    final res = await _fetch(uri);
    if (res.statusCode != 200) {
      await res.drain<void>();
      throw HttpException('download failed (${res.statusCode})');
    }
    return res;
  }

  static String _describe(Object e) => switch (e) {
    SocketException() => 'no connection to GitHub',
    HttpException(:final message) => message,
    FormatException(:final message) => message,
    ProcessException(:final message) => message,
    _ => '$e',
  };

  static Future<HttpClientResponse> _defaultFetch(Uri uri) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 15)
      ..userAgent = 'Burrow-Updater';
    final req = await client.getUrl(uri);
    req.headers.set(
      HttpHeaders.acceptHeader,
      'application/vnd.github+json, application/octet-stream',
    );
    final res = await req.close();
    client.close();
    return res;
  }

  static Future<void> _defaultLaunch(String exe, List<String> args) async {
    await Process.start(exe, args, mode: ProcessStartMode.detached);
  }

  static Future<void> _defaultQuit() async {
    // Let "Installing…" paint before the window goes away.
    await Future<void>.delayed(const Duration(milliseconds: 600));
    exit(0);
  }
}

class _DigestSink implements Sink<Digest> {
  late Digest value;

  @override
  void add(Digest data) => value = data;

  @override
  void close() {}
}
