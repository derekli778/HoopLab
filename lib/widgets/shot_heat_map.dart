import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:hooplab/utils/court_map.dart';
import 'package:hooplab/widgets/half_court.dart';

/// A shot map: every located attempt drawn on a half court — green for a make,
/// red for a miss — at the spot on the floor it was taken from.
///
/// The spots come from [CourtProjection], which reads a shot's release point in
/// the frame back onto the court using the one recording angle HoopLab
/// prescribes. They are estimates: good for seeing *where* a player shoots
/// from, not for measuring a shot's distance. Attempts whose geometry could not
/// be placed are counted under the map rather than dropped silently.
class ShotHeatMap extends StatelessWidget {
  final CourtShotMap map;

  /// The corner the footage was filmed from (see [CourtSide]).
  final CourtSide cameraSide;

  const ShotHeatMap({
    super.key,
    required this.map,
    this.cameraSide = CourtSide.left,
  });

  @override
  Widget build(BuildContext context) =>
      // A half court is nearly square, so cap how wide it grows: given a
      // landscape sheet or a tablet it would otherwise be taller than the
      // screen.
      Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: _map(context),
        ),
      );

  Widget _map(BuildContext context) {
    final theme = Theme.of(context);
    final muted = theme.colorScheme.onSurface.withValues(alpha: 0.5);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        AspectRatio(
          aspectRatio: HalfCourt.width / HalfCourt.length,
          child: DecoratedBox(
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(12),
              border: Border.all(
                color: theme.colorScheme.onSurface.withValues(alpha: 0.12),
              ),
            ),
            child: Stack(
              fit: StackFit.expand,
              children: [
                CustomPaint(
                  painter: _ShotMapPainter(
                    shots: map.shots,
                    style: HalfCourtStyle.of(context),
                    cameraSide: cameraSide,
                  ),
                ),
                if (map.isEmpty)
                  Center(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 24),
                      child: Text(
                        'No shot locations recorded',
                        textAlign: TextAlign.center,
                        style: theme.textTheme.bodySmall?.copyWith(color: muted),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
        if (map.unlocated > 0) ...[
          const SizedBox(height: 6),
          Text(
            map.isEmpty
                ? '${map.unlocated} shot${map.unlocated == 1 ? '' : 's'} '
                    'could not be placed on the court'
                : '${map.unlocated} of ${map.total} shots could not be placed',
            style: theme.textTheme.bodySmall?.copyWith(fontSize: 11, color: muted),
          ),
        ],
      ],
    );
  }
}

/// Make/miss key for a [ShotHeatMap], so both summaries label the dots the same
/// way.
class ShotMapLegend extends StatelessWidget {
  const ShotMapLegend({super.key});

  @override
  Widget build(BuildContext context) => const Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          _LegendDot(color: Colors.green, label: 'Make'),
          SizedBox(width: 12),
          _LegendDot(color: Colors.red, label: 'Miss'),
        ],
      );
}

class _LegendDot extends StatelessWidget {
  final Color color;
  final String label;

  const _LegendDot({required this.color, required this.label});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 10,
          height: 10,
          decoration: BoxDecoration(color: color, shape: BoxShape.circle),
        ),
        const SizedBox(width: 4),
        Text(
          label,
          style: TextStyle(
            fontSize: 11,
            color: cs.onSurface.withValues(alpha: 0.6),
          ),
        ),
      ],
    );
  }
}

class _ShotMapPainter extends CustomPainter {
  final List<CourtShot> shots;
  final HalfCourtStyle style;
  final CourtSide cameraSide;

  _ShotMapPainter({
    required this.shots,
    required this.style,
    required this.cameraSide,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final court = CourtCanvas.fit(size);
    paintHalfCourt(canvas, court, style, cameraSide: cameraSide);

    // Roughly a player's footprint on the floor, so clusters read as clusters
    // without a single shot swamping the paint.
    final radius = math.max(court.px(1.2), 3.0);
    final glow = Paint()..maskFilter = MaskFilter.blur(BlurStyle.normal, radius);

    for (final shot in shots) {
      final at = court.toCanvas(shot.spot);
      final color = shot.made ? Colors.green : Colors.red;
      canvas.drawCircle(
        at,
        radius * 1.6,
        glow..color = color.withValues(alpha: 0.22),
      );
      canvas.drawCircle(at, radius, Paint()..color = color.withValues(alpha: 0.65));
      canvas.drawCircle(
        at,
        radius,
        Paint()
          ..color = color
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.4,
      );
    }
  }

  @override
  bool shouldRepaint(_ShotMapPainter old) =>
      old.shots != shots ||
      old.cameraSide != cameraSide ||
      old.style != style;
}
