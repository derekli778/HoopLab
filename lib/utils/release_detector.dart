import 'dart:ui';

/// Tunables for [ReleaseDetector]. Distances are expressed as multiples of a
/// per-sample [ReleaseSample.scale] (the rim width, in practice) so the detector
/// is resolution- and distance-invariant.
class ReleaseConfig {
  /// The ball counts as **in the shooter's hand** while it is within this ×
  /// scale of the hand anchor (a wrist, or the top of the shooter's body box).
  final double holdRadiusFactor;

  /// How many frames after a held frame to look for the ball leaving upward.
  final int lookAheadFrames;

  /// Net upward frames required after the hold for it to be a real release
  /// (a shot goes up; a ball dropped or dribbled does not).
  final int minUpFrames;

  /// Total upward rise required after the hold, × scale — a shot lifts the ball
  /// clear of the hands; a small jitter does not.
  final double minRiseFactor;

  /// Shooting motion must be present within this many frames of the held frame.
  /// (Offline this is the fused pose/`shoot` flag; live it is the `shoot` class
  /// or, geometrically, the ball being up at the hands.)
  final int motionWindowFrames;

  const ReleaseConfig({
    this.holdRadiusFactor = 1.1,
    this.lookAheadFrames = 12,
    this.minUpFrames = 2,
    this.minRiseFactor = 1.0,
    this.motionWindowFrames = 6,
  });
}

/// One frame's worth of the signals a release needs: where the ball is, where
/// the shooter's hand is, whether a shooting motion is happening, and the scale
/// (rim width) to measure distances against. Any field may be missing on a given
/// frame (the ball or the shooter can be undetected).
class ReleaseSample {
  final Offset? ball;
  final Offset? hand;
  final bool shootingMotion;
  final double scale;

  const ReleaseSample({
    this.ball,
    this.hand,
    this.shootingMotion = false,
    this.scale = 60,
  });
}

/// Finds the frame a shot is **released** — the moment the ball leaves the
/// shooter's hand on the way up.
///
/// This is the gate that separates a *shot* from every other ball event. A shot
/// starts with the ball **in the shooter's hand** during a **shooting motion**,
/// and then the ball **separates from the hand travelling up**. A dribble fails
/// it three ways: the ball is down by the floor (not at the hand), it moves
/// *down* out of the hand, and there is no shooting motion. Passes and rebounds
/// through the rim never begin at the shooter's hand going up either.
class ReleaseDetector {
  /// The first release at or after [from], or null if there is none.
  static int? findRelease(
    List<ReleaseSample> samples, {
    ReleaseConfig config = const ReleaseConfig(),
    int from = 0,
  }) {
    for (int i = from; i < samples.length; i++) {
      if (_isReleaseAt(samples, i, config)) return i;
    }
    return null;
  }

  /// Every release in the sequence (one per attempt), left to right.
  static List<int> findAll(
    List<ReleaseSample> samples, {
    ReleaseConfig config = const ReleaseConfig(),
    int minGap = 5,
  }) {
    final out = <int>[];
    var i = 0;
    while (i < samples.length) {
      final rel = findRelease(samples, config: config, from: i);
      if (rel == null) break;
      out.add(rel);
      i = rel + minGap;
    }
    return out;
  }

  /// Is frame [i] a release: the ball is in the hand during a shooting motion,
  /// then separates from the hand moving up within the look-ahead window?
  static bool _isReleaseAt(List<ReleaseSample> s, int i, ReleaseConfig cfg) {
    final a = s[i];
    if (a.ball == null || a.hand == null) return false;
    final scale = a.scale <= 0 ? 1.0 : a.scale;
    final holdR = cfg.holdRadiusFactor * scale;
    if ((a.ball! - a.hand!).distance > holdR) return false; // not in hand
    if (!_motionNear(s, i, cfg.motionWindowFrames)) return false;

    var upFrames = 0;
    var maxRise = 0.0;
    var separated = false;
    var prevY = a.ball!.dy;
    for (int j = i + 1; j < s.length && j <= i + cfg.lookAheadFrames; j++) {
      final b = s[j];
      if (b.ball == null) continue;
      if (b.ball!.dy < prevY) upFrames++;
      final rise = a.ball!.dy - b.ball!.dy; // positive = moved up
      if (rise > maxRise) maxRise = rise;
      final handRef = b.hand ?? a.hand!;
      if ((b.ball! - handRef).distance > holdR) separated = true;
      prevY = b.ball!.dy;
      if (separated &&
          upFrames >= cfg.minUpFrames &&
          maxRise >= cfg.minRiseFactor * scale) {
        return true;
      }
    }
    return false;
  }

  static bool _motionNear(List<ReleaseSample> s, int i, int w) {
    final lo = (i - w).clamp(0, s.length - 1);
    final hi = (i + w).clamp(0, s.length - 1);
    for (int k = lo; k <= hi; k++) {
      if (s[k].shootingMotion) return true;
    }
    return false;
  }
}
