import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:hooplab/utils/court_map.dart';

/// Maps court feet (see [HalfCourt]) onto a canvas, with the baseline and rim at
/// the top and the half-court line at the bottom — the same orientation as the
/// setup diagram in `RecordingAngleGuide`, so the two read the same way round.
class CourtCanvas {
  /// Pixels per foot.
  final double scale;

  /// Canvas position of court (0, 0): the middle of the baseline.
  final Offset origin;

  const CourtCanvas({required this.scale, required this.origin});

  /// Fit the 50 ft × 47 ft half court inside [size], centred, leaving [padding]
  /// around it for markings that sit on the lines.
  factory CourtCanvas.fit(Size size, {double padding = 6}) {
    final w = math.max(size.width - padding * 2, 1.0);
    final h = math.max(size.height - padding * 2, 1.0);
    final scale = math.min(w / HalfCourt.width, h / HalfCourt.length);
    final courtWidth = HalfCourt.width * scale;
    final courtHeight = HalfCourt.length * scale;
    return CourtCanvas(
      scale: scale,
      origin: Offset(
        padding + (w - courtWidth) / 2 + courtWidth / 2,
        padding + (h - courtHeight) / 2,
      ),
    );
  }

  Offset toCanvas(Offset courtSpot) => Offset(
        origin.dx + courtSpot.dx * scale,
        origin.dy + courtSpot.dy * scale,
      );

  /// Feet → pixels, for radii and line lengths.
  double px(double feet) => feet * scale;

  /// The floor's rectangle on the canvas.
  Rect get courtRect => Rect.fromPoints(
        toCanvas(const Offset(-HalfCourt.width / 2, 0)),
        toCanvas(const Offset(HalfCourt.width / 2, HalfCourt.length)),
      );

  Rect circleAt(Offset courtSpot, double radiusFeet) =>
      Rect.fromCircle(center: toCanvas(courtSpot), radius: px(radiusFeet));
}

/// Colours for [paintHalfCourt], so the court sits in whatever surface it is
/// drawn on (a card in the summary, a dark camera overlay, …).
class HalfCourtStyle {
  final Color floor;
  final Color line;
  final Color lane;
  final Color rim;
  final Color camera;

  const HalfCourtStyle({
    required this.floor,
    required this.line,
    required this.lane,
    required this.rim,
    required this.camera,
  });

  /// Court that reads as part of a themed surface.
  factory HalfCourtStyle.of(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return HalfCourtStyle(
      floor: cs.surfaceContainerHighest.withValues(alpha: 0.45),
      line: cs.onSurface.withValues(alpha: 0.45),
      lane: cs.primary.withValues(alpha: 0.10),
      rim: Colors.orange,
      camera: cs.onSurface.withValues(alpha: 0.30),
    );
  }

  @override
  bool operator ==(Object other) =>
      other is HalfCourtStyle &&
      other.floor == floor &&
      other.line == line &&
      other.lane == lane &&
      other.rim == rim &&
      other.camera == camera;

  @override
  int get hashCode => Object.hash(floor, line, lane, rim, camera);
}

/// Draws a half court — floor, sidelines and baseline, the key/paint, the
/// free-throw line and circle, the restricted-area arc, the three-point line,
/// the backboard and rim, and the near half of the centre circle.
///
/// Everything is laid out from the real dimensions in [HalfCourt] and scaled by
/// [c], so the markings stay in proportion at any size.
void paintHalfCourt(
  Canvas canvas,
  CourtCanvas c,
  HalfCourtStyle style, {
  /// Mark the corner the footage is filmed from.
  bool showCamera = true,
  CourtSide cameraSide = CourtSide.left,
}) {
  final stroke = math.max(c.px(0.22), 1.0);
  final line = Paint()
    ..color = style.line
    ..style = PaintingStyle.stroke
    ..strokeWidth = stroke;
  final thinLine = Paint()
    ..color = style.line.withValues(alpha: style.line.a * 0.7)
    ..style = PaintingStyle.stroke
    ..strokeWidth = math.max(stroke * 0.8, 0.8);

  // Floor.
  final court = c.courtRect;
  canvas.drawRRect(
    RRect.fromRectAndRadius(court, Radius.circular(c.px(1))),
    Paint()..color = style.floor,
  );

  // The key / paint, from the baseline out to the free-throw line.
  final lane = Rect.fromPoints(
    c.toCanvas(const Offset(-HalfCourt.laneWidth / 2, 0)),
    c.toCanvas(
      const Offset(HalfCourt.laneWidth / 2, HalfCourt.freeThrowFromBaseline),
    ),
  );
  canvas.drawRect(lane, Paint()..color = style.lane);
  canvas.drawRect(lane, line);

  // Free-throw circle: solid on the far side of the line, dashed where it runs
  // back through the paint, as it is painted on a real floor.
  final ftCircle = c.circleAt(
    const Offset(0, HalfCourt.freeThrowFromBaseline),
    HalfCourt.freeThrowCircleRadius,
  );
  canvas.drawArc(ftCircle, 0, math.pi, false, line);
  _drawDashed(
    canvas,
    Path()..addArc(ftCircle, math.pi, math.pi),
    thinLine,
    dash: c.px(1.2),
    gap: c.px(0.9),
  );

  // Restricted-area arc under the basket.
  canvas.drawArc(
    c.circleAt(HalfCourt.rim, HalfCourt.restrictedAreaRadius),
    0,
    math.pi,
    false,
    thinLine,
  );

  // Three-point line: straight segments up the corners, then the arc around the
  // rim between them.
  for (final sign in const [-1.0, 1.0]) {
    canvas.drawLine(
      c.toCanvas(Offset(sign * HalfCourt.threePointCornerX, 0)),
      c.toCanvas(
        Offset(sign * HalfCourt.threePointCornerX, HalfCourt.threePointCornerY),
      ),
      line,
    );
  }
  canvas.drawArc(
    c.circleAt(HalfCourt.rim, HalfCourt.threePointRadius),
    threePointBreakAngle,
    math.pi - threePointBreakAngle * 2,
    false,
    line,
  );

  // Centre circle — only its near half is on this side of the floor.
  canvas.drawArc(
    c.circleAt(
      const Offset(0, HalfCourt.length),
      HalfCourt.centerCircleRadius,
    ),
    math.pi,
    math.pi,
    false,
    thinLine,
  );

  // Court outline, with the half-court line picked out along the bottom.
  canvas.drawRRect(
    RRect.fromRectAndRadius(court, Radius.circular(c.px(1))),
    line,
  );
  canvas.drawLine(
    c.toCanvas(const Offset(-HalfCourt.width / 2, HalfCourt.length)),
    c.toCanvas(const Offset(HalfCourt.width / 2, HalfCourt.length)),
    Paint()
      ..color = style.line
      ..strokeWidth = stroke * 1.4,
  );

  // Backboard, the neck out to the rim, and the rim itself.
  final rimPaint = Paint()
    ..color = style.rim
    ..style = PaintingStyle.stroke
    ..strokeWidth = math.max(stroke, 1.2);
  canvas.drawLine(
    c.toCanvas(const Offset(
      -HalfCourt.backboardWidth / 2,
      HalfCourt.backboardFromBaseline,
    )),
    c.toCanvas(const Offset(
      HalfCourt.backboardWidth / 2,
      HalfCourt.backboardFromBaseline,
    )),
    Paint()
      ..color = style.rim
      ..strokeWidth = math.max(stroke * 1.5, 1.5)
      ..strokeCap = StrokeCap.round,
  );
  canvas.drawLine(
    c.toCanvas(const Offset(0, HalfCourt.backboardFromBaseline)),
    c.toCanvas(const Offset(0, HalfCourt.rimFromBaseline)),
    rimPaint,
  );
  canvas.drawCircle(
    c.toCanvas(HalfCourt.rim),
    math.max(c.px(HalfCourt.rimDiameter / 2), 2.5),
    rimPaint,
  );

  if (showCamera) {
    _drawCamera(canvas, c, style, cameraSide);
  }
}

/// A small marker on the corner the phone films from, aimed at the rim — the
/// anchor every mapped shot is measured from.
void _drawCamera(
  Canvas canvas,
  CourtCanvas c,
  HalfCourtStyle style,
  CourtSide side,
) {
  // Nudged a couple of feet inside the corner it stands on, so the marker sits
  // fully on the floor instead of hanging off the corner it points from.
  final corner = CourtProjection(side: side).cameraSpot;
  final at = c.toCanvas(Offset(
    corner.dx + (side == CourtSide.left ? 2.5 : -2.5),
    corner.dy - 2.5,
  ));
  final rim = c.toCanvas(HalfCourt.rim);
  final toRim = rim - at;
  final len = toRim.distance;
  if (len <= 0) return;
  final unit = toRim / len;
  final normal = Offset(-unit.dy, unit.dx);
  final size = math.max(c.px(2.2), 4.0);

  final cone = Path()
    ..moveTo(at.dx + unit.dx * size * 1.8, at.dy + unit.dy * size * 1.8)
    ..lineTo(at.dx + normal.dx * size * 0.8, at.dy + normal.dy * size * 0.8)
    ..lineTo(at.dx - normal.dx * size * 0.8, at.dy - normal.dy * size * 0.8)
    ..close();
  canvas.drawPath(cone, Paint()..color = style.camera);
  canvas.drawCircle(at, size * 0.7, Paint()..color = style.camera);
}

/// Stroke [path] as a dashed line.
void _drawDashed(
  Canvas canvas,
  Path path,
  Paint paint, {
  required double dash,
  required double gap,
}) {
  if (dash <= 0 || gap <= 0) {
    canvas.drawPath(path, paint);
    return;
  }
  for (final metric in path.computeMetrics()) {
    var at = 0.0;
    while (at < metric.length) {
      final next = math.min(at + dash, metric.length);
      canvas.drawPath(metric.extractPath(at, next), paint);
      at = next + gap;
    }
  }
}
