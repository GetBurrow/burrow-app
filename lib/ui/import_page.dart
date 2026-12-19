import 'package:desktop_drop/desktop_drop.dart';
import 'package:material_ui/material_ui.dart';

import 'import_flow.dart';
import 'theme.dart';

class ImportPage extends StatefulWidget {
  const ImportPage({super.key});

  @override
  State<ImportPage> createState() => _ImportPageState();
}

class _ImportPageState extends State<ImportPage> {
  bool _hover = false;

  Future<void> _import(List<String> paths) async {
    if (paths.isEmpty) return;
    final p = await importPaths(context, paths);
    if (p != null && mounted) Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Import Profile')),
    body: Padding(
      padding: const EdgeInsets.all(20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Text(
            'Upload File',
            style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
          ),
          const SizedBox(height: 4),
          const Text(
            'OpenVPN profiles (.ovpn) and WireGuard tunnels (.conf). Certificates and keys '
            'referenced by the profile are read from the same folder and stored with it.',
            style: TextStyle(color: BurrowColors.muted, fontSize: 13),
          ),
          const SizedBox(height: 16),
          Expanded(
            child: DropTarget(
              enable: ModalRoute.of(context)?.isCurrent ?? true,
              onDragEntered: (_) => setState(() => _hover = true),
              onDragExited: (_) => setState(() => _hover = false),
              onDragDone: (d) {
                setState(() => _hover = false);
                _import([for (final f in d.files) f.path]);
              },
              child: CustomPaint(
                painter: _DashedBorder(
                  color: _hover ? BurrowColors.moss : const Color(0xFFB8BEC7),
                ),
                child: Container(
                  color: _hover
                      ? BurrowColors.moss.withValues(alpha: 0.06)
                      : Colors.white,
                  alignment: Alignment.center,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.upload_file_outlined,
                        size: 48,
                        color: _hover ? BurrowColors.moss : BurrowColors.muted,
                      ),
                      const SizedBox(height: 12),
                      const Text(
                        'Drag and drop a profile here',
                        style: TextStyle(fontSize: 15),
                      ),
                      const SizedBox(height: 4),
                      const Text(
                        'or',
                        style: TextStyle(color: BurrowColors.muted),
                      ),
                      const SizedBox(height: 10),
                      FilledButton(
                        onPressed: () async =>
                            _import(await pickProfileFiles()),
                        child: const Text('Browse'),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    ),
  );
}

class _DashedBorder extends CustomPainter {
  _DashedBorder({required this.color});
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..strokeWidth = 1.5
      ..style = PaintingStyle.stroke;
    final rrect = RRect.fromRectAndRadius(
      Offset.zero & size,
      const Radius.circular(8),
    );
    final path = Path()..addRRect(rrect);
    for (final m in path.computeMetrics()) {
      for (var d = 0.0; d < m.length; d += 12) {
        canvas.drawPath(m.extractPath(d, d + 6), paint);
      }
    }
  }

  @override
  bool shouldRepaint(_DashedBorder old) => old.color != color;
}
