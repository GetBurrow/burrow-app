import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

/// App preferences, plain JSON in %APPDATA%\Burrow\settings.json.
class Settings extends ChangeNotifier {
  Settings(this.directory);

  final Directory directory;

  bool _killSwitch = false;
  bool _closeToTray = true;
  String? _lastProfileId;

  /// Keep traffic inside the tunnel while it reconnects (OpenVPN
  /// persist-tun; WireGuard's block-all filters for full-tunnel profiles).
  bool get killSwitch => _killSwitch;

  /// Closing the window keeps Burrow running in the notification area.
  bool get closeToTray => _closeToTray;

  /// Profile the tray's Connect item uses.
  String? get lastProfileId => _lastProfileId;

  File get _file => File(p.join(directory.path, 'settings.json'));

  Future<void> load() async {
    try {
      if (!_file.existsSync()) return;
      final j = jsonDecode(await _file.readAsString()) as Map<String, Object?>;
      _killSwitch = j['killSwitch'] == true;
      _closeToTray = j['closeToTray'] != false;
      _lastProfileId = j['lastProfileId'] as String?;
    } catch (_) {
      // Defaults.
    }
  }

  set killSwitch(bool v) => _set(() => _killSwitch = v);
  set closeToTray(bool v) => _set(() => _closeToTray = v);
  set lastProfileId(String? v) => _set(() => _lastProfileId = v);

  void _set(void Function() change) {
    change();
    notifyListeners();
    _save();
  }

  Future<void> _save() async {
    try {
      await directory.create(recursive: true);
      await _file.writeAsString(
        jsonEncode({
          'killSwitch': _killSwitch,
          'closeToTray': _closeToTray,
          'lastProfileId': _lastProfileId,
        }),
      );
    } catch (_) {}
  }
}
