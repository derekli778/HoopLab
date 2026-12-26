import 'dart:ui';

import 'package:hooplab/models/clip.dart';

/// Tunables for [BallTracker].
class BallTrackerConfig {
  /// How far the ball is allowed to jump away from its predicted position in a
  /// single frame, expressed in rim widths per 1/30 s. A shot travels roughly
  /// half a rim width per frame at 30 fps, so this is generous — its job is to
  /// reject a *different* ball on the other side of the court, not to model
  /// basketball physics.
  final double gateRimWidthsPerFrame;

  /// Keep coasting on the last velocity for this long after the ball was last
  /// seen. Beyond it the track is dropped and the next ball seen re-seeds it.
  final double coastSeconds;

  /// Weight of the newly measured velocity in the smoothed velocity estimate.
  final double velocitySmoothing;

  const BallTrackerConfig({
    this.gateRimWidthsPerFrame = 2.5,
    this.coastSeconds = 0.4,
    this.velocitySmoothing = 0.5,
  });
}

/// Follows a **single** basketball across frames.
///
/// The live view frequently sees more than one ball — other players on the
/// court, a rack of balls on the sideline, a ball in someone's hands behind the
/// shooter. Picking the highest-confidence ball independently on every frame (as
/// the tracker used to) makes the "ball" teleport between them, which by itself
/// fabricates approach-then-leave transitions and therefore phantom shots.
///
/// This tracker instead keeps one track: each frame it predicts where the ball
/// should be from its last position and velocity and accepts only a detection
/// within a gate around that prediction. When nothing matches it *coasts* for a
/// short while rather than snapping to another ball, and only after the coast
/// expires does it re-seed from the most confident ball in view.
class BallTracker {
  final BallTrackerConfig config;

  BallTracker({this.config = const BallTrackerConfig()});

  Offset? _position;
  Offset _velocity = Offset.zero;
  double? _lastSeen;

  /// Last measured (not predicted) ball position, or null if there is no track.
  Offset? get position => _position;

  /// Whether a track is currently established.
  bool get hasTrack => _position != null;

  void reset() {
    _position = null;
    _velocity = Offset.zero;
    _lastSeen = null;
  }

  /// Pick this frame's ball. [scale] is the tracked rim's width in the same
  /// pixel space as the detections — it sets how far the ball may plausibly
  /// move between frames. Returns null when no detection matches the track
  /// (the track is kept alive and coasting until [BallTrackerConfig.coastSeconds]
  /// elapses).
  Detection? update(
    List<Detection> detections,
    double time, {
    required double scale,
  }) {
    final balls = [for (final d in detections) if (d.isBall) d];
    final last = _lastSeen;

    // Drop a track we have not seen for a while so a genuinely new ball (or the
    // same ball reappearing elsewhere) can seed a fresh one.
    if (last != null && time - last > config.coastSeconds) reset();

    if (balls.isEmpty) return null;

    final anchor = _position;
    final seen = _lastSeen;
    if (anchor == null || seen == null) return _seed(balls, time);

    final dt = (time - seen).clamp(1 / 120, config.coastSeconds);
    final predicted = anchor + _velocity * dt;
    // Frame-rate independent: the allowance is per 1/30 s of elapsed time.
    final gate = (scale * config.gateRimWidthsPerFrame * (dt * 30))
        .clamp(scale * 1.0, scale * 10.0);

    Detection? best;
    var bestDistance = double.infinity;
    for (final b in balls) {
      final d = (b.center - predicted).distance;
      if (d < bestDistance) {
        bestDistance = d;
        best = b;
      }
    }
    if (best == null || bestDistance > gate) return null; // coast

    final measured = best.center;
    final instantaneous = (measured - anchor) / dt;
    _velocity = _velocity * (1 - config.velocitySmoothing) +
        instantaneous * config.velocitySmoothing;
    _position = measured;
    _lastSeen = time;
    return best;
  }

  Detection? _seed(List<Detection> balls, double time) {
    Detection? best;
    for (final b in balls) {
      if (best == null || b.confidence > best.confidence) best = b;
    }
    if (best == null) return null;
    _position = best.center;
    _velocity = Offset.zero;
    _lastSeen = time;
    return best;
  }
}
