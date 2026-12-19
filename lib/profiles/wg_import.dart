/// Turns a WireGuard `.conf` (wg-quick format) into the canonical text the
/// Burrow helper accepts: comments removed, keys validated, and settings
/// that run commands or that Windows ignores dropped with a note.
library;

import 'dart:convert';

import 'package:path/path.dart' as p;

import 'import_result.dart';
import 'ovpn_import.dart' show maxProfileBytes;
import 'profile.dart';

/// Keys that run commands or change routing in ways the helper refuses.
const _droppedKeys = {
  'preup': 'PreUp',
  'postup': 'PostUp',
  'predown': 'PreDown',
  'postdown': 'PostDown',
  'table': 'Table',
  'fwmark': 'FwMark',
  'saveconfig': 'SaveConfig',
};

final _keyPattern = RegExp(r'^[A-Za-z0-9+/]{42}[AEIMQUYcgkosw480]=$');
final _host = RegExp(
  r'^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)*$',
);

/// Whether [text] looks like a WireGuard config rather than OpenVPN.
bool looksLikeWireGuard(String text) => RegExp(
  r'^\s*\[Interface\]\s*$',
  multiLine: true,
  caseSensitive: false,
).hasMatch(text);

bool _validKey(String v) {
  if (!_keyPattern.hasMatch(v)) return false;
  try {
    return base64.decode(v).length == 32;
  } catch (_) {
    return false;
  }
}

List<String> _list(String v) =>
    v.split(',').map((s) => s.trim()).where((s) => s.isNotEmpty).toList();

bool _validCidr(String v) {
  final parts = v.split('/');
  if (parts.length > 2) return false;
  final addr = parts[0];
  final isV6 = addr.contains(':');
  final max = isV6 ? 128 : 32;
  if (parts.length == 2) {
    final bits = int.tryParse(parts[1]);
    if (bits == null || bits < 0 || bits > max || '$bits' != parts[1]) {
      return false;
    }
  }
  return _validIp(addr);
}

bool _validIp(String v) {
  if (v.contains(':')) {
    return RegExp(r'^[0-9A-Fa-f:.]+$').hasMatch(v) &&
        Uri.tryParse('http://[$v]/') != null;
  }
  final o = v.split('.');
  return o.length == 4 &&
      o.every((s) {
        final n = int.tryParse(s);
        return n != null && n >= 0 && n <= 255 && '$n' == s;
      });
}

(String, int)? _endpoint(String v) {
  final i = v.lastIndexOf(':');
  if (i <= 0) return null;
  final port = int.tryParse(v.substring(i + 1));
  if (port == null || port < 1 || port > 65535) return null;
  var host = v.substring(0, i);
  if (host.startsWith('[') && host.endsWith(']')) {
    host = host.substring(1, host.length - 1);
    return _validIp(host) ? (host, port) : null;
  }
  if (host.contains(':')) return null;
  return _validIp(host) || (host.length <= 253 && _host.hasMatch(host))
      ? (host, port)
      : null;
}

class _Peer {
  String? publicKey;
  String? presharedKey;
  String? endpoint;
  final allowedIps = <String>[];
  int? keepalive;
}

ImportResult importWireGuard(String text, {required String fileName}) {
  if (text.length > maxProfileBytes) {
    throw const ImportException('This file is too large to be a VPN profile.');
  }
  if (text.startsWith('\uFEFF')) text = text.substring(1);

  String? privateKey;
  final addresses = <String>[];
  final dns = <String>[];
  int? mtu;
  int? listenPort;
  final peers = <_Peer>[];
  final dropped = <String>{};
  final unknown = <String>{};
  var section = '';
  var lineNo = 0;

  Never bad(String what) =>
      throw ImportException('Line $lineNo: $what is not valid.');

  for (final raw in const LineSplitter().convert(text)) {
    lineNo++;
    var line = raw;
    final hash = line.indexOf('#');
    if (hash >= 0) line = line.substring(0, hash);
    line = line.trim();
    if (line.isEmpty || line.startsWith(';')) continue;

    final lower = line.toLowerCase();
    if (lower == '[interface]') {
      if (section.isNotEmpty) {
        throw ImportException(
          'Line $lineNo: [Interface] must come first and only once.',
        );
      }
      section = 'interface';
      continue;
    }
    if (lower == '[peer]') {
      if (section.isEmpty) {
        throw ImportException('Line $lineNo: [Peer] before [Interface].');
      }
      section = 'peer';
      peers.add(_Peer());
      continue;
    }
    if (line.startsWith('[')) {
      throw ImportException('Line $lineNo: unknown section $line.');
    }
    final eq = line.indexOf('=');
    if (eq <= 0 || section.isEmpty) {
      throw ImportException('Line $lineNo is not a "Key = Value" setting.');
    }
    final key = line.substring(0, eq).trim().toLowerCase();
    final value = line.substring(eq + 1).trim();

    if (_droppedKeys.containsKey(key)) {
      dropped.add(_droppedKeys[key]!);
      continue;
    }
    if (section == 'interface') {
      switch (key) {
        case 'privatekey':
          if (!_validKey(value)) bad('PrivateKey');
          privateKey = value;
        case 'address':
          for (final a in _list(value)) {
            if (!_validCidr(a)) bad('Address "$a"');
            addresses.add(a);
          }
        case 'dns':
          for (final d in _list(value)) {
            if (!_validIp(d) && !(d.length <= 253 && _host.hasMatch(d))) {
              bad('DNS "$d"');
            }
            dns.add(d);
          }
        case 'mtu':
          final n = int.tryParse(value);
          if (n == null || n < 576 || n > 65535) bad('MTU');
          mtu = n;
        case 'listenport':
          final n = int.tryParse(value);
          if (n == null || n < 1 || n > 65535) bad('ListenPort');
          listenPort = n;
        default:
          unknown.add(line.substring(0, eq).trim());
      }
    } else {
      final peer = peers.last;
      switch (key) {
        case 'publickey':
          if (!_validKey(value)) bad('PublicKey');
          peer.publicKey = value;
        case 'presharedkey':
          if (!_validKey(value)) bad('PresharedKey');
          peer.presharedKey = value;
        case 'endpoint':
          if (_endpoint(value) == null) bad('Endpoint');
          peer.endpoint = value;
        case 'allowedips':
          for (final a in _list(value)) {
            if (!_validCidr(a)) bad('AllowedIPs "$a"');
            peer.allowedIps.add(a);
          }
        case 'persistentkeepalive':
          final n = value == 'off' ? 0 : int.tryParse(value);
          if (n == null || n < 0 || n > 65535) bad('PersistentKeepalive');
          peer.keepalive = n;
        default:
          unknown.add(line.substring(0, eq).trim());
      }
    }
  }

  if (section.isEmpty) {
    throw const ImportException(
      'This is not a WireGuard configuration (no [Interface] section).',
    );
  }
  if (privateKey == null) {
    throw const ImportException('The [Interface] section has no PrivateKey.');
  }
  if (addresses.isEmpty) {
    throw const ImportException('The [Interface] section has no Address.');
  }
  if (peers.isEmpty) {
    throw const ImportException('The configuration has no [Peer].');
  }
  final seen = <String>{};
  for (final (i, peer) in peers.indexed) {
    final key = peer.publicKey;
    if (key == null) throw ImportException('Peer ${i + 1} has no PublicKey.');
    if (!seen.add(key)) {
      throw ImportException('Peer ${i + 1} repeats another peer\'s PublicKey.');
    }
  }
  if (peers.length > 64) {
    throw const ImportException('Burrow supports at most 64 peers.');
  }

  final out = StringBuffer()
    ..writeln('[Interface]')
    ..writeln('PrivateKey = $privateKey');
  if (listenPort != null) out.writeln('ListenPort = $listenPort');
  out.writeln('Address = ${addresses.join(', ')}');
  if (dns.isNotEmpty) out.writeln('DNS = ${dns.join(', ')}');
  if (mtu != null) out.writeln('MTU = $mtu');
  final endpoints = <Endpoint>[];
  for (final peer in peers) {
    out
      ..writeln()
      ..writeln('[Peer]')
      ..writeln('PublicKey = ${peer.publicKey}');
    if (peer.presharedKey != null) {
      out.writeln('PresharedKey = ${peer.presharedKey}');
    }
    if (peer.allowedIps.isNotEmpty) {
      out.writeln('AllowedIPs = ${peer.allowedIps.join(', ')}');
    }
    if (peer.endpoint != null) {
      out.writeln('Endpoint = ${peer.endpoint}');
      final (host, port) = _endpoint(peer.endpoint!)!;
      endpoints.add(Endpoint(host, port, 'udp'));
    }
    if (peer.keepalive != null) {
      out.writeln('PersistentKeepalive = ${peer.keepalive}');
    }
  }

  final warnings = <String>[
    if (dropped.isNotEmpty)
      'Ignored for your safety: ${dropped.join(', ')} (Burrow never runs commands from a profile).',
    if (unknown.isNotEmpty) 'Ignored unknown settings: ${unknown.join(', ')}.',
    if (endpoints.isEmpty) 'No peer has an Endpoint, so this tunnel can only wait for incoming connections.',
    if (peers.length > 1)
      'This profile has ${peers.length} peers; the kill switch only applies to single-peer full-tunnel profiles.',
  ];

  final base = p.basenameWithoutExtension(fileName).trim();
  return ImportResult(
    type: ProfileType.wireguard,
    suggestedName: base.isEmpty ? 'WireGuard tunnel' : base,
    config: out.toString(),
    endpoints: endpoints,
    warnings: warnings,
    sourceFileName: fileName,
  );
}
