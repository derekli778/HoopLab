import 'package:flutter/material.dart';

/// A centre framing target drawn over a camera feed.
///
/// HoopLab only ever tracks the rim nearest the middle of the frame — the hoop
/// the user has centred — so these corner brackets show the user where to put
/// it. Shared by every capture surface (live workout, recording) so the framing
/// guidance is identical across modes. When [active] is true (a rim is centred)
/// the brackets ease from white to green as live confirmation; in modes without
/// live detection (recording) it stays a neutral white framing guide.
class CenterRimReticle extends StatelessWidget {
  /// True once a rim is centred in the frame — turns the reticle green.
  final bool active;

  /// The reticle's side length as a fraction of the frame's shorter edge.
  final double sizeFraction;

  const CenterRimReticle({
    super.key,
    this.active = false,
    this.sizeFraction = 0.42,
  });

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      child: Center(
        child: LayoutBuilder(
          builder: (context, constraints) {
            // Size to the frame so it reads on any phone held in landscape.
            final side =
                (constraints.biggest.shortestSide * sizeFraction).clamp(130.0, 220.0);
            return TweenAnimationBuilder<double>(
              tween: Tween<double>(end: active ? 1.0 : 0.0),
              duration: const Duration(milliseconds: 220),
              builder: (_, t, __) => CustomPaint(
                size: Size(side, side),
                painter: _ReticlePainter(t: t),
              ),
            );
          },
        ),
      ),
    );
  }
}

class _ReticlePainter extends CustomPainter {
  /// 0 = searching (white), 1 = a rim is centred (green).
  final double t;
  _ReticlePainter({required this.t});

  @override
  void paint(Canvas canvas, Size size) {
    const pad = 3.0;
    final color = Color.lerp(Colors.white, const Color(0xFF69F0AE), t)!;
    final left = pad, top = pad;
    final right = size.width - pad, bottom = size.height - pad;
    final corner = size.width * 0.22;

    // Faint full outline so the target box reads even before it turns green.
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTRB(left, top, right, bottom),
        const Radius.circular(16),
      ),
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.5
        ..color = color.withValues(alpha: 0.25),
    );

    final shadow = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 5
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..color = Colors.black.withValues(alpha: 0.35);
    final bracket = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 3
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..color = color;

    void corner4(Path path) {
      canvas.drawPath(path, shadow);
      canvas.drawPath(path, bracket);
    }

    corner4(Path()
      ..moveTo(left, top + corner)
      ..lineTo(left, top)
      ..lineTo(left + corner, top));
    corner4(Path()
      ..moveTo(right - corner, top)
      ..lineTo(right, top)
      ..lineTo(right, top + corner));
    corner4(Path()
      ..moveTo(right, bottom - corner)
      ..lineTo(right, bottom)
      ..lineTo(right - corner, bottom));
    corner4(Path()
      ..moveTo(left + corner, bottom)
      ..lineTo(left, bottom)
      ..lineTo(left, bottom - corner));

    // Small centre dot marks the exact middle of the frame.
    final c = size.center(Offset.zero);
    canvas.drawCircle(c, 4, Paint()..color = Colors.black.withValues(alpha: 0.35));
    canvas.drawCircle(c, 3, Paint()..color = color);
  }

  @override
  bool shouldRepaint(_ReticlePainter old) => old.t != t;
}
