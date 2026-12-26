import 'dart:ui';

import 'package:hooplab/models/clip.dart';

/// Picks the single rim the app should track when several are visible.
///
/// A frame can contain more than one hoop — adjacent courts, a wall of rims in
/// a gym, a backboard reflected in glass. Rather than guess (or, worse, average
/// them together), HoopLab locks onto the hoop the user has framed: the rim
/// whose bounding-box centre sits closest to [frameCenter]. The live view tells
/// the user to centre the rim they're shooting at, so "closest to the middle"
/// reliably means "the one they care about".
///
/// [frameCenter] must be in the same coordinate space as the detections'
/// bounding boxes (pixels for the live camera feed). Non-rim detections are
/// ignored. Returns null when no rim is present.
Detection? centerMostRim(Iterable<Detection> detections, Offset frameCenter) {
  Detection? best;
  var bestDistance = double.infinity;
  for (final d in detections) {
    if (!d.isRim) continue;
    final distance = (d.center - frameCenter).distanceSquared;
    if (distance < bestDistance) {
      bestDistance = distance;
      best = d;
    }
  }
  return best;
}

/// Tunables for [RimLock].
class RimLockConfig {
  /// How far the locked rim may move between sightings, as a multiple of its
  /// own width. A detection further than this is a *different* hoop.
  final double gateFactor;

  /// Give up on the locked rim after this long without seeing it, and allow a
  /// new one to be chosen.
  final double reacquireSeconds;

  /// Weight of the new observation in the smoothed rim box (exponential
  /// smoothing keeps the opening stable frame to frame).
  final double smoothing;

  const RimLockConfig({
    this.gateFactor = 1.2,
    this.reacquireSeconds = 1.5,
    this.smoothing = 0.3,
  });
}

/// Holds onto **one** hoop across frames.
///
/// [centerMostRim] answers "which rim is centred *right now*", which is the
/// right question on a single frame but the wrong one over time: a single
/// dropped detection lets a neighbouring hoop become the most central one, the
/// tracked rim lurches across the frame, and every distance the shot tracker
/// measures jumps with it. [RimLock] picks the centre-most rim once and then
/// keeps following *that* rim — accepting only detections near where it already
/// is — until it has been missing long enough to be genuinely gone.
class RimLock {
  final RimLockConfig config;

  RimLock({this.config = const RimLockConfig()});

  BoundingBox? _box;
  double? _lastSeen;

  /// Smoothed opening of the locked rim, or null before one is acquired.
  BoundingBox? get box => _box;

  Offset? get center => _box?.toRect().center;

  /// Width of the locked rim, clamped away from zero so it is safe to divide by.
  double get width => (_box?.width.abs() ?? 60).clamp(10.0, 100000.0);

  void reset() {
    _box = null;
    _lastSeen = null;
  }

  /// Feed one frame's detections. Returns the smoothed rim opening, which
  /// persists through frames where the rim was not detected.
  ///
  /// With [frameCenter] given, a *new* lock goes to the rim nearest the middle
  /// of the frame (the hoop the user framed); without it, to the most confident
  /// rim. An existing lock is only handed over once the rim has been missing for
  /// [RimLockConfig.reacquireSeconds].
  BoundingBox? update(
    List<Detection> detections,
    double time, {
    Offset? frameCenter,
  }) {
    final seen = _lastSeen;
    if (seen != null && time - seen > config.reacquireSeconds) reset();

    final rims = [for (final d in detections) if (d.isRim) d];
    if (rims.isEmpty) return _box;

    final current = _box;
    Detection? chosen;
    if (current == null) {
      chosen = frameCenter != null
          ? centerMostRim(rims, frameCenter)
          : rims.reduce((a, b) => a.confidence >= b.confidence ? a : b);
    } else {
      // Stay on the locked hoop: accept only a detection close to where it
      // already is, so a second hoop in frame can never steal the lock.
      final anchor = current.toRect().center;
      final gate = current.width.abs().clamp(10.0, 100000.0) * config.gateFactor;
      var bestDistance = double.infinity;
      for (final r in rims) {
        final d = (r.center - anchor).distance;
        if (d < bestDistance) {
          bestDistance = d;
          chosen = r;
        }
      }
      if (bestDistance > gate) chosen = null; // the locked rim isn't in view
    }
    if (chosen == null) return _box;

    final k = config.smoothing;
    _box = current == null
        ? BoundingBox(
            x1: chosen.bbox.x1,
            y1: chosen.bbox.y1,
            x2: chosen.bbox.x2,
            y2: chosen.bbox.y2,
          )
        : BoundingBox(
            x1: current.x1 * (1 - k) + chosen.bbox.x1 * k,
            y1: current.y1 * (1 - k) + chosen.bbox.y1 * k,
            x2: current.x2 * (1 - k) + chosen.bbox.x2 * k,
            y2: current.y2 * (1 - k) + chosen.bbox.y2 * k,
          );
    _lastSeen = time;
    return _box;
  }
}
