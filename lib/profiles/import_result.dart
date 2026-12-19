import 'profile.dart';

/// A parsed profile waiting for the user to confirm the import.
class ImportResult {
  const ImportResult({
    required this.type,
    required this.suggestedName,
    required this.config,
    required this.endpoints,
    this.needsCredentials = false,
    this.staticChallenge,
    this.keyEncrypted = false,
    this.username,
    this.password,
    this.keyPassword,
    this.warnings = const [],
    this.sourceFileName,
  });

  final ProfileType type;
  final String suggestedName;
  final String config;
  final List<Endpoint> endpoints;
  final bool needsCredentials;
  final StaticChallenge? staticChallenge;
  final bool keyEncrypted;

  /// From `auth-user-pass <file>` or Access Server hints.
  final String? username;
  final String? password;

  /// From `askpass <file>`.
  final String? keyPassword;
  final List<String> warnings;
  final String? sourceFileName;

  Profile toProfile({
    required String id,
    required String name,
    String? username,
  }) => Profile(
    id: id,
    name: name,
    type: type,
    config: config,
    importedAt: DateTime.now(),
    endpoints: endpoints,
    needsCredentials: needsCredentials,
    staticChallenge: staticChallenge,
    keyEncrypted: keyEncrypted,
    username: username ?? this.username,
    warnings: warnings,
    sourceFileName: sourceFileName,
  );
}

class ImportException implements Exception {
  const ImportException(this.message, {this.missingFiles = const []});
  final String message;
  final List<String> missingFiles;

  @override
  String toString() => message;
}
