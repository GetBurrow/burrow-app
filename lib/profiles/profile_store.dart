/// Profiles and saved secrets, kept in %APPDATA%\Burrow, DPAPI-encrypted.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../platform/dpapi.dart';
import 'import_result.dart';
import 'profile.dart';

/// Secrets saved for a profile. Only what the user chose to save.
class SavedSecrets {
  const SavedSecrets({this.password, this.keyPassword});
  final String? password;
  final String? keyPassword;

  bool get isEmpty => password == null && keyPassword == null;

  Map<String, Object?> toJson() => {
    if (password != null) 'password': password,
    if (keyPassword != null) 'keyPassword': keyPassword,
  };
  static SavedSecrets fromJson(Map<String, Object?> j) => SavedSecrets(
    password: j['password'] as String?,
    keyPassword: j['keyPassword'] as String?,
  );
}

class ProfileStore extends ChangeNotifier {
  ProfileStore(this.directory, {this.codec = const DpapiCodec()});

  final Directory directory;
  final SecretCodec codec;

  final List<Profile> _profiles = [];
  final Map<String, SavedSecrets> _secrets = {};

  /// Set when the store could not be read (e.g. copied from another PC, so
  /// DPAPI can't decrypt it). The file is left alone.
  String? loadError;

  List<Profile> get profiles => List.unmodifiable(_profiles);

  File get _profilesFile => File(p.join(directory.path, 'profiles.dat'));
  File get _secretsFile => File(p.join(directory.path, 'secrets.dat'));

  Profile? byId(String? id) {
    for (final pr in _profiles) {
      if (pr.id == id) return pr;
    }
    return null;
  }

  SavedSecrets secretsFor(String id) => _secrets[id] ?? const SavedSecrets();

  Future<void> load() async {
    loadError = null;
    _profiles.clear();
    _secrets.clear();
    try {
      final list = await _readJson(_profilesFile);
      if (list is List) {
        for (final e in list) {
          _profiles.add(Profile.fromJson((e as Map).cast<String, Object?>()));
        }
      }
    } catch (e) {
      // Move it aside so the next save can't overwrite it.
      final aside =
          '${_profilesFile.path}.unreadable-${DateTime.now().millisecondsSinceEpoch}';
      try {
        await _profilesFile.rename(aside);
      } catch (_) {}
      loadError =
          'Your saved profiles could not be read ($e). The file was kept as $aside.';
    }
    try {
      final map = await _readJson(_secretsFile);
      if (map is Map) {
        map.forEach((k, v) {
          _secrets[k as String] = SavedSecrets.fromJson(
            (v as Map).cast<String, Object?>(),
          );
        });
      }
    } catch (_) {
      // Lost secrets only mean being asked for the password again.
    }
    notifyListeners();
  }

  Future<Profile> add(
    ImportResult r, {
    required String name,
    bool savePassword = false,
  }) async {
    final profile = r.toProfile(id: _newId(), name: _uniqueName(name));
    _profiles.add(profile);
    final secrets = SavedSecrets(
      password: savePassword ? r.password : null,
      keyPassword: savePassword ? r.keyPassword : null,
    );
    if (!secrets.isEmpty) _secrets[profile.id] = secrets;
    await _save();
    return profile;
  }

  Future<void> update(Profile profile) async {
    final i = _profiles.indexWhere((x) => x.id == profile.id);
    if (i < 0) return;
    _profiles[i] = profile;
    await _save();
  }

  Future<void> remove(String id) async {
    _profiles.removeWhere((x) => x.id == id);
    _secrets.remove(id);
    await _save();
  }

  Future<void> saveSecrets(String id, SavedSecrets secrets) async {
    if (secrets.isEmpty) {
      _secrets.remove(id);
    } else {
      _secrets[id] = secrets;
    }
    await _saveSecrets();
    notifyListeners();
  }

  Future<void> forgetSecrets(String id) =>
      saveSecrets(id, const SavedSecrets());

  String _uniqueName(String name) {
    final base = name.trim().isEmpty ? 'Profile' : name.trim();
    final taken = {for (final x in _profiles) x.name.toLowerCase()};
    if (!taken.contains(base.toLowerCase())) return base;
    for (var i = 2; ; i++) {
      final n = '$base ($i)';
      if (!taken.contains(n.toLowerCase())) return n;
    }
  }

  static String _newId() {
    final r = Random.secure();
    return List.generate(
      12,
      (_) => r.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
  }

  Future<void> _save() async {
    await _writeJson(_profilesFile, [for (final x in _profiles) x.toJson()]);
    await _saveSecrets();
    notifyListeners();
  }

  Future<void> _saveSecrets() => _writeJson(_secretsFile, {
    for (final e in _secrets.entries) e.key: e.value.toJson(),
  });

  Future<Object?> _readJson(File f) async {
    if (!f.existsSync()) return null;
    final bytes = codec.unprotect(await f.readAsBytes());
    return jsonDecode(utf8.decode(bytes));
  }

  /// Write to a temp file and rename, so a crash never leaves half a file.
  Future<void> _writeJson(File f, Object value) async {
    await directory.create(recursive: true);
    final data = codec.protect(
      Uint8List.fromList(utf8.encode(jsonEncode(value))),
    );
    final tmp = File('${f.path}.tmp');
    await tmp.writeAsBytes(data, flush: true);
    await tmp.rename(f.path);
  }
}
