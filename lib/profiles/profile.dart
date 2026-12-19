/// A VPN profile imported from an `.ovpn` or WireGuard `.conf` file.
library;

enum ProfileType {
  openvpn,
  wireguard;

  String get label => switch (this) {
    ProfileType.openvpn => 'OpenVPN',
    ProfileType.wireguard => 'WireGuard',
  };
}

/// `static-challenge "text" <echo>`: the server wants a second factor
/// (OTP) together with the password.
class StaticChallenge {
  const StaticChallenge(this.text, {required this.echo});
  final String text;

  /// Whether the response may be shown while typing.
  final bool echo;

  Map<String, Object?> toJson() => {'text': text, 'echo': echo};
  static StaticChallenge fromJson(Map<String, Object?> j) =>
      StaticChallenge(j['text'] as String? ?? '', echo: j['echo'] == true);
}

/// One `remote` (OpenVPN) or peer `Endpoint` (WireGuard).
class Endpoint {
  const Endpoint(this.host, this.port, this.protocol);
  final String host;
  final int port;

  /// `udp`, `tcp` (OpenVPN) or `udp` (WireGuard).
  final String protocol;

  @override
  String toString() => '$host:$port/${protocol.toUpperCase()}';

  Map<String, Object?> toJson() => {
    'host': host,
    'port': port,
    'protocol': protocol,
  };
  static Endpoint fromJson(Map<String, Object?> j) => Endpoint(
    j['host'] as String? ?? '',
    (j['port'] as num?)?.toInt() ?? 0,
    j['protocol'] as String? ?? 'udp',
  );
}

class Profile {
  Profile({
    required this.id,
    required this.name,
    required this.type,
    required this.config,
    required this.importedAt,
    this.endpoints = const [],
    this.needsCredentials = false,
    this.staticChallenge,
    this.keyEncrypted = false,
    this.username,
    this.warnings = const [],
    this.sourceFileName,
    this.lastConnectedAt,
  });

  final String id;
  final String name;
  final ProfileType type;

  /// Self-contained config: every referenced file inlined (OpenVPN) or the
  /// canonical wg-quick text (WireGuard). Contains private keys.
  final String config;
  final DateTime importedAt;
  final List<Endpoint> endpoints;

  /// OpenVPN `auth-user-pass`: ask for a username and password.
  final bool needsCredentials;
  final StaticChallenge? staticChallenge;

  /// The private key is encrypted: ask for its passphrase.
  final bool keyEncrypted;

  /// Remembered username (never the password: that lives in the secret
  /// store, and only if the user ticked "Save password").
  final String? username;

  /// Things the importer changed or ignored, shown on the profile.
  final List<String> warnings;
  final String? sourceFileName;
  final DateTime? lastConnectedAt;

  String get serverLabel {
    if (endpoints.isEmpty) return type.label;
    final first = endpoints.first;
    final more = endpoints.length > 1 ? ' +${endpoints.length - 1}' : '';
    return '${first.host}:${first.port}$more';
  }

  Profile copyWith({
    String? name,
    String? username,
    bool clearUsername = false,
    DateTime? lastConnectedAt,
  }) => Profile(
    id: id,
    name: name ?? this.name,
    type: type,
    config: config,
    importedAt: importedAt,
    endpoints: endpoints,
    needsCredentials: needsCredentials,
    staticChallenge: staticChallenge,
    keyEncrypted: keyEncrypted,
    username: clearUsername ? null : (username ?? this.username),
    warnings: warnings,
    sourceFileName: sourceFileName,
    lastConnectedAt: lastConnectedAt ?? this.lastConnectedAt,
  );

  Map<String, Object?> toJson() => {
    'id': id,
    'name': name,
    'type': type.name,
    'config': config,
    'importedAt': importedAt.toIso8601String(),
    'endpoints': [for (final e in endpoints) e.toJson()],
    'needsCredentials': needsCredentials,
    if (staticChallenge != null) 'staticChallenge': staticChallenge!.toJson(),
    'keyEncrypted': keyEncrypted,
    if (username != null) 'username': username,
    'warnings': warnings,
    if (sourceFileName != null) 'sourceFileName': sourceFileName,
    if (lastConnectedAt != null)
      'lastConnectedAt': lastConnectedAt!.toIso8601String(),
  };

  static Profile fromJson(Map<String, Object?> j) => Profile(
    id: j['id'] as String,
    name: j['name'] as String? ?? 'Profile',
    type: ProfileType.values.firstWhere(
      (t) => t.name == j['type'],
      orElse: () => ProfileType.openvpn,
    ),
    config: j['config'] as String? ?? '',
    importedAt:
        DateTime.tryParse(j['importedAt'] as String? ?? '') ?? DateTime.now(),
    endpoints: [
      for (final e in (j['endpoints'] as List?) ?? const [])
        Endpoint.fromJson((e as Map).cast<String, Object?>()),
    ],
    needsCredentials: j['needsCredentials'] == true,
    staticChallenge: j['staticChallenge'] is Map
        ? StaticChallenge.fromJson(
            (j['staticChallenge'] as Map).cast<String, Object?>(),
          )
        : null,
    keyEncrypted: j['keyEncrypted'] == true,
    username: j['username'] as String?,
    warnings: [
      for (final w in (j['warnings'] as List?) ?? const []) w.toString(),
    ],
    sourceFileName: j['sourceFileName'] as String?,
    lastConnectedAt: DateTime.tryParse(j['lastConnectedAt'] as String? ?? ''),
  );
}
