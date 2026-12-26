import 'dart:ui';

import 'package:google_mlkit_pose_detection/google_mlkit_pose_detection.dart';
import 'package:hooplab/models/clip.dart';
import 'package:hooplab/models/recording_mode.dart';
import 'package:hooplab/utils/release_detector.dart';

/// A detected shot span expressed as an inclusive range of frame indices into
/// the analyzed frame list, plus the rim the ball was heading toward.
class ShotWindow {
  final int startIndex;
  final int endIndex;
  final Offset? hoop;
  final BoundingBox? hoopBBox;

  const ShotWindow({
    required this.startIndex,
    required this.endIndex,
    this.hoop,
    this.hoopBBox,
  });

  int get length => endIndex - startIndex + 1;
}

/// Tunable thresholds for [ShotDetector]. Defaults are deliberately permissive;
/// the detector is designed to over-segment slightly and let downstream scoring
/// (rim-crossing / "made" label) sort out makes vs misses, rather than miss
/// real shots.
///
/// The defaults are tuned for HoopLab's single prescribed recording angle: the
/// player stands where the half-court line meets a sideline and aims across the
/// court at the rim. From that diagonal corner the ball passes *through* the rim
/// plane rather than dropping straight onto it, so proximity is kept slightly
/// looser and the trailing window a touch longer than a head-on backboard view
/// would need. There is only one angle, so there is only one configuration.
class ShotDetectorConfig {
  /// Ball is considered "at the rim" when its distance to the rim centre is
  /// below [approachFactor] × rim width.
  final double approachFactor;

  /// To count as a shot (rather than the ball merely sitting near the rim), the
  /// ball must have been at least [farFactor] × rim width away at some point in
  /// the lead-up window — i.e. it travelled toward the rim.
  final double farFactor;

  final double leadSeconds; // window captured before the ball reaches the rim
  final double trailSeconds; // window captured after (arc + landing)
  final double refractorySeconds; // min gap between distinct shots
  final int minShotFrames;
  final int minBallPoints;
  final int gapToleranceFrames; // ball-less frames tolerated inside an approach

  /// After a release, the ball has this long to reach the rim before the attempt
  /// is abandoned — bounds a shot window and stops a release being tied to a
  /// much later, unrelated approach.
  final double maxShotSeconds;

  const ShotDetectorConfig({
    this.approachFactor = 2.4,
    this.farFactor = 3.0,
    this.leadSeconds = 1.0,
    this.trailSeconds = 0.75,
    this.refractorySeconds = 0.7,
    this.minShotFrames = 8,
    this.minBallPoints = 3,
    this.gapToleranceFrames = 8,
    this.maxShotSeconds = 2.5,
  });

  /// Preset tuned for the selected camera rig.
  ///
  /// * **Tripod** (level, elevated — the rim is seen close to edge-on): the ball
  ///   drops through and out of the rim quickly, so the approach can be tight and
  ///   the trailing window short.
  /// * **Ground** (tilted up — the vertical axis is foreshortened): the ball
  ///   approaches more head-on and lingers visually near the rim, and is more
  ///   often occluded by the rim/backboard, so the approach is looser, the trail
  ///   longer, and more ball-less frames are tolerated inside an approach.
  factory ShotDetectorConfig.forMode(RecordingMode mode) => switch (mode) {
        RecordingMode.tripod => const ShotDetectorConfig(
            approachFactor: 2.2,
            farFactor: 3.0,
            leadSeconds: 1.0,
            trailSeconds: 0.6,
            gapToleranceFrames: 8,
          ),
        RecordingMode.ground => const ShotDetectorConfig(
            approachFactor: 2.7,
            farFactor: 3.3,
            leadSeconds: 1.1,
            trailSeconds: 0.9,
            gapToleranceFrames: 12,
          ),
      };
}

class _Rim {
  Offset center;
  BoundingBox bbox;
  int count;
  _Rim(this.center, this.bbox, this.count);
}

class _BallSample {
  final int frame; // index into frames
  final Offset pos;
  const _BallSample(this.frame, this.pos);
}

/// Robust shot segmentation for HoopLab's single prescribed recording angle
/// (half-court/sideline corner, camera aimed across the court at the rim).
///
/// The backbone signal is the ball's trajectory toward a rim: a shot is a span
/// where the ball travels from far away and reaches the rim's vicinity. From the
/// diagonal corner view the ball passes through the rim plane, and the same
/// approach-based algorithm handles it with one tuned [ShotDetectorConfig].
///
/// Pose / YOLO `shoot` motion is used only to *rescue* shots the ball geometry
/// is unsure about (e.g. the ball was lost mid-arc), never as a hard gate — so
/// the detector still works on clips with no visible shooter. If no rim was
/// ever detected, it falls back to motion windows so it never silently returns
/// nothing when there is clearly a shot happening.
class ShotDetector {
  /// When [allowFallback] is false, the motion-window safety nets are skipped
  /// and an empty result is returned instead. Callers that analyse the video in
  /// several independent spans use this: the fallback exists so a *whole clip*
  /// never silently yields nothing, but applied per-span it would manufacture a
  /// shot in every span that geometry had already rejected. Such callers run
  /// once with it off, and only re-run with it on if no span found anything.
  static List<ShotWindow> detect(
    List<FrameData> frames, {
    ShotDetectorConfig? config,
    Offset? frameCenter,
    bool allowFallback = true,
  }) {
    final cfg = config ?? const ShotDetectorConfig();
    if (frames.isEmpty) return const [];

    var rims = _clusterRims(frames);
    // When several hoops are in view (adjacent courts, a gym wall of rims), only
    // the one the user centred matters. Given the frame's middle, keep just the
    // rim cluster nearest it so segmentation and scoring ignore the others —
    // the same "centre-most rim" rule the live tracker applies per frame.
    if (frameCenter != null && rims.length > 1) {
      final chosen = _centerMostRim(rims, frameCenter);
      if (chosen != null) rims = [chosen];
    }
    final dt = _medianDt(frames);
    final lead = (cfg.leadSeconds / dt).round().clamp(3, 240);
    final trail = (cfg.trailSeconds / dt).round().clamp(3, 240);

    // Primary path: a shot begins when the ball **leaves the shooter's hand**
    // going up during a shooting motion (see [ReleaseDetector]), and then heads
    // to the centre rim. This gates out dribbles (ball bounces up from the
    // floor, not the hands), passes and rebounds through the rim, and other
    // players' balls — none of which start at the shooter's released hand.
    final hasPose = frames.any((f) => f.poses?.isNotEmpty ?? false);
    final windows = <ShotWindow>[];
    if (hasPose) {
      for (final rim in rims) {
        windows.addAll(_detectReleasedShots(frames, rim, cfg, trail));
      }
    }

    // Fallback A: no shooter is visible anywhere in the clip, so a release can't
    // be seen — fall back to the ball-arc-to-rim approach (still centre-rim only).
    if (windows.isEmpty && !hasPose) {
      for (final rim in rims) {
        windows.addAll(_detectApproachesToRim(frames, rim, cfg, lead, trail));
      }
    }

    var merged = _mergeOverlapping(windows);
    merged = _enforceRefractory(merged, frames, cfg.refractorySeconds);
    merged = merged
        .where((w) =>
            w.length >= cfg.minShotFrames &&
            _ballCount(frames, w) >= cfg.minBallPoints)
        .toList();

    // Fail-proof fallbacks:
    // 1. Nothing from geometry but there IS shooting motion → motion windows.
    // 2. No rim ever detected → motion windows (unscored but still surfaced).
    if (merged.isEmpty && allowFallback) {
      final fallback = _motionWindows(frames, rims, cfg, lead, trail);
      if (fallback.isNotEmpty) return fallback;
    }

    return merged;
  }

  // ---- Rim clustering -------------------------------------------------------

  static List<_Rim> _clusterRims(List<FrameData> frames) {
    final rims = <_Rim>[];
    for (final f in frames) {
      for (final d in f.detections) {
        if (!d.isRim) continue;
        final c = d.center;
        _Rim? match;
        for (final r in rims) {
          final mergeDist = (r.bbox.width.abs().clamp(20.0, 400.0)) * 0.9;
          if ((r.center - c).distance < mergeDist) {
            match = r;
            break;
          }
        }
        if (match == null) {
          rims.add(_Rim(c, d.bbox, 1));
        } else {
          // Running average so the rim centre/size is stable across frames.
          final n = match.count + 1;
          match.center = Offset(
            (match.center.dx * match.count + c.dx) / n,
            (match.center.dy * match.count + c.dy) / n,
          );
          match.bbox = BoundingBox(
            x1: (match.bbox.x1 * match.count + d.bbox.x1) / n,
            y1: (match.bbox.y1 * match.count + d.bbox.y1) / n,
            x2: (match.bbox.x2 * match.count + d.bbox.x2) / n,
            y2: (match.bbox.y2 * match.count + d.bbox.y2) / n,
          );
          match.count = n;
        }
      }
    }
    // Ignore rims that appeared in only a couple of frames (spurious boxes),
    // unless that's all we have.
    if (rims.length > 1) {
      final maxCount = rims.fold<int>(0, (m, r) => r.count > m ? r.count : m);
      final threshold = (maxCount * 0.15).ceil();
      final strong = rims.where((r) => r.count >= threshold).toList();
      if (strong.isNotEmpty) return strong;
    }
    return rims;
  }

  // ---- Approach detection ---------------------------------------------------

  static List<ShotWindow> _detectApproachesToRim(
    List<FrameData> frames,
    _Rim rim,
    ShotDetectorConfig cfg,
    int lead,
    int trail,
  ) {
    final rimWidth = rim.bbox.width.abs().clamp(10.0, 100000.0);
    final samples = _ballSamples(frames);
    if (samples.length < 3) return const [];

    final d = <double>[
      for (final s in samples) (s.pos - rim.center).distance / rimWidth,
    ];

    // Contiguous runs of samples that are "at the rim", tolerating short gaps
    // where the ball detector dropped out.
    final windows = <ShotWindow>[];
    int i = 0;
    while (i < samples.length) {
      if (d[i] >= cfg.approachFactor) {
        i++;
        continue;
      }
      int j = i;
      while (j + 1 < samples.length &&
          d[j + 1] < cfg.approachFactor &&
          (samples[j + 1].frame - samples[j].frame) <= cfg.gapToleranceFrames) {
        j++;
      }

      // Apex = closest approach within the run.
      int apex = i;
      for (int k = i; k <= j; k++) {
        if (d[k] < d[apex]) apex = k;
      }
      final apexFrame = samples[apex].frame;
      final runStartFrame = samples[i].frame;
      final runEndFrame = samples[j].frame;

      // Did the ball travel from far away into the rim (a real shot), or was it
      // just loitering near the rim? Check the lead-up window.
      final leadFloor = apexFrame - lead;
      double maxDBefore = 0;
      for (int k = 0; k <= apex; k++) {
        if (samples[k].frame >= leadFloor && d[k] > maxDBefore) {
          maxDBefore = d[k];
        }
      }
      final hasApproach = maxDBefore >= cfg.farFactor;
      final hasMotion = _motionBetween(frames, leadFloor, apexFrame);

      if (hasApproach || hasMotion) {
        final start = (runStartFrame - lead).clamp(0, frames.length - 1);
        final end = (runEndFrame + trail).clamp(0, frames.length - 1);
        windows.add(ShotWindow(
          startIndex: start,
          endIndex: end,
          hoop: rim.center,
          hoopBBox: rim.bbox,
        ));
      }
      i = j + 1;
    }
    return windows;
  }

  // ---- Release-gated detection ---------------------------------------------

  /// Shots at [rim], each starting at the frame the ball is released from the
  /// shooter's hand and required to then reach the rim.
  static List<ShotWindow> _detectReleasedShots(
    List<FrameData> frames,
    _Rim rim,
    ShotDetectorConfig cfg,
    int trail,
  ) {
    final rimWidth = rim.bbox.width.abs().clamp(10.0, 100000.0);
    final samples = <ReleaseSample>[
      for (final f in frames)
        () {
          final ball = _ballOf(f);
          return ReleaseSample(
            ball: ball,
            hand: _shooterHand(f, ball),
            shootingMotion: f.isShootingMotion,
            scale: rimWidth,
          );
        }(),
    ];

    final windows = <ShotWindow>[];
    for (final rel in ReleaseDetector.findAll(samples)) {
      final w = _windowFromRelease(frames, rel, rim, cfg, trail);
      if (w != null) windows.add(w);
    }
    return windows;
  }

  /// Build a window that starts at the release frame [rel] and runs until the
  /// ball leaves the rim (or the shot times out). Returns null if the released
  /// ball never actually reached this rim — a shot aimed elsewhere.
  static ShotWindow? _windowFromRelease(
    List<FrameData> frames,
    int rel,
    _Rim rim,
    ShotDetectorConfig cfg,
    int trail,
  ) {
    final rimWidth = rim.bbox.width.abs().clamp(10.0, 100000.0);
    final relTime = frames[rel].timestamp;
    var approached = false;
    var lastNear = rel;
    for (int k = rel; k < frames.length; k++) {
      if (frames[k].timestamp - relTime > cfg.maxShotSeconds) break;
      final b = _ballOf(frames[k]);
      if (b == null) continue;
      final dist = (b - rim.center).distance / rimWidth;
      if (dist < cfg.approachFactor) {
        approached = true;
        lastNear = k;
      } else if (approached && dist > cfg.farFactor) {
        break; // reached the rim and clearly left again
      }
    }
    if (!approached) return null; // released, but not toward this rim
    final end = (lastNear + trail).clamp(0, frames.length - 1);
    return ShotWindow(
      startIndex: rel,
      endIndex: end,
      hoop: rim.center,
      hoopBBox: rim.bbox,
    );
  }

  static Offset? _ballOf(FrameData f) =>
      f.detections.where((d) => d.isBall).firstOrNull?.center;

  /// The shooter's shooting hand: the wrist nearest the ball (or the higher
  /// wrist if the ball isn't seen). Poses stored upstream already prioritise the
  /// ball-holder, so `poses.first` is the shooter.
  static Offset? _shooterHand(FrameData f, Offset? ball) {
    final pose = (f.poses?.isNotEmpty ?? false) ? f.poses!.first : null;
    if (pose == null) return null;
    final rw = pose.landmarks[PoseLandmarkType.rightWrist];
    final lw = pose.landmarks[PoseLandmarkType.leftWrist];
    final r = rw != null ? Offset(rw.x, rw.y) : null;
    final l = lw != null ? Offset(lw.x, lw.y) : null;
    if (r == null) return l;
    if (l == null) return r;
    if (ball != null) {
      return (r - ball).distance <= (l - ball).distance ? r : l;
    }
    return r.dy <= l.dy ? r : l; // the higher (raised) wrist
  }

  // ---- Motion fallback ------------------------------------------------------

  static List<ShotWindow> _motionWindows(
    List<FrameData> frames,
    List<_Rim> rims,
    ShotDetectorConfig cfg,
    int lead,
    int trail,
  ) {
    final windows = <ShotWindow>[];
    int i = 0;
    while (i < frames.length) {
      if (!frames[i].isShootingMotion) {
        i++;
        continue;
      }
      int j = i;
      while (j + 1 < frames.length && frames[j + 1].isShootingMotion) {
        j++;
      }
      final start = (i - (lead ~/ 2)).clamp(0, frames.length - 1);
      final end = (j + trail).clamp(0, frames.length - 1);
      // Attach the rim the ball ends up nearest to (best effort).
      final rim = _nearestRimToWindow(frames, start, end, rims);
      windows.add(ShotWindow(
        startIndex: start,
        endIndex: end,
        hoop: rim?.center,
        hoopBBox: rim?.bbox,
      ));
      i = j + 1;
    }

    final merged = _mergeOverlapping(windows);
    return merged
        .where((w) =>
            w.length >= cfg.minShotFrames &&
            _ballCount(frames, w) >= cfg.minBallPoints)
        .toList();
  }

  /// The clustered rim whose centre is closest to [frameCenter] — i.e. the hoop
  /// the user framed in the middle. Mirror of the live tracker's per-frame
  /// `centerMostRim`, but over rims already averaged across the whole clip.
  static _Rim? _centerMostRim(List<_Rim> rims, Offset frameCenter) {
    _Rim? best;
    var bestDistance = double.infinity;
    for (final r in rims) {
      final distance = (r.center - frameCenter).distanceSquared;
      if (distance < bestDistance) {
        bestDistance = distance;
        best = r;
      }
    }
    return best;
  }

  static _Rim? _nearestRimToWindow(
    List<FrameData> frames,
    int start,
    int end,
    List<_Rim> rims,
  ) {
    if (rims.isEmpty) return null;
    if (rims.length == 1) return rims.first;
    // Use the ball's last known position in the window as the anchor.
    Offset? lastBall;
    for (int k = start; k <= end && k < frames.length; k++) {
      final b = frames[k].detections.where((x) => x.isBall).firstOrNull;
      if (b != null) lastBall = b.center;
    }
    if (lastBall == null) {
      return rims.reduce((a, b) => a.count >= b.count ? a : b);
    }
    final anchor = lastBall;
    return rims.reduce(
      (a, b) => (a.center - anchor).distance <= (b.center - anchor).distance
          ? a
          : b,
    );
  }

  // ---- Helpers --------------------------------------------------------------

  static List<_BallSample> _ballSamples(List<FrameData> frames) {
    final out = <_BallSample>[];
    for (int idx = 0; idx < frames.length; idx++) {
      final b = frames[idx].detections.where((d) => d.isBall).firstOrNull;
      if (b != null) out.add(_BallSample(idx, b.center));
    }
    return out;
  }

  static bool _motionBetween(List<FrameData> frames, int fromFrame, int toFrame) {
    final lo = fromFrame.clamp(0, frames.length - 1);
    final hi = toFrame.clamp(0, frames.length - 1);
    for (int k = lo; k <= hi; k++) {
      if (frames[k].isShootingMotion) return true;
    }
    return false;
  }

  static int _ballCount(List<FrameData> frames, ShotWindow w) {
    int n = 0;
    for (int k = w.startIndex; k <= w.endIndex && k < frames.length; k++) {
      if (frames[k].detections.any((d) => d.isBall)) n++;
    }
    return n;
  }

  static double _medianDt(List<FrameData> frames) {
    if (frames.length < 2) return 1 / 30.0;
    final diffs = <double>[];
    for (int i = 1; i < frames.length; i++) {
      final dt = frames[i].timestamp - frames[i - 1].timestamp;
      if (dt > 0) diffs.add(dt);
    }
    if (diffs.isEmpty) return 1 / 30.0;
    diffs.sort();
    final mid = diffs[diffs.length ~/ 2];
    return mid > 0 ? mid : 1 / 30.0;
  }

  static List<ShotWindow> _mergeOverlapping(List<ShotWindow> windows) {
    if (windows.length < 2) return List.of(windows);
    final sorted = List.of(windows)
      ..sort((a, b) => a.startIndex.compareTo(b.startIndex));
    final out = <ShotWindow>[sorted.first];
    for (int i = 1; i < sorted.length; i++) {
      final w = sorted[i];
      final last = out.last;
      if (w.startIndex <= last.endIndex) {
        out[out.length - 1] = ShotWindow(
          startIndex: last.startIndex,
          endIndex: w.endIndex > last.endIndex ? w.endIndex : last.endIndex,
          hoop: last.hoop ?? w.hoop,
          hoopBBox: last.hoopBBox ?? w.hoopBBox,
        );
      } else {
        out.add(w);
      }
    }
    return out;
  }

  static List<ShotWindow> _enforceRefractory(
    List<ShotWindow> windows,
    List<FrameData> frames,
    double refractorySeconds,
  ) {
    if (windows.length < 2) return List.of(windows);
    final sorted = List.of(windows)
      ..sort((a, b) => a.startIndex.compareTo(b.startIndex));
    final out = <ShotWindow>[sorted.first];
    for (int i = 1; i < sorted.length; i++) {
      final w = sorted[i];
      final last = out.last;
      final gap = frames[w.startIndex.clamp(0, frames.length - 1)].timestamp -
          frames[last.endIndex.clamp(0, frames.length - 1)].timestamp;
      if (gap < refractorySeconds) {
        // Same shot rattling around the rim — merge.
        out[out.length - 1] = ShotWindow(
          startIndex: last.startIndex,
          endIndex: w.endIndex > last.endIndex ? w.endIndex : last.endIndex,
          hoop: last.hoop ?? w.hoop,
          hoopBBox: last.hoopBBox ?? w.hoopBBox,
        );
      } else {
        out.add(w);
      }
    }
    return out;
  }
}
