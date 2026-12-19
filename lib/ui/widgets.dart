/// Small desktop-style building blocks shared by the pages.
library;

import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import 'theme.dart';

/// Flat on/off toggle used on profile cards.
class VpnToggle extends StatelessWidget {
  const VpnToggle({
    super.key,
    required this.on,
    required this.busy,
    this.onChanged,
  });
  final bool on;
  final bool busy;
  final VoidCallback? onChanged;

  @override
  Widget build(BuildContext context) {
    final track = on
        ? BurrowColors.moss
        : (busy ? BurrowColors.amber : const Color(0xFFC5CAD1));
    return Semantics(
      toggled: on,
      button: true,
      child: MouseRegion(
        cursor: onChanged == null
            ? SystemMouseCursors.basic
            : SystemMouseCursors.click,
        child: GestureDetector(
          onTap: onChanged,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 180),
            width: 52,
            height: 28,
            padding: const EdgeInsets.all(3),
            decoration: BoxDecoration(
              color: onChanged == null ? track.withValues(alpha: 0.5) : track,
              borderRadius: BorderRadius.circular(14),
            ),
            child: AnimatedAlign(
              duration: const Duration(milliseconds: 180),
              curve: Curves.easeOut,
              alignment: on || busy
                  ? Alignment.centerRight
                  : Alignment.centerLeft,
              child: Container(
                width: 22,
                height: 22,
                decoration: const BoxDecoration(
                  color: Colors.white,
                  shape: BoxShape.circle,
                ),
                alignment: Alignment.center,
                child: busy
                    ? const SizedBox(
                        width: 12,
                        height: 12,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: BurrowColors.amber,
                        ),
                      )
                    : null,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Small caps label above a section or value.
class Caption extends StatelessWidget {
  const Caption(this.text, {super.key, this.color});
  final String text;
  final Color? color;

  @override
  Widget build(BuildContext context) => Text(
    text.toUpperCase(),
    style: TextStyle(
      fontSize: 11,
      letterSpacing: 0.8,
      fontWeight: FontWeight.w600,
      color: color ?? BurrowColors.muted,
    ),
  );
}

/// Label + value pair in a details grid.
class Fact extends StatelessWidget {
  const Fact(this.label, this.value, {super.key, this.width = 180});
  final String label;
  final String value;
  final double width;

  @override
  Widget build(BuildContext context) => SizedBox(
    width: width,
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Caption(label),
        const SizedBox(height: 3),
        SelectableText(value, style: const TextStyle(fontSize: 14)),
      ],
    ),
  );
}

/// Bytes-per-second history drawn as two filled lines (in and out).
class TrafficChart extends StatelessWidget {
  const TrafficChart({
    super.key,
    required this.incoming,
    required this.outgoing,
  });
  final List<double> incoming;
  final List<double> outgoing;

  @override
  Widget build(BuildContext context) => CustomPaint(
    painter: _ChartPainter(incoming, outgoing),
    size: const Size(double.infinity, 90),
  );
}

class _ChartPainter extends CustomPainter {
  _ChartPainter(this.a, this.b);
  final List<double> a;
  final List<double> b;

  @override
  void paint(Canvas canvas, Size size) {
    final grid = Paint()
      ..color = BurrowColors.line
      ..strokeWidth = 1;
    for (var i = 1; i < 4; i++) {
      final y = size.height * i / 4;
      canvas.drawLine(Offset(0, y), Offset(size.width, y), grid);
    }
    final max = [...a, ...b, 1.0].reduce(math.max) * 1.15;
    void series(List<double> v, Color c) {
      if (v.length < 2) return;
      final step = size.width / (v.length - 1);
      final path = Path();
      for (var i = 0; i < v.length; i++) {
        final p = Offset(i * step, size.height - v[i] / max * size.height);
        i == 0 ? path.moveTo(p.dx, p.dy) : path.lineTo(p.dx, p.dy);
      }
      final fill = Path.from(path)
        ..lineTo(size.width, size.height)
        ..lineTo(0, size.height)
        ..close();
      canvas
        ..drawPath(fill, Paint()..color = c.withValues(alpha: 0.12))
        ..drawPath(
          path,
          Paint()
            ..color = c
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1.6,
        );
    }

    series(b, const Color(0xFF4A7FC1));
    series(a, BurrowColors.moss);
  }

  @override
  bool shouldRepaint(_ChartPainter old) => true;
}
