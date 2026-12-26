import 'dart:ui';

import 'package:flutter/foundation.dart';
import 'package:hooplab/models/clip.dart';
import 'package:hooplab/utils/trajectory_prediction.dart';

/// Tunable constants for [MakeDetector]. These are **camera-independent**: make
/// detection is deliberately the same across recording rigs (tripod / ground)
/// and across the live + offline pipelines, so "did the ball go in" is decided
/// one way everywhere.
class MakeDetectorConfig {
  /// Slack on the rim's X-span (as a fraction of its half-width) when deciding
  /// whether a sighting *below* the rim is still in the hoop's column.
  ///
  /// Deliberately **not** applied to the crossing of the ring plane: a ball
  /// clipping the tolerance band is a front-rim clank as often as a make, so the
  /// crossing itself must fall inside the true opening.
  final double edgeTolFactor;

  /// Rim radii **per second** the ball must be falling as it crosses the ring
  /// plane. Frame-rate independent, so it means the same thing at 15 or 60 fps.
  /// A shot drops past the ring at roughly 15–30 radii/s; a ball stalling on the
  /// rim, or resting in someone's hands at ring height, is near zero.
  final double minCrossSpeedFactor;

  /// How far below the rim's bottom edge (× rim radius) the ball must be seen to
  /// confirm it came out of the bottom of the net.
  final double belowRimMarginFactor;

  /// How far (× rim radius) the below-rim sighting may drift sideways from the
  /// point where the ball crossed the ring plane. A ball that goes through drops
  /// nearly straight down; one that catches the front rim and carries on down
  /// kicks out to the side.
  final double columnDriftFactor;

  /// Only treat a downward crossing of the rim as an entry — balls rise past the
  /// rim all the time (long shots, passes, rebounds thrown back up) and scoring
  /// those was a large share of the false makes. Gravity points down the screen
  /// regardless of camera, so this holds for every rig.
  final bool requireDescent;

  /// Once the ball has entered the opening it must not reappear above the rim's
  /// top edge (less this × the rim radius, for noise) — otherwise it bounced up
  /// off the rim (a rim-out) instead of dropping through. This is a **hard veto**
  /// applied ahead of every make signal.
  final double riseTolFactor;

  /// Max frame gap between the ball dropping into the ring and reappearing below
  /// it for a net-occlusion make to count.
  final int occlusionWindowFrames;

  /// A net-swish make must end with at least this many consecutive frames where
  /// the ball is **genuinely lost** — the net hiding it.
  ///
  /// One or two frames is not enough: detection dropouts happen several times a
  /// second on a phone detector, and near the hoop the rim and net clutter the
  /// ball detection badly, so a low threshold turns routine flicker into "the
  /// net swallowed the ball".
  final int minOcclusionFrames;

  /// How far from the rim centre (× rim radius) a model `made` label may sit and
  /// still be attributed to this hoop.
  final double madeLabelFactor;

  /// How close (× rim radius) the ball path must pass to a model `made` label
  /// for that label to be trusted. A `made` box with no ball actually dropping
  /// into it is a spurious detection and is ignored.
  final double madeBallProximityFactor;

  /// How many frames the model must keep emitting the `made` label before it is
  /// believed. The class fires spuriously for a frame or two whenever a ball
  /// passes near the hoop, so a single flicker must not score.
  final int minMadeLabelFrames;

  const MakeDetectorConfig({
    this.edgeTolFactor = 0.15,
    this.minCrossSpeedFactor = 2.0,
    this.belowRimMarginFactor = 0.5,
    this.columnDriftFactor = 1.0,
    this.requireDescent = true,
    this.riseTolFactor = 0.25,
    this.occlusionWindowFrames = 12,
    this.minOcclusionFrames = 3,
    this.madeLabelFactor = 1.8,
    this.madeBallProximityFactor = 1.2,
    this.minMadeLabelFrames = 2,
  });
}

/// Binary result of make/miss determination, with which signal decided it and
/// how much to trust it. There is deliberately **no accuracy score**: a shot
/// either went in or it didn't.
class MakeResult {
  final bool made;
  final ShotConfidence confidence;

  /// Which signal decided it — surfaced in the UI / logs for tuning.
  /// Makes: 'through the rim' | 'net swish' | 'made label'.
  /// Misses: 'no rim entry' | 'rim-out' | 'unconfirmed' | 'insufficient'.
  final String method;

  const MakeResult({
    required this.made,
    required this.confidence,
    required this.method,
  });

  static const insufficient = MakeResult(
    made: false,
    confidence: ShotConfidence.insufficient,
    method: 'insufficient',
  );
}

/// Decides **make or miss** — a single binary verdict.
///
/// A make is **the ball falling directly through the rim**. Concretely, all of:
///
///  1. the ball's path crosses the ring plane (the rim centre's height) at an
///     X inside the rim's **true opening** — no tolerance slack, because a ball
///     clipping the edge of the band is a front-rim clank as often as a make;
///  2. it is **descending** there, at a real rate ([MakeDetectorConfig.minCrossSpeedFactor]),
///     so a ball stalling on the ring or held at rim height cannot qualify;
///  3. it **continues out the bottom** — seen below the rim, still in the hoop's
///     column, without drifting sideways more than
///     [MakeDetectorConfig.columnDriftFactor] radii from where it crossed; and
///  4. it **never climbs back up** above the rim afterwards.
///
/// Rule 4 is a hard veto ahead of every signal below: a ball that comes back out
/// the top did not go in, whatever else the frame data says.
///
/// A swish is the one case where rule 3 cannot be observed — the net swallows
/// the ball and the tracker never sees it again. That is admitted only when the
/// ball's last sighting is **at or past the ring plane**, inside the opening,
/// descending, followed by a genuine multi-frame loss. Two things it is
/// deliberately not enough to be:
///
///  * *lined up above* the rim — in live mode an attempt is finalised **when the
///    ball goes missing**, so the window ends with the ball lost by
///    construction, and that rule scored every brick the tracker dropped; and
///  * merely *at the rim's top edge* — the net hangs below the ring, so nothing
///    can hide a ball up there. A ball last seen at the top edge is about to
///    clank off the front iron, and a hard carom is exactly the thing the ball
///    tracker loses.
///
/// The model's `made` class is used only as corroboration of rule 1 + 2, and
/// only when it persists for [MakeDetectorConfig.minMadeLabelFrames] frames.
///
/// Residual risk, accepted knowingly: one camera has no depth, so a ball
/// dropping straight down tight in front of the rim satisfies 1–4. The column
/// and drift bounds are the best mitigation available from a single angle.
class MakeDetector {
  static MakeResult detect({
    required List<FrameData> frames,
    required List<Offset> ballPoints,
    required Offset rimCenter,
    BoundingBox? rimBBox,
    double rimRadius = 30,
    MakeDetectorConfig config = const MakeDetectorConfig(),
  }) {
    final geom = _RimGeometry.from(rimCenter, rimBBox, rimRadius, config);
    final sightings = _sightings(frames, ballPoints);
    if (sightings.length < 2) return MakeResult.insufficient;

    final fall = _analyse(sightings, geom, config);

    // Rule 4, first and hardest: it came back out the top, so it did not go in.
    if (fall.reachedRim && fall.climbedOut) {
      return const MakeResult(
        made: false,
        confidence: ShotConfidence.high,
        method: 'rim-out',
      );
    }

    // Rules 1–3: fell through the opening and came out the bottom.
    if (fall.crossIdx >= 0 && fall.exitedBelow) {
      debugPrint('🏀 Through the rim (crossed at x=${fall.crossX.toInt()}, '
          'out the bottom)');
      return const MakeResult(
        made: true,
        confidence: ShotConfidence.high,
        method: 'through the rim',
      );
    }

    // The swish the net swallowed: last seen dropping *inside the ring*, then
    // genuinely gone.
    if (fall.lastSightingInRing && _swallowedByNet(frames, config)) {
      debugPrint('🕸️ Net swish (last seen inside the ring, then lost)');
      return const MakeResult(
        made: true,
        confidence: ShotConfidence.high,
        method: 'net swish',
      );
    }

    // The model's own `made` class, as corroboration of a descending pass
    // through the opening — never on its own.
    if (fall.crossIdx >= 0 &&
        _corroboratedMadeLabel(
          frames: frames,
          sightings: sightings,
          rimCenter: rimCenter,
          radius: geom.radius,
          config: config,
        )) {
      return const MakeResult(
        made: true,
        confidence: ShotConfidence.high,
        method: 'made label',
      );
    }

    if (!fall.reachedRim) {
      // Never entered the opening while coming down: airball / short / long /
      // wide. The most confident kind of miss.
      return const MakeResult(
        made: false,
        confidence: ShotConfidence.high,
        method: 'no rim entry',
      );
    }

    // Entered the opening descending, but was never seen coming out the bottom
    // and the net never occluded it. On one camera that is indistinguishable
    // from a ball dropping in front of the rim, so it stays a miss.
    return const MakeResult(
      made: false,
      confidence: ShotConfidence.low,
      method: 'unconfirmed',
    );
  }

  /// Ball sightings with the time each was seen, preferring the per-frame
  /// detections (which carry real timestamps, so the descent-rate test is
  /// frame-rate independent) and falling back to the caller's point list at a
  /// nominal 30 fps.
  static List<_Sighting> _sightings(
    List<FrameData> frames,
    List<Offset> ballPoints,
  ) {
    final out = <_Sighting>[];
    for (final f in frames) {
      final ball = f.detections.where((d) => d.isBall).firstOrNull;
      if (ball != null) out.add(_Sighting(ball.center, f.timestamp));
    }
    if (out.length >= 2) return out;
    return [
      for (int i = 0; i < ballPoints.length; i++)
        _Sighting(ballPoints[i], i / 30),
    ];
  }

  /// Walk the ball's sightings once and record everything the verdict needs:
  /// where (if anywhere) it fell through the ring plane, whether it was ever
  /// inside the ring, whether it came out the bottom in the same column, and
  /// whether it climbed back out the top.
  static _Fall _analyse(
    List<_Sighting> s,
    _RimGeometry g,
    MakeDetectorConfig config,
  ) {
    var crossIdx = -1;
    var crossX = 0.0;
    var enterIdx = -1;
    var lastInRing = false;

    for (int i = 1; i < s.length; i++) {
      final a = s[i - 1].p;
      final b = s[i].p;
      final dy = b.dy - a.dy;
      final descending = dy > 0;
      if (config.requireDescent && !descending) {
        lastInRing = false;
        continue;
      }

      // Rules 1 + 2 — crossed the ring plane inside the true opening, falling.
      if (crossIdx < 0 && dy.abs() > 1e-6 && a.dy <= g.lineY && b.dy >= g.lineY) {
        var dt = s[i].t - s[i - 1].t;
        if (!(dt > 0) || !dt.isFinite) dt = 1 / 30;
        final speed = (dy / dt).abs() / g.radius; // rim radii per second
        final t = (g.lineY - a.dy) / dy;
        final x = a.dx + (b.dx - a.dx) * t;
        if (x >= g.openLeft &&
            x <= g.openRight &&
            speed >= config.minCrossSpeedFactor) {
          crossIdx = i;
          crossX = x;
        }
      }

      // Reached the opening on the way down. Measured from the rim's top edge,
      // because that is where an attempt starts interacting with the hoop.
      if (enterIdx < 0 &&
          b.dy >= g.top &&
          b.dy <= g.belowLine &&
          b.dx >= g.openLeft &&
          b.dx <= g.openRight) {
        enterIdx = i;
      }

      // Inside the *cylinder* — the ball's centre has reached the ring plane
      // itself, inside the opening, still going down. This is the anchor a swish
      // needs when the net hides the ball before it can be seen below the rim,
      // and it is deliberately stricter than "reached the opening": the net
      // hangs *below* the ring, so a ball is only hidden by it once it is at or
      // past the ring plane. A ball last seen at the rim's top edge has not been
      // swallowed by anything — it is about to clank off the front iron.
      lastInRing = b.dy >= g.lineY &&
          b.dy <= g.belowLine &&
          b.dx >= g.openLeft &&
          b.dx <= g.openRight;
    }

    final reachedFrom = crossIdx >= 0
        ? (enterIdx >= 0 ? (crossIdx < enterIdx ? crossIdx : enterIdx) : crossIdx)
        : enterIdx;

    // Rule 3 — out the bottom, still in the hoop's column, without kicking out
    // sideways from where it crossed.
    var exitedBelow = false;
    if (crossIdx >= 0) {
      for (int j = crossIdx; j < s.length; j++) {
        final p = s[j].p;
        if (p.dy <= g.belowLine) continue;
        if (p.dx < g.columnLeft || p.dx > g.columnRight) continue;
        if ((p.dx - crossX).abs() > g.radius * config.columnDriftFactor) continue;
        if (j - crossIdx > config.occlusionWindowFrames) break;
        exitedBelow = true;
        break;
      }
    }

    // Rule 4 — came back up above the rim after reaching it.
    var climbedOut = false;
    if (reachedFrom >= 0) {
      for (int j = reachedFrom + 1; j < s.length; j++) {
        if (s[j].p.dy < g.ceiling) {
          climbedOut = true;
          break;
        }
      }
    }

    return _Fall(
      crossIdx: crossIdx,
      crossX: crossX,
      reachedRim: reachedFrom >= 0,
      exitedBelow: exitedBelow,
      climbedOut: climbedOut,
      lastSightingInRing: lastInRing,
    );
  }

  /// Did the clip end with the ball genuinely lost for several frames? Paired
  /// with "the last sighting was inside the ring", this is a swish: the net
  /// swallowed the ball and it never came back out the top.
  static bool _swallowedByNet(
    List<FrameData> frames,
    MakeDetectorConfig config,
  ) {
    var trailing = 0;
    for (int i = frames.length - 1; i >= 0; i--) {
      if (frames[i].detections.any((d) => d.isBall)) break;
      trailing++;
    }
    return trailing >= config.minOcclusionFrames;
  }

  /// A `made` label is believed only when the model holds it for several frames
  /// near *this* rim **and** the ball is actually seen passing through that spot.
  static bool _corroboratedMadeLabel({
    required List<FrameData> frames,
    required List<_Sighting> sightings,
    required Offset rimCenter,
    required double radius,
    required MakeDetectorConfig config,
  }) {
    final rimProximity = (radius * config.madeLabelFactor).clamp(40.0, 200.0);
    final ballProximity = radius * config.madeBallProximityFactor;

    var labelFrames = 0;
    Offset? corroborated;
    for (final frame in frames) {
      var labelledHere = false;
      for (final d in frame.detections) {
        if (!d.isMade) continue;
        if ((d.center - rimCenter).distance > rimProximity) continue;
        labelledHere = true;
        for (final s in sightings) {
          if ((s.p - d.center).distance <= ballProximity) {
            corroborated = d.center;
            break;
          }
        }
      }
      if (labelledHere) labelFrames++;
    }

    if (labelFrames < config.minMadeLabelFrames || corroborated == null) {
      return false;
    }
    debugPrint('✅ Corroborated "made" label at '
        '(${corroborated.dx.toInt()}, ${corroborated.dy.toInt()}) '
        'over $labelFrames frames');
    return true;
  }
}

/// One ball sighting: where it was and when.
class _Sighting {
  final Offset p;
  final double t;
  const _Sighting(this.p, this.t);
}

/// What a single pass over the ball's sightings found out about the attempt.
class _Fall {
  /// Sighting index just after the ball crossed the ring plane inside the true
  /// opening while descending, or -1 if it never did.
  final int crossIdx;

  /// The X the ball crossed the ring plane at (meaningful when [crossIdx] >= 0).
  final double crossX;

  /// The ball got into the opening at all — crossed the ring plane in the span,
  /// or was seen inside the ring on the way down.
  final bool reachedRim;

  /// Seen below the rim in the hoop's column after crossing, without kicking
  /// sideways.
  final bool exitedBelow;

  /// Came back up above the rim after reaching it — a rim-out.
  final bool climbedOut;

  /// The final sighting of the attempt was at or past the ring plane, inside the
  /// opening, descending — i.e. in the cylinder, where the net can hide it.
  final bool lastSightingInRing;

  const _Fall({
    required this.crossIdx,
    required this.crossX,
    required this.reachedRim,
    required this.exitedBelow,
    required this.climbedOut,
    required this.lastSightingInRing,
  });
}

/// The rim's measurements, resolved once per verdict.
class _RimGeometry {
  final double radius;
  final double lineY; // the ring plane — the height a make is measured at
  final double top;
  final double belowLine; // below this, the ball is clearly under the rim
  final double openLeft;
  final double openRight;
  final double columnLeft;
  final double columnRight;
  final double ceiling; // above this, the ball has climbed back out

  const _RimGeometry({
    required this.radius,
    required this.lineY,
    required this.top,
    required this.belowLine,
    required this.openLeft,
    required this.openRight,
    required this.columnLeft,
    required this.columnRight,
    required this.ceiling,
  });

  factory _RimGeometry.from(
    Offset rimCenter,
    BoundingBox? rimBBox,
    double rimRadius,
    MakeDetectorConfig config,
  ) {
    final radius =
        (rimBBox != null ? rimBBox.width / 2 : rimRadius).clamp(8.0, 100000.0);
    final left = rimBBox?.x1 ?? (rimCenter.dx - radius);
    final right = rimBBox?.x2 ?? (rimCenter.dx + radius);
    final top = rimBBox?.y1 ?? (rimCenter.dy - radius * 0.5);
    final bottom = rimBBox?.y2 ?? (rimCenter.dy + radius * 0.5);
    final tolX = (right - left) * config.edgeTolFactor;
    return _RimGeometry(
      radius: radius,
      lineY: rimCenter.dy,
      top: top,
      belowLine: bottom + radius * config.belowRimMarginFactor,
      openLeft: left,
      openRight: right,
      // The ball spreads out as it falls; allow a wider column below the rim.
      columnLeft: left - radius - tolX,
      columnRight: right + radius + tolX,
      ceiling: top - radius * config.riseTolFactor,
    );
  }
}
