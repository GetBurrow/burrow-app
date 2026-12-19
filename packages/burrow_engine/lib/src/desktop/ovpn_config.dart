/// Turns the app-supplied `.ovpn` into the per-session config we hand to
/// OpenVPN: strips directives that could run code, write files or fight our
/// management setup, and appends the management directives.
library;

import 'dart:convert';

import 'management_client.dart' show quoteManagementArg;

enum DesktopPlatform { windows, linux }

/// Directives removed from the server-supplied config. Anything that runs
/// scripts or plugins, writes files, changes identity/process state, or that
/// the engine sets itself. The Linux root helper enforces a stricter
/// allow-list independently (see packaging/linux/burrow-helper).
const strippedDirectives = <String>{
  // Our own management / credential handling.
  'management', 'management-query-passwords', 'management-hold',
  'management-client', 'management-client-auth', 'management-client-user',
  'management-client-group', 'management-forget-disconnect',
  'management-signal', 'management-up-down', 'management-log-cache',
  'management-query-proxy', 'management-query-remote',
  'management-external-key', 'management-external-cert',
  'auth-user-pass', 'auth-retry', 'auth-nocache', 'askpass',
  // Script hooks and code loading.
  'up', 'down', 'down-pre', 'up-restart', 'up-delay', 'route-up',
  'route-pre-down', 'ipchange', 'tls-verify', 'auth-user-pass-verify',
  'client-connect', 'client-disconnect', 'learn-address', 'script-security',
  'plugin', 'iproute', 'setenv', 'setenv-safe', 'tls-export-cert',
  // File writes / process state.
  'log', 'log-append', 'status', 'status-version', 'writepid', 'daemon',
  'syslog', 'cd', 'chroot', 'user', 'group', 'config', 'tmp-dir', 'mlock',
  'replay-persist', 'ifconfig-pool-persist', 'client-config-dir', 'genkey',
  'mktun', 'rmtun', 'service', 'msg-channel', 'dev-node',
  // Re-added by the engine where appropriate.
  'block-outside-dns', 'windows-driver',
};

/// Inline blocks whose contents are opaque data (certs/keys).
const _opaqueBlocks = <String>{
  'ca',
  'cert',
  'key',
  'tls-auth',
  'tls-crypt',
  'tls-crypt-v2',
  'secret',
  'extra-certs',
  'pkcs12',
  'crl-verify',
  'dh',
  'http-proxy-user-pass',
  'peer-fingerprint',
};

class SessionConfig {
  SessionConfig(this.text, this.removed);

  /// Final config text.
  final String text;

  /// Directive names that were dropped from the input (for diagnostics).
  final List<String> removed;
}

/// Returns the directive name of a config line (without leading `--`), or
/// null for blank lines / comments.
String? directiveOf(String line) {
  final t = line.trim();
  if (t.isEmpty || t.startsWith('#') || t.startsWith(';')) return null;
  var name = t.split(RegExp(r'\s+')).first;
  if (name.startsWith('--')) name = name.substring(2);
  return name.toLowerCase();
}

SessionConfig buildSessionConfig(
  String base, {
  required DesktopPlatform platform,
  required int managementPort,
  required String managementPasswordFile,
  required bool killSwitch,
}) {
  final out = StringBuffer();
  final removed = <String>[];
  String? opaque;
  var sawDev = false;
  var needsAuth = false;

  for (final line in const LineSplitter().convert(base)) {
    final trimmed = line.trim();
    if (opaque != null) {
      out.writeln(line);
      if (trimmed.toLowerCase() == '</$opaque>') opaque = null;
      continue;
    }
    final open = RegExp(r'^<([a-z0-9-]+)>$').firstMatch(trimmed.toLowerCase());
    if (open != null && _opaqueBlocks.contains(open.group(1))) {
      opaque = open.group(1);
      out.writeln(line);
      continue;
    }
    final name = directiveOf(line);
    if (name == null) {
      out.writeln(line);
      continue;
    }
    if (name == 'auth-user-pass') needsAuth = true;
    if (strippedDirectives.contains(name)) {
      removed.add(name);
      continue;
    }
    if (name == 'dev') sawDev = true;
    out.writeln(line);
  }
  if (opaque != null) {
    throw FormatException('Unterminated <$opaque> block in config');
  }

  out
    ..writeln()
    ..writeln('# ---- added by Burrow (do not edit) ----');
  if (!sawDev) out.writeln('dev tun');
  out
    ..writeln(
      'management 127.0.0.1 $managementPort '
      '${quoteManagementArg(managementPasswordFile)}',
    )
    ..writeln('management-query-passwords')
    ..writeln('management-hold');
  if (needsAuth) {
    // Only profiles that ask for a username/password get one. Credentials
    // come over the management socket (OpenVPN keeps them in memory for
    // reconnects); fail fast on rejection instead of re-prompting.
    out
      ..writeln('auth-user-pass')
      ..writeln('auth-retry none');
  }
  if (platform == DesktopPlatform.windows) {
    // Blocks DNS on non-tunnel interfaces via WFP (handled by the
    // interactive service) to prevent DNS leaks.
    out.writeln('block-outside-dns');
  }
  if (killSwitch) {
    // Keep the tun device and its routes during reconnects so traffic is
    // black-holed instead of leaking to the physical interface.
    out
      ..writeln('persist-tun')
      ..writeln('persist-key');
  }
  return SessionConfig(out.toString(), removed);
}

/// Which Windows driver a profile needs.
enum WindowsDriver {
  /// ovpn-dco (OpenVPN 2.6 default): kernel data channel, tun only, AEAD
  /// ciphers, no compression or fragmentation.
  dco,

  /// tap-windows6: everything else (compression, `fragment`, `dev tap`,
  /// static-key `secret` profiles, CBC-only servers).
  tap,
}

/// Decides statically whether [config] can run on ovpn-dco. OpenVPN 2.6
/// silently disables DCO for these options and would then look for a
/// tap-windows6 adapter, so the engine picks the adapter up front.
WindowsDriver windowsDriverFor(String config) {
  String? opaque;
  String? dataCiphers;
  String? cipher;
  for (final line in const LineSplitter().convert(config)) {
    final t = line.trim();
    if (opaque != null) {
      if (t.toLowerCase() == '</$opaque>') opaque = null;
      continue;
    }
    final open = RegExp(r'^<([a-z0-9-]+)>$').firstMatch(t.toLowerCase());
    if (open != null) {
      if (open.group(1) == 'secret') return WindowsDriver.tap;
      opaque = open.group(1);
      continue;
    }
    final name = directiveOf(line);
    if (name == null) continue;
    final args = t.split(RegExp(r'\s+')).skip(1).toList();
    switch (name) {
      case 'comp-lzo' || 'compress' || 'fragment' || 'disable-dco' || 'secret':
        return WindowsDriver.tap;
      case 'dev' || 'dev-type':
        if (args.isNotEmpty && args.first.toLowerCase().startsWith('tap')) {
          return WindowsDriver.tap;
        }
      case 'data-ciphers' || 'ncp-ciphers':
        dataCiphers = args.join(' ');
      case 'cipher':
        cipher = args.isEmpty ? null : args.first;
      case 'data-ciphers-fallback':
        if (args.isNotEmpty && !_isAead(args.first)) return WindowsDriver.tap;
    }
  }
  if (dataCiphers != null &&
      !dataCiphers.split(':').any((c) => _isAead(c.trim()))) {
    return WindowsDriver.tap;
  }
  // A CBC `cipher` without `data-ciphers` is only a fallback for servers
  // that can't negotiate; 2.6 still offers AES-GCM first, so DCO works with
  // any 2.4+ server.
  if (cipher != null && cipher.toLowerCase() == 'none') {
    return WindowsDriver.tap;
  }
  return WindowsDriver.dco;
}

bool _isAead(String cipher) {
  final c = cipher.toUpperCase();
  return c.endsWith('-GCM') || c == 'CHACHA20-POLY1305';
}
