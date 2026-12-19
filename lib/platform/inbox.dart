/// Files opened with Burrow while it is already running.
///
/// Windows starts a second `burrow.exe` for "Open with Burrow" or a
/// double-clicked `.ovpn`. The runner (windows/runner/main.cpp) notices the
/// running instance, writes each path into `%LOCALAPPDATA%\Burrow\inbox\`
/// as a small UTF-8 `.path` file, brings the window forward and exits. The
/// running app picks them up here.
library;

import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;

class Inbox {
  Inbox(this.directory);

  final Directory directory;
  final _paths = StreamController<String>.broadcast();
  StreamSubscription<FileSystemEvent>? _watch;

  Stream<String> get paths => _paths.stream;

  Future<void> start() async {
    await directory.create(recursive: true);
    _watch = directory
        .watch(events: FileSystemEvent.create | FileSystemEvent.modify)
        .listen((_) => _drain());
    await _drain();
  }

  Future<void> _drain() async {
    try {
      for (final e in directory.listSync()) {
        if (e is! File || p.extension(e.path) != '.path') continue;
        String text;
        try {
          text = (await e.readAsString()).trim();
          await e.delete();
        } catch (_) {
          continue; // still being written; the modify event comes again
        }
        if (text.isNotEmpty) _paths.add(text);
      }
    } catch (_) {}
  }

  Future<void> dispose() async {
    await _watch?.cancel();
    await _paths.close();
  }
}
