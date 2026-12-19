/// Turns an `.ovpn` file into a self-contained profile: referenced
/// certificate and key files are inlined, credential files are read, and
/// anything Burrow will not run is reported.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:burrow_engine/burrow_engine.dart';
import 'package:path/path.dart' as p;

import 'import_result.dart';
import 'profile.dart';

/// Reads a file referenced by the profile; returns null when it doesn't
/// exist. Paths are already resolved against the profile's folder.
typedef FileReader = Uint8List? Function(String path);

/// Directives whose argument is a file that becomes an inline block.
const _fileDirectives = {
  'ca',
  'cert',
  'key',
  'tls-auth',
  'tls-crypt',
  'tls-crypt-v2',
  'extra-certs',
  'pkcs12',
  'dh',
  'crl-verify',
  'secret',
  'http-proxy-user-pass',
};

/// Friendly descriptions of what the engine strips, for the import review.
const _strippedReasons = <String, String>{
  'up': 'scripts',
  'down': 'scripts',
  'down-pre': 'scripts',
  'route-up': 'scripts',
  'route-pre-down': 'scripts',
  'ipchange': 'scripts',
  'tls-verify': 'scripts',
  'script-security': 'scripts',
  'plugin': 'plugins',
  'setenv': 'environment settings',
  'setenv-safe': 'environment settings',
  'log': 'log file settings',
  'log-append': 'log file settings',
  'status': 'status file settings',
  'writepid': 'pid file settings',
  'daemon': 'service settings',
  'user': 'service settings',
  'group': 'service settings',
  'chroot': 'service settings',
  'cd': 'service settings',
  'management': 'management interface settings',
  'dev-node': 'adapter selection',
  'windows-driver': 'adapter selection',
};

const maxProfileBytes = 1024 * 1024;

final _ws = RegExp(r'\s+');

/// Splits a config line into words, honouring double quotes and
/// backslash escapes like OpenVPN's parser.
List<String> splitOvpnLine(String line) {
  final out = <String>[];
  final cur = StringBuffer();
  var inQuote = false;
  var escape = false;
  var has = false;
  for (final ch in line.trim().split('')) {
    if (escape) {
      // Only `\\`, `\"` and `\ ` are escapes. Any other backslash is kept,
      // so unescaped Windows paths (`ca C:\vpn\ca.crt`) still work.
      if (ch != r'\' && ch != '"' && !_ws.hasMatch(ch)) cur.write(r'\');
      cur.write(ch);
      escape = false;
      has = true;
      continue;
    }
    if (ch == r'\') {
      escape = true;
      continue;
    }
    if (ch == '"') {
      inQuote = !inQuote;
      has = true;
      continue;
    }
    if (!inQuote && _ws.hasMatch(ch)) {
      if (has) out.add(cur.toString());
      cur.clear();
      has = false;
      continue;
    }
    cur.write(ch);
    has = true;
  }
  if (has) out.add(cur.toString());
  return out;
}

ImportResult importOvpn(
  String text, {
  required String fileName,
  String? sourceDir,
  FileReader? readFile,
}) {
  if (text.length > maxProfileBytes) {
    throw const ImportException('This file is too large to be a VPN profile.');
  }
  if (text.startsWith('\uFEFF')) text = text.substring(1);
  final lines = const LineSplitter().convert(text);

  final out = StringBuffer();
  final warnings = <String>{};
  final missing = <String>[];
  final endpoints = <Endpoint>[];
  final strippedKinds = <String>{};
  String? username;
  String? password;
  String? keyPassword;
  String? friendlyName;
  StaticChallenge? challenge;
  var needsCredentials = false;
  var keyEncrypted = false;
  var sawClient = false;
  var defaultProto = 'udp';
  var defaultPort = 1194;
  final pendingRemotes = <(String, int?, String?)>[];
  String? inline; // tag of the inline block we're inside
  final inlineBody = StringBuffer();

  Uint8List? read(String arg) {
    if (readFile == null || sourceDir == null) return null;
    final path = p.isAbsolute(arg) ? arg : p.join(sourceDir, arg);
    return readFile(p.normalize(path));
  }

  for (final raw in lines) {
    final trimmed = raw.trim();

    if (inline != null) {
      if (trimmed.toLowerCase() == '</$inline>') {
        if (inline == 'key' && inlineBody.toString().contains('ENCRYPTED')) {
          keyEncrypted = true;
        }
        inline = null;
        inlineBody.clear();
      } else {
        inlineBody.writeln(raw);
      }
      out.writeln(raw);
      continue;
    }
    final open = RegExp(r'^<([a-z0-9-]+)>$').firstMatch(trimmed.toLowerCase());
    if (open != null) {
      inline = open.group(1);
      if (inline == 'connection') {
        // <connection> blocks hold directives, not data: scan for remotes
        // but keep them verbatim (OpenVPN applies them itself).
        inline = null;
      }
      out.writeln(raw);
      continue;
    }

    // Comments carry Access Server hints.
    if (trimmed.startsWith('#') || trimmed.startsWith(';')) {
      final m = RegExp(
        r'^[#;]\s*OVPN_ACCESS_SERVER_(FRIENDLY_NAME|USERNAME)=(.*)$',
      ).firstMatch(trimmed);
      if (m != null) {
        final v = m.group(2)!.trim();
        if (v.isNotEmpty) {
          if (m.group(1) == 'FRIENDLY_NAME') {
            friendlyName ??= v;
          } else {
            username ??= v;
          }
        }
      }
      out.writeln(raw);
      continue;
    }
    if (trimmed.isEmpty || trimmed == '</connection>') {
      out.writeln(raw);
      continue;
    }

    final words = splitOvpnLine(trimmed);
    if (words.isEmpty) {
      out.writeln(raw);
      continue;
    }
    var name = words.first.toLowerCase();
    if (name.startsWith('--')) name = name.substring(2);
    final args = words.skip(1).toList();

    switch (name) {
      case 'client' || 'tls-client' || 'pull':
        sawClient = true;
      case 'remote':
        if (args.isNotEmpty) {
          pendingRemotes.add((
            args[0],
            args.length > 1 ? int.tryParse(args[1]) : null,
            args.length > 2 ? args[2] : null,
          ));
        }
      case 'proto':
        if (args.isNotEmpty) defaultProto = args.first;
      case 'port' || 'rport':
        defaultPort = int.tryParse(args.firstOrNull ?? '') ?? defaultPort;
      case 'setenv':
        if (args.length >= 2 && args[0].toUpperCase() == 'FRIENDLY_NAME') {
          friendlyName ??= args.sublist(1).join(' ');
        }
      case 'static-challenge':
        if (args.isNotEmpty) {
          challenge = StaticChallenge(
            args[0],
            echo: args.length > 1 && args[1] == '1',
          );
        }
      case 'auth-user-pass':
        needsCredentials = true;
        if (args.isNotEmpty) {
          final data = read(args.first);
          if (data == null) {
            warnings.add(
              'The credentials file "${args.first}" was not found; Burrow will ask for your username and password.',
            );
          } else {
            final cred = const LineSplitter().convert(
              utf8.decode(data, allowMalformed: true),
            );
            if (cred.isNotEmpty && cred[0].trim().isNotEmpty) {
              username = cred[0].trim();
            }
            if (cred.length > 1 && cred[1].isNotEmpty) password = cred[1];
          }
        }
        out.writeln('auth-user-pass');
        continue;
      case 'askpass':
        if (args.isNotEmpty) {
          final data = read(args.first);
          if (data != null) {
            keyPassword = const LineSplitter()
                .convert(utf8.decode(data, allowMalformed: true))
                .firstOrNull;
          }
        }
        keyEncrypted = true;
        continue;
      case 'cryptoapicert':
        warnings.add(
          'This profile uses a certificate from the Windows certificate store.',
        );
    }

    if (_fileDirectives.contains(name) &&
        args.isNotEmpty &&
        args.first.toLowerCase() != '[inline]' &&
        args.first.toLowerCase() != 'inline' &&
        !(name == 'crl-verify' && args.length > 1 && args[1] == 'dir')) {
      final data = read(args.first);
      if (data == null) {
        missing.add(args.first);
        continue;
      }
      String body;
      if (name == 'pkcs12') {
        body = base64.encode(data);
        // PKCS#12 bundles are nearly always passphrase protected.
        keyEncrypted = true;
      } else {
        body = utf8.decode(data, allowMalformed: true).trimRight();
        if (name == 'key' && body.contains('ENCRYPTED')) keyEncrypted = true;
      }
      out
        ..writeln('<$name>')
        ..writeln(body)
        ..writeln('</$name>');
      // `tls-auth file 1` / `secret file 1`: the direction moves to its own
      // directive when the key is inline.
      if ((name == 'tls-auth' || name == 'secret') && args.length > 1) {
        out.writeln('key-direction ${args[1]}');
      }
      continue;
    }

    if (strippedDirectives.contains(name)) {
      strippedKinds.add(_strippedReasons[name] ?? name);
    }
    out.writeln(raw);
  }

  if (inline != null) {
    throw ImportException('The <$inline> block is never closed.');
  }
  if (missing.isNotEmpty) {
    throw ImportException(
      'Files referenced by this profile are missing: ${missing.join(', ')}. '
      'Keep them in the same folder as the .ovpn file and import again.',
      missingFiles: missing,
    );
  }
  for (final (host, port, proto) in pendingRemotes) {
    endpoints.add(
      Endpoint(host, port ?? defaultPort, _protoLabel(proto ?? defaultProto)),
    );
  }
  if (endpoints.isEmpty) {
    throw const ImportException(
      'This profile has no "remote" line, so there is no server to connect to.',
    );
  }
  if (!sawClient) {
    warnings.add(
      'The profile has no "client" line; it may be a server or peer-to-peer configuration.',
    );
  }
  if (strippedKinds.isNotEmpty) {
    warnings.add(
      'Ignored for your safety: ${(strippedKinds.toList()..sort()).join(', ')}.',
    );
  }
  final config = out.toString();
  if (windowsDriverFor(config) == WindowsDriver.tap) {
    warnings.add(
      'This profile uses older options (compression, TAP or non-AEAD ciphers), '
      'so it runs on the TAP adapter instead of the faster DCO driver.',
    );
  }

  return ImportResult(
    type: ProfileType.openvpn,
    suggestedName: _cleanName(friendlyName) ?? _nameFromFile(fileName),
    config: config,
    endpoints: endpoints,
    needsCredentials: needsCredentials,
    staticChallenge: challenge,
    keyEncrypted: keyEncrypted,
    username: username,
    password: password,
    keyPassword: keyPassword,
    warnings: warnings.toList(),
    sourceFileName: fileName,
  );
}

String _protoLabel(String proto) {
  final p = proto.toLowerCase();
  return p.startsWith('tcp') ? 'tcp' : 'udp';
}

String? _cleanName(String? s) {
  final t = s?.trim();
  return t == null || t.isEmpty ? null : t;
}

String _nameFromFile(String fileName) {
  final base = p.basenameWithoutExtension(fileName).trim();
  return base.isEmpty ? 'OpenVPN profile' : base;
}
