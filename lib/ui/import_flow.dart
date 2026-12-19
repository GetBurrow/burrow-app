import 'package:file_selector/file_selector.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../profiles/import_result.dart';
import '../profiles/importer.dart';
import '../profiles/profile.dart';
import '../services.dart';
import 'dialogs.dart';

Future<List<String>> pickProfileFiles() async {
  final files = await openFiles(
    acceptedTypeGroups: const [
      XTypeGroup(
        label: 'VPN profiles (*.ovpn, *.conf)',
        extensions: profileExtensions,
      ),
      XTypeGroup(label: 'All files', extensions: ['*']),
    ],
  );
  return [for (final f in files) f.path];
}

/// Parses, reviews and saves each file. Returns the last imported profile.
Future<Profile?> importPaths(BuildContext context, List<String> paths) async {
  final services = Services.of(context);
  Profile? last;
  for (final path in paths) {
    ImportResult result;
    try {
      result = await importProfileFile(path);
    } on ImportException catch (e) {
      if (!context.mounted) return last;
      await _error(context, p.basename(path), e.message);
      continue;
    } catch (e) {
      if (!context.mounted) return last;
      await _error(
        context,
        p.basename(path),
        'The file could not be read ($e).',
      );
      continue;
    }
    if (!context.mounted) return last;
    final decision = await showImportReview(context, result);
    if (decision == null) continue;
    last = await services.store.add(
      result,
      name: decision.name.isEmpty ? result.suggestedName : decision.name,
      savePassword: decision.savePassword,
    );
  }
  return last;
}

Future<void> _error(BuildContext context, String file, String message) =>
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Could not import $file'),
        content: SizedBox(width: 380, child: Text(message)),
        actions: [
          FilledButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('OK'),
          ),
        ],
      ),
    );
