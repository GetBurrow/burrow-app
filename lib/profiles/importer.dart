import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'import_result.dart';
import 'ovpn_import.dart';
import 'wg_import.dart';

/// Extensions Burrow opens (file picker, drag and drop, "Open with").
const profileExtensions = ['ovpn', 'conf'];

/// Parses [text] as WireGuard or OpenVPN, by content rather than extension
/// (both formats turn up as `.conf`).
ImportResult importProfileText(
  String text, {
  required String fileName,
  String? sourceDir,
}) {
  if (looksLikeWireGuard(text)) {
    return importWireGuard(text, fileName: fileName);
  }
  return importOvpn(
    text,
    fileName: fileName,
    sourceDir: sourceDir,
    readFile: (path) {
      try {
        final f = File(path);
        if (!f.existsSync() || f.lengthSync() > maxProfileBytes) return null;
        return f.readAsBytesSync();
      } catch (_) {
        return null;
      }
    },
  );
}

Future<ImportResult> importProfileFile(String path) async {
  final f = File(path);
  if (!f.existsSync()) throw ImportException('$path does not exist.');
  if (await f.length() > maxProfileBytes) {
    throw const ImportException('This file is too large to be a VPN profile.');
  }
  final bytes = await f.readAsBytes();
  String text;
  try {
    text = utf8.decode(bytes);
  } on FormatException {
    // Older profiles are often Windows-1252; Latin-1 keeps every byte.
    text = latin1.decode(bytes);
  }
  return importProfileText(
    text,
    fileName: p.basename(path),
    sourceDir: p.dirname(path),
  );
}
