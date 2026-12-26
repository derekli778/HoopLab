import 'dart:math';
import 'dart:ui';

/// The kind of shot that was taken. [unknown] is returned when there isn't
/// enough of a trajectory to say (too few ball sightings, or no rim scale).
enum ShotType { layup, jumpshot, floater, unknown }

extension ShotTypeLabel on ShotType {
  /// Short, user-facing label.
  String get label => switch (this) {
        ShotType.layup => 'Layup',
        ShotType.jumpshot => 'Jump shot',
        ShotType.floater => 'Floater',
        ShotType.unknown => 'Unknown',
      };
}

/// Scale-invariant geometry of the shot arc, all measured **in rim widths** and
/// relative to the rim, so they hold at any distance, resolution, or zoom. Kept
/// on the result for logging, telemetry, and threshold tuning.
class ShotTypeFeatures {
  /// How high the arc peaked above the rim (rim widths). Positive = the ball got
  /// above the rim; a flat layup laid in from below can be ~0 or slightly
  /// negative.
  final double apexHeight;

  /// Horizontal distance from the rim at the apex (rim widths). This is measured
  /// at the *top* of the arc rather than at release, so it reflects how far out
  /// the shot was without being contaminated by the low dribble/drive lead-up.
  final double rangeAtApex;

  /// Furthest horizontal distance from the rim on the way up to the apex (rim
  /// widths) — a rough release-distance estimate. Secondary signal only: on a
  /// drive it also picks up the dribble approach, so [rangeAtApex] leads.
  final double releaseDistance;

  /// [apexHeight] / [rangeAtApex] — how steep/loopy the arc is. A floater's
  /// defining trait is a high value (tall arc over a short range); a jump shot
  /// runs lower (a long, comparatively flat arc).
  final double steepness;

  const ShotTypeFeatures({
    required this.apexHeight,
    required this.rangeAtApex,
    required this.releaseDistance,
    required this.steepness,
  });
}

/// Result of [ShotTypeClassifier.classify]: the [type], a rough 0–1 [confidence]
/// (how cleanly the features fell into the chosen bucket), the raw [features],
/// and a short human-readable [reason].
class ShotTypeResult {
  final ShotType type;
  final double confidence;
  final ShotTypeFeatures features;
  final String reason;

  const ShotTypeResult({
    required this.type,
    required this.confidence,
    required this.features,
    required this.reason,
  });

  static const unknown = ShotTypeResult(
    type: ShotType.unknown,
    confidence: 0,
    features: ShotTypeFeatures(
      apexHeight: 0,
      rangeAtApex: 0,
      releaseDistance: 0,
      steepness: 0,
    ),
    reason: 'insufficient trajectory',
  );
}

/// Tunable thresholds for [ShotTypeClassifier], all in **rim widths** so they
/// are resolution- and zoom-independent.
///
/// ⚠️ These defaults are a reasonable *starting point*, not calibrated truth.
/// HoopLab records from one diagonal corner (half-court/sideline, aimed across
/// the court at the rim), and that perspective foreshortens horizontal distance
/// non-linearly — a 15 ft jump shot does not project to 3× the rim-widths of a
/// 5 ft floater. Tune these against real clips of known shot types before
/// trusting the labels. The [features] on every result are there precisely so
/// you can log real shots and read off where the bucket boundaries actually sit.
class ShotTypeConfig {
  /// A layup is close to the rim *and* laid in without a tall arc: at the apex
  /// it is within [layupMaxRange] rim widths horizontally and no more than
  /// [layupMaxApex] rim widths above the rim.
  final double layupMaxRange;
  final double layupMaxApex;

  /// At/above this horizontal range at the apex the shot is a jump shot — the
  /// arc simply started too far out to be a layup or a floater.
  final double jumpshotMinRange;

  /// In the mid band (between layup and jump-shot range), the shot is a floater
  /// when the arc is tall: either the apex cleared [floaterMinApex] rim widths,
  /// or the arc was steeper than [floaterMinSteepness]
  /// ([ShotTypeFeatures.steepness]).
  final double floaterMinApex;
  final double floaterMinSteepness;

  /// Below this the ball is basically at the rim; a floater must arc from at
  /// least this far out (otherwise a high finish at the rim stays a layup).
  final double floaterMinRange;

  /// Fewest ball sightings needed to call anything. Fewer than this → [unknown].
  final int minBallPoints;

  const ShotTypeConfig({
    this.layupMaxRange = 1.5,
    this.layupMaxApex = 1.6,
    this.jumpshotMinRange = 3.0,
    this.floaterMinApex = 2.0,
    this.floaterMinSteepness = 1.3,
    this.floaterMinRange = 1.2,
    this.minBallPoints = 3,
  });
}

/// Classifies a shot as a **layup**, **jump shot**, or **floater** from the
/// ball's screen trajectory and the rim's position + size.
///
/// It is intentionally **camera-independent and pose-free**, mirroring
/// [MakeDetector]: the live tracker (which never sees pose) and the offline
/// viewer (which does) feed it the same thing — a ball path and a rim — so a
/// shot classified live and the same shot re-analysed from the gallery get the
/// **same** label. Pose could refine the mid-band later, but keeping the core
/// geometric keeps the two pipelines in agreement.
///
/// ## How the three types separate
///
/// Everything is normalised by rim width and measured at the **apex** of the arc
/// — the highest point the ball reached — because that is the cleanest, least
/// ambiguous moment of every shot (the low dribble/drive lead-up never reaches
/// it, so it can't contaminate the range estimate):
///
///  * **Layup** — the ball peaks *at* the rim and *low*: small [rangeAtApex],
///    small [apexHeight]. It was laid straight in.
///  * **Jump shot** — the ball peaks far out horizontally: large [rangeAtApex].
///    A long arc from range.
///  * **Floater** — a short/mid-range shot with a *tall, steep* arc: moderate
///    [rangeAtApex] but high [apexHeight] / [steepness]. The runner lofted up
///    and over.
class ShotTypeClassifier {
  static ShotTypeResult classify({
    required List<Offset> ballTrajectory,
    required Offset rimCenter,
    required double rimWidth,
    ShotTypeConfig config = const ShotTypeConfig(),
  }) {
    final w = rimWidth.abs();
    if (ballTrajectory.length < config.minBallPoints || w < 1e-3) {
      return ShotTypeResult.unknown;
    }

    // Rim-relative, rim-width-normalised coordinates. `up` is positive above the
    // rim (screen y grows downward, so we negate).
    final rel = [
      for (final p in ballTrajectory)
        Offset((p.dx - rimCenter.dx) / w, (rimCenter.dy - p.dy) / w),
    ];

    // Apex = highest point the ball reached (max `up`).
    var iApex = 0;
    for (var i = 1; i < rel.length; i++) {
      if (rel[i].dy > rel[iApex].dy) iApex = i;
    }
    final apexHeight = rel[iApex].dy;
    final rangeAtApex = rel[iApex].dx.abs();

    // Release estimate = furthest horizontal point on the way up to the apex.
    var releaseDistance = rel[0].dx.abs();
    for (var i = 0; i <= iApex; i++) {
      final d = rel[i].dx.abs();
      if (d > releaseDistance) releaseDistance = d;
    }

    final steepness = apexHeight / max(rangeAtApex, 0.4);
    final features = ShotTypeFeatures(
      apexHeight: apexHeight,
      rangeAtApex: rangeAtApex,
      releaseDistance: releaseDistance,
      steepness: steepness,
    );

    // --- Decision (see class doc) ------------------------------------------

    // 1. Layup: at the rim and low.
    if (rangeAtApex < config.layupMaxRange && apexHeight < config.layupMaxApex) {
      final margin = _margin01(config.layupMaxRange - rangeAtApex, 1.5);
      return ShotTypeResult(
        type: ShotType.layup,
        confidence: _conf(margin),
        features: features,
        reason: 'at the rim (range ${rangeAtApex.toStringAsFixed(1)}rw, '
            'apex ${apexHeight.toStringAsFixed(1)}rw)',
      );
    }

    // 2. Jump shot: the apex is far out.
    if (rangeAtApex >= config.jumpshotMinRange) {
      final margin = _margin01(rangeAtApex - config.jumpshotMinRange, 3.0);
      return ShotTypeResult(
        type: ShotType.jumpshot,
        confidence: _conf(margin),
        features: features,
        reason: 'long arc (range ${rangeAtApex.toStringAsFixed(1)}rw)',
      );
    }

    // 3. Mid band: floater if the arc is tall/steep, otherwise a mid jump shot.
    final tall = apexHeight >= config.floaterMinApex;
    final steep = steepness >= config.floaterMinSteepness;
    if (rangeAtApex >= config.floaterMinRange && (tall || steep)) {
      final margin = max(
        _margin01(apexHeight - config.floaterMinApex, 1.5),
        _margin01(steepness - config.floaterMinSteepness, 1.0),
      );
      return ShotTypeResult(
        type: ShotType.floater,
        confidence: _conf(margin),
        features: features,
        reason: 'high soft arc (apex ${apexHeight.toStringAsFixed(1)}rw, '
            'steepness ${steepness.toStringAsFixed(1)})',
      );
    }

    // Otherwise a shorter/flatter mid-range attempt → jump shot.
    return ShotTypeResult(
      type: ShotType.jumpshot,
      confidence: _conf(0.2),
      features: features,
      reason: 'mid-range arc (range ${rangeAtApex.toStringAsFixed(1)}rw, '
          'apex ${apexHeight.toStringAsFixed(1)}rw)',
    );
  }

  /// Map a raw feature margin to 0–1 (how far past the threshold, saturating at
  /// [span]).
  static double _margin01(double over, double span) =>
      (over / span).clamp(0.0, 1.0);

  /// Squash a 0–1 margin into a reported confidence band (never fully 0 or 1 —
  /// a single-camera geometric call is never certain).
  static double _conf(double margin) => (0.5 + margin * 0.45).clamp(0.5, 0.95);
}
