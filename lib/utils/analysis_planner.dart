import 'dart:math' as math;
import 'dart:ui';

import 'package:hooplab/models/clip.dart';
import 'package:hooplab/models/rim_plan.dart';
import 'package:hooplab/utils/rim_selection.dart';

/// A slice of the video, in seconds of video time, worth analysing at full
/// fidelity.
class AnalysisSpan {
  final double startSeconds;
  final double endSeconds;

  const AnalysisSpan(this.startSeconds, this.endSeconds);

  double get duration => endSeconds - startSeconds;

  @override
  String toString() =>
      'AnalysisSpan(${startSeconds.toStringAsFixed(2)}s–'
      '${endSeconds.toStringAsFixed(2)}s)';

  @override
  bool operator ==(Object other) =>
      other is AnalysisSpan &&
      other.startSeconds == startSeconds &&
      other.endSeconds == endSeconds;

  @override
  int get hashCode => Object.hash(startSeconds, endSeconds);
}

/// Tunables for [AnalysisPlanner].
///
/// Every default here is deliberately **more permissive** than the equivalent
/// threshold in `ShotDetector`. The planner's only job is to decide which parts
/// of the video are worth looking at closely; a span it wrongly includes costs
/// a little time, but a span it wrongly excludes costs a shot. Nothing here
/// makes a make/miss or form decision — that all still happens on the dense
/// frames, against the real thresholds.
class AnalysisPlannerConfig {
  /// A ball this close to the rim (× rim width) makes the moment a candidate.
  /// `ShotDetector.approachFactor` is 2.2–2.7; this is deliberately looser so
  /// the coarse pass can be sloppy about exactly when the ball "arrived".
  final double rimProximityFactor;

  /// How far back from a candidate moment to analyse densely. Must comfortably
  /// exceed `ShotDetectorConfig.maxShotSeconds` (2.5) plus `leadSeconds` (1.1),
  /// because the release that starts the shot happens *before* the ball reaches
  /// the rim and the release frame must land inside the dense span.
  final double leadSeconds;

  /// How far past a candidate moment to analyse densely. Must exceed
  /// `ShotDetectorConfig.trailSeconds` (0.9) so the ball dropping through the
  /// net, and the follow-through, are both inside the span.
  final double trailSeconds;

  /// Spans closer together than this are merged, rather than left as two spans
  /// with a sliver between them that costs two FFmpeg seeks to skip.
  final double mergeGapSeconds;

  /// If the planned spans cover more than this fraction of the video, staging
  /// is pointless — the coarse pass would be pure overhead on top of analysing
  /// nearly everything anyway, so the caller should just do a full dense pass.
  final double maxCoverageRatio;

  /// The frame rate the caller should sample the video at to build the coarse
  /// pass this planner reads.
  ///
  /// It lives here because it is not independent: it is only safe *because*
  /// [rimProximityFactor] is loose. That factor puts the candidate zone several
  /// rim widths across — a region a shot takes on the order of a second to
  /// cross — and the `shoot` class fires for comparably long, so this rate
  /// gives several independent chances to notice a shot. That margin is the
  /// point: ball detection is not reliable frame to frame, so one missed
  /// sighting must never cost the span. Lowering this without also loosening
  /// [rimProximityFactor] narrows the margin on both axes at once.
  ///
  /// Every coarse frame is one detector call spanning the *whole* video, so
  /// this is the largest single term in the planning pass's cost.
  final double coarseFps;

  const AnalysisPlannerConfig({
    this.rimProximityFactor = 4.0,
    this.leadSeconds = 4.0,
    this.trailSeconds = 2.0,
    this.mergeGapSeconds = 1.5,
    this.maxCoverageRatio = 0.65,
    this.coarseFps = 4.0,
  });

  /// How many coarse samples a candidate moment lasting [seconds] would get.
  /// Used to reason about (and test) the margin the coarse rate leaves.
  double samplesOver(double seconds) => seconds * coarseFps;
}

/// Decides which parts of a video deserve full-rate, pose-bearing analysis.
///
/// Analysing every frame of a shooting session at native frame rate spends most
/// of its time on video where nothing is happening — the shooter walking after
/// a rebound, dribbling, resetting. This planner runs over a cheap low-rate,
/// low-resolution detection pass and returns the spans around moments that
/// could plausibly be a shot, so the expensive pass only runs there.
///
/// The contract that keeps this from costing accuracy: a returned span is
/// analysed *exactly* as the whole video would have been, and anything the
/// planner is unsure about is included rather than dropped. When it cannot find
/// a rim, or finds nothing at all, it returns an empty list, which the caller
/// must treat as "analyse everything" — never as "there are no shots".
class AnalysisPlanner {
  /// Plan dense spans from the coarse pass's [coarseFrames].
  ///
  /// [rimPlan] is the user's own answer to "which hoop?", per section of the
  /// video; where it is empty, [frameCenter] stands in as the single anchor
  /// (the centred-hoop rule). Either way the planner only ever measures the
  /// ball against the hoop that was chosen for the moment being looked at, so a
  /// session shot at two baskets plans correctly for both.
  ///
  /// Returns an empty list when the video should simply be analysed in full:
  /// no rim was ever seen, no candidate moments were found, or the candidates
  /// cover so much of the video that staging saves nothing.
  static List<AnalysisSpan> planDenseSpans({
    required List<FrameData> coarseFrames,
    required double videoDurationSeconds,
    Offset? frameCenter,
    RimPlan? rimPlan,
    AnalysisPlannerConfig config = const AnalysisPlannerConfig(),
  }) {
    if (coarseFrames.isEmpty || videoDurationSeconds <= 0) return const [];

    final plan = rimPlan != null && rimPlan.isNotEmpty
        ? rimPlan.clampedTo(videoDurationSeconds)
        : frameCenter != null
            ? RimPlan.single(
                anchor: frameCenter,
                durationSeconds: videoDurationSeconds,
              )
            : null;

    final rims = _estimateRims(coarseFrames, plan);

    // No rim anywhere in the clip: the dense pass has fallbacks for exactly
    // this case (motion windows), and we have no geometry to plan with, so
    // hand back "analyse everything".
    if (rims == null) return const [];

    final anchors = <double>[];
    for (final frame in coarseFrames) {
      final rim = rims[plan == null ? 0 : plan.indexAt(frame.timestamp)];
      if (_isCandidate(frame, rim, config)) anchors.add(frame.timestamp);
    }
    if (anchors.isEmpty) return const [];

    // Grow each candidate moment into a span, then merge the overlaps.
    final spans = <AnalysisSpan>[];
    for (final t in anchors) {
      final start = math.max(0.0, t - config.leadSeconds);
      final end = math.min(videoDurationSeconds, t + config.trailSeconds);
      if (spans.isNotEmpty &&
          start - spans.last.endSeconds <= config.mergeGapSeconds) {
        spans[spans.length - 1] =
            AnalysisSpan(spans.last.startSeconds, math.max(spans.last.endSeconds, end));
      } else {
        spans.add(AnalysisSpan(start, end));
      }
    }

    final covered = spans.fold<double>(0, (sum, s) => sum + s.duration);
    if (covered >= videoDurationSeconds * config.maxCoverageRatio) {
      return const [];
    }

    // A span is analysed and segmented as one continuous piece of video against
    // one hoop, so it must not straddle a moment where the user switched
    // hoops. Cutting at the boundary costs one extra seek and keeps every
    // frame matched to the rim the user picked for it.
    if (plan != null && plan.usesMultipleRims) {
      return _splitAtBoundaries(spans, plan);
    }

    return spans;
  }

  /// Cut [spans] wherever the [plan] changes hoop.
  static List<AnalysisSpan> _splitAtBoundaries(
    List<AnalysisSpan> spans,
    RimPlan plan,
  ) {
    final out = <AnalysisSpan>[];
    for (final span in spans) {
      var cursor = span.startSeconds;
      for (final b in plan.boundariesWithin(span.startSeconds, span.endSeconds)) {
        out.add(AnalysisSpan(cursor, b));
        cursor = b;
      }
      out.add(AnalysisSpan(cursor, span.endSeconds));
    }
    return out;
  }

  /// Whether this coarse frame could be part of a shot.
  ///
  /// Three independent signals, OR'd together so a weak coarse pass can't lose
  /// a shot on its own: the ball being near the rim, the model's `shoot` class
  /// firing, or its `made` class firing.
  static bool _isCandidate(
    FrameData frame,
    ({Offset center, double width}) rim,
    AnalysisPlannerConfig config,
  ) {
    for (final d in frame.detections) {
      if (d.isShoot || d.isMade) return true;
    }
    final reach = rim.width * config.rimProximityFactor;
    for (final d in frame.detections) {
      if (!d.isBall) continue;
      if ((d.center - rim.center).distance <= reach) return true;
    }
    return false;
  }

  /// Average position and width of the hoop being shot at, one estimate per
  /// section of [plan] (or a single estimate for the whole clip when there is
  /// no plan). Averaging across a section rather than trusting any single frame
  /// keeps a one-frame spurious rim box from dragging the estimate away, and
  /// keeping the sections apart stops a video shot at two baskets from
  /// averaging into a hoop that exists nowhere.
  ///
  /// Returns null when no rim was seen anywhere. A section that never saw its
  /// rim borrows the estimate from the nearest section that did — better a
  /// neighbouring hoop's geometry, which only loosens which moments look like
  /// candidates, than no plan at all.
  static List<({Offset center, double width})>? _estimateRims(
    List<FrameData> frames,
    RimPlan? plan,
  ) {
    final buckets = plan == null ? 1 : plan.length;
    final sumX = List<double>.filled(buckets, 0);
    final sumY = List<double>.filled(buckets, 0);
    final sumW = List<double>.filled(buckets, 0);
    final counts = List<int>.filled(buckets, 0);

    for (final frame in frames) {
      final i = plan == null ? 0 : plan.indexAt(frame.timestamp);
      final anchor = plan?.sections[i].anchor;
      // When several hoops are visible, only the one chosen for this stretch of
      // video counts — the same "nearest the anchor" rule segmentation and the
      // live tracker use.
      final rim = anchor == null
          ? frame.detections.where((d) => d.isRim).firstOrNull
          : centerMostRim(frame.detections, anchor);
      if (rim == null) continue;
      sumX[i] += rim.center.dx;
      sumY[i] += rim.center.dy;
      sumW[i] += rim.bbox.width.abs();
      counts[i]++;
    }

    if (counts.every((c) => c == 0)) return null;

    final rims = <({Offset center, double width})?>[
      for (int i = 0; i < buckets; i++)
        if (counts[i] == 0)
          null
        else
          (
            center: Offset(sumX[i] / counts[i], sumY[i] / counts[i]),
            // A degenerate rim box would make every proximity test pass or fail
            // wholesale; clamp it to something physically plausible in pixels.
            width: (sumW[i] / counts[i]).clamp(10.0, 100000.0),
          ),
    ];

    return [
      for (int i = 0; i < buckets; i++) rims[i] ?? _nearestEstimate(rims, i)!,
    ];
  }

  /// The estimate from the section nearest [index] that actually saw a rim.
  static ({Offset center, double width})? _nearestEstimate(
    List<({Offset center, double width})?> rims,
    int index,
  ) {
    for (int d = 1; d < rims.length; d++) {
      final before = index - d, after = index + d;
      if (after < rims.length && rims[after] != null) return rims[after];
      if (before >= 0 && rims[before] != null) return rims[before];
    }
    return null;
  }
}
