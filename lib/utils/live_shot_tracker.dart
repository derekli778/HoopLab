import 'dart:ui';

import 'package:flutter/foundation.dart';
import 'package:hooplab/models/clip.dart';
import 'package:hooplab/models/recording_mode.dart';
import 'package:hooplab/utils/ball_tracker.dart';
import 'package:hooplab/utils/court_map.dart';
import 'package:hooplab/utils/make_detector.dart';
import 'package:hooplab/utils/release_detector.dart';
import 'package:hooplab/utils/rim_selection.dart';
import 'package:hooplab/utils/shot_type_classifier.dart';

/// Emitted the moment a live shot is scored.
class LiveShotEvent {
  final bool made;
  final int total;
  final int makes;
  final int misses;
  final int streak; // current consecutive makes
  final ShotType shotType; // layup / jump shot / floater

  /// Which rule decided the verdict — 'through the rim', 'net swish',
  /// 'made label', 'rim-out', 'no rim entry', 'unconfirmed'. Shown live so a
  /// wrong call can be traced to the rule that made it without a video trawl.
  final String method;

  /// Where the shot was released from, in the detections' pixel space, or null
  /// when the launch could not be located. From the fixed corner camera this
  /// screen position is a stand-in for the spot on the floor the shot was taken
  /// from, so a workout's release spots form a rough shot map. The live view
  /// normalises it against the frame size before storing it.
  final Offset? releaseSpot;

  /// The same release point measured **from the rim, in rim widths**. Because
  /// the rim is a known 1.5 ft wide, this is a real angular measurement rather
  /// than a screen position, which is what lets the shot map project it back
  /// onto a half court without knowing anything about the camera.
  final Offset? releaseFromRim;

  const LiveShotEvent({
    required this.made,
    required this.total,
    required this.makes,
    required this.misses,
    required this.streak,
    this.shotType = ShotType.unknown,
    this.method = '',
    this.releaseSpot,
    this.releaseFromRim,
  });
}

/// One buffered frame of an in-progress attempt: the tracked ball's position
/// (null when the ball was not seen that frame) and the time it was captured.
class _Sample {
  final double time;
  final Offset? pos;
  const _Sample(this.time, this.pos);
}

/// Real-time (streaming) shot + make/miss detector for the live workout mode.
///
/// Fed one frame of detections at a time, it returns a [LiveShotEvent] exactly
/// on the frame a shot is finalised (otherwise null).
///
/// ## What counts as a shot
///
/// Ball-to-rim distance alone does **not** make a shot. Standing under the
/// basket holding the ball, dribbling in the paint, or another player's ball
/// drifting past the hoop all put a ball inside the rim's pixel vicinity, and
/// scoring those was why the counter ran up without anyone shooting. An attempt
/// is therefore segmented as before —
///
///  * **armed** when the ball is far from the rim (ready for a new attempt),
///  * **at-rim** once it enters the rim's vicinity,
///  * **finalised** when the ball leaves the rim region (or is lost in the net),
///
/// — but is only *counted* if the buffered window also looks like a shot rather
/// than a ball being carried around: see [_looksLikeAShot]. Anything else is
/// discarded silently.
///
/// ## What it looks at
///
/// Exactly one hoop ([RimLock]) and exactly one ball ([BallTracker]) are
/// followed. Both lock on and stay locked: other hoops in the gym cannot steal
/// the rim, and other players' balls cannot steal the ball track. Only the
/// tracked ball and `made` labels next to the tracked rim are buffered, so
/// nothing downstream can be misled by detections belonging to another court.
///
/// ## Make or miss
///
/// The decision is delegated to [MakeDetector] — the same detection the offline
/// viewer uses — so a live shot and the same shot re-analysed from video score
/// identically. The tracker hands it the buffered window plus the smoothed rim
/// opening. A make there means the ball **fell through the rim**: through the
/// opening, descending, and out the bottom.
class LiveShotTracker {
  final double approachFactor; // enter rim vicinity below this × rim width
  final double farFactor; // re-arm above this × rim width
  final double refractorySeconds;

  /// Minimum tracked-ball sightings in an attempt window. Fewer than this and
  /// there is not enough trajectory to call anything.
  final int minBallSamples;

  /// Minimum peak ball speed during the attempt, in **rim widths per second**
  /// (scale-invariant, so it holds at any distance or resolution). A shot near
  /// the rim runs ~9–11; a ball being carried or held runs ~3.
  final double minShotSpeed;

  /// Ignore the gap between two ball sightings further apart than this when
  /// measuring speed. When the ball track coasts out and re-seeds, the jump
  /// between the old and new position is not motion — measuring across it
  /// fabricated the shot speed that let dribbling through the gate.
  final double maxSampleGapSeconds;

  /// The ball must reach at least the rim's centre height at some point. A
  /// dribbled or carried ball never does; every real attempt does.
  final bool requireRimHeight;

  /// How many times the ball may reverse vertical direction during an attempt.
  /// A shot turns over once — up to the apex, then down. Dribbling turns over on
  /// every bounce, which is the signature that separates the two even when the
  /// camera angle lifts a dribbled ball up to rim height on screen.
  ///
  /// Set to 3 rather than 1 so a shot that *rattles* on the rim before dropping
  /// is still counted; sustained dribbling clears that comfortably, since the
  /// attempt window holds several seconds of bounces.
  final int maxVerticalReversals;

  /// How far (× rim width) the ball must travel against its current direction
  /// for that to count as a reversal rather than tracking jitter.
  final double minReversalTravel;

  /// How many frames the model's `shoot` class must fire (near the shooter)
  /// before it satisfies the shooting-motion gate on its own. A single flickered
  /// frame is noise, and the class flickers during gathers and dribbles.
  final int minShootFrames;

  /// Abandon an attempt if the ball loiters inside the rim zone this long — a
  /// shot passes through in a fraction of a second, a player standing under the
  /// basket does not.
  final double maxAtRimSeconds;

  /// Finalise an attempt when the ball has been lost this long while at the rim
  /// (a swish disappears into the net and may never be re-detected).
  final double lostBallFinaliseSeconds;

  final BallTracker _ball;
  final RimLock _rim;

  LiveShotTracker({
    this.approachFactor = 2.2,
    this.farFactor = 3.2,
    this.refractorySeconds = 1.2,
    this.minBallSamples = 4,
    this.minShotSpeed = 4.5,
    this.maxSampleGapSeconds = 0.25,
    this.requireRimHeight = true,
    this.maxVerticalReversals = 3,
    this.minReversalTravel = 0.5,
    this.minShootFrames = 2,
    this.maxAtRimSeconds = 2.5,
    this.lostBallFinaliseSeconds = 0.7,
    BallTracker? ballTracker,
    RimLock? rimLock,
  })  : _ball = ballTracker ?? BallTracker(),
        _rim = rimLock ?? RimLock();

  /// Real-time tracker tuned for the selected camera rig. Only *segmentation*
  /// (when an attempt is registered) is tuned per mode — the make/miss decision
  /// itself is the same [MakeDetector] logic for every mode. In **ground** mode
  /// the upward tilt foreshortens the vertical axis, so the ball enters the
  /// rim's pixel vicinity a little sooner and is re-armed a little later.
  factory LiveShotTracker.forMode(RecordingMode mode) => switch (mode) {
        RecordingMode.tripod => LiveShotTracker(
            approachFactor: 2.2,
            farFactor: 3.2,
            refractorySeconds: 1.2,
          ),
        RecordingMode.ground => LiveShotTracker(
            approachFactor: 2.5,
            farFactor: 3.4,
            refractorySeconds: 1.2,
          ),
      };

  bool _armed = false;
  bool _atRim = false;
  double _atRimSince = 0;
  double _lastBallTime = -1000;
  double _lastShotTime = -1000;

  /// Why the last finished attempt was discarded, or null if it was counted.
  /// Exposed for diagnostics and tests.
  String? lastRejectReason;

  // Buffered frames of the current attempt, fed to [MakeDetector] on
  // finalisation. Only the tracked ball and nearby `made` labels are kept.
  final List<FrameData> _window = [];
  final List<_Sample> _samples = [];
  // How much of an attempt is buffered, in seconds of video. Kept as time
  // rather than a frame count so the window means the same thing at 30 and
  // 60 fps (it was 150 frames: 5 s at 30 fps but only 2.5 s at 60).
  static const double _maxWindowSeconds = 5.0;

  int total = 0;
  int makes = 0;
  int misses = 0;
  int streak = 0;

  /// Clear everything, counters included.
  void reset() {
    resetTracking();
    total = 0;
    makes = 0;
    misses = 0;
    streak = 0;
  }

  /// Drop the rim/ball locks and any in-progress attempt but keep the score.
  /// Used when the view changes underneath the tracker — switching cameras, for
  /// instance — so stale geometry can't be mistaken for a shot.
  void resetTracking() {
    _rim.reset();
    _ball.reset();
    _armed = false;
    _atRim = false;
    _atRimSince = 0;
    _lastBallTime = -1000;
    _lastShotTime = -1000;
    _window.clear();
    _samples.clear();
    lastRejectReason = null;
  }

  /// Feed one frame. Returns a [LiveShotEvent] on the frame a shot is scored.
  ///
  /// When several rims are in view (adjacent courts, a gym wall of hoops), only
  /// **one** is ever tracked. Pass [frameCenter] — the middle of the frame in
  /// the detections' pixel space — and the tracker locks onto the rim closest
  /// to it, i.e. the hoop the user has centred. Omit it (as the unit tests do)
  /// and it locks onto the highest-confidence rim. Either way the lock is held
  /// across frames, so another hoop can never take over mid-shot.
  LiveShotEvent? onDetections(
    List<Detection> detections,
    double timeSeconds, {
    Offset? frameCenter,
  }) {
    final rimBBox = _rim.update(detections, timeSeconds, frameCenter: frameCenter);
    if (rimBBox == null) return null;
    final rimCenter = rimBBox.toRect().center;
    final rimWidth = _rim.width;

    final ball = _ball.update(detections, timeSeconds, scale: rimWidth);

    // No ball this frame. While an attempt is in flight keep buffering — where
    // the ball was last seen before it vanished is what [MakeDetector] needs to
    // tell a swish (last seen dropping *inside* the ring) from a brick the
    // tracker simply lost — and finalise once it has been gone long enough that
    // it isn't coming back out of the rim zone.
    if (ball == null) {
      if (_atRim) {
        _buffer(detections, null, timeSeconds, rimCenter, rimWidth);
        if (timeSeconds - _lastBallTime > lostBallFinaliseSeconds) {
          return _finalise(rimCenter, rimBBox, rimWidth, timeSeconds);
        }
        if (timeSeconds - _atRimSince > maxAtRimSeconds) _abort('at-rim timeout');
      }
      return null;
    }
    _lastBallTime = timeSeconds;

    final distNorm = (ball.center - rimCenter).distance / rimWidth;

    // Re-arm when the ball is clearly away from the rim, and start a fresh
    // window for the next attempt.
    if (distNorm > farFactor) {
      _armed = true;
      if (!_atRim) {
        _window.clear();
        _samples.clear();
      }
    }

    // Buffer the approach and everything from the rim zone onward — including
    // the frame the ball leaves on, which carries the descent evidence.
    if (_atRim || (_armed && distNorm <= farFactor)) {
      _buffer(detections, ball, timeSeconds, rimCenter, rimWidth);
    }

    if (_armed && !_atRim && distNorm < approachFactor) {
      _atRim = true;
      _atRimSince = timeSeconds;
    }

    if (_atRim) {
      // Finalise once the ball leaves the rim zone. Symmetric to how it entered,
      // so it works whether the ball drops onto the rim (overhead) or rises up
      // through it (front view).
      if (distNorm > approachFactor * 1.3) {
        return _finalise(rimCenter, rimBBox, rimWidth, timeSeconds);
      }
      if (timeSeconds - _atRimSince > maxAtRimSeconds) _abort('at-rim timeout');
    }
    return null;
  }

  /// Keep only what belongs to *this* hoop and *this* ball: the tracked ball,
  /// any `made` label sitting on the tracked rim, and the shooter's `person` and
  /// `shoot` boxes (used to confirm the ball was released from the hands, not
  /// dribbled). Detections from another court never reach [MakeDetector].
  void _buffer(
    List<Detection> detections,
    Detection? ball,
    double time,
    Offset rimCenter,
    double rimWidth,
  ) {
    // The shooter is the person nearest the ball (or, with no ball, nearest the
    // rim) — so another player in frame can't arm the release gate.
    final anchor = ball?.center ?? rimCenter;
    Detection? shooter;
    var bestPersonDist = double.infinity;
    for (final d in detections) {
      if (!d.isPerson) continue;
      final dd = (d.center - anchor).distance;
      if (dd < bestPersonDist) {
        bestPersonDist = dd;
        shooter = d;
      }
    }
    // Only a `shoot` box on *this* shooter counts. Taking any `shoot` in frame
    // let a bystander's motion — or the class flickering on another player —
    // satisfy the shooting-motion gate for someone else's attempt.
    final shoot = shooter == null
        ? null
        : detections.where((d) {
            if (!d.isShoot) return false;
            final b = shooter!.bbox;
            final padX = (b.x2 - b.x1).abs() * 0.5;
            final padY = (b.y2 - b.y1).abs() * 0.5;
            return d.center.dx >= b.x1 - padX &&
                d.center.dx <= b.x2 + padX &&
                d.center.dy >= b.y1 - padY &&
                d.center.dy <= b.y2 + padY;
          }).firstOrNull;

    final keep = <Detection>[
      if (ball != null) ball,
      if (shooter != null) shooter,
      if (shoot != null) shoot,
      for (final d in detections)
        if (d.isMade && (d.center - rimCenter).distance <= rimWidth * 2.0) d,
    ];
    _window.add(FrameData(
      frameNumber: _window.length,
      timestamp: time,
      detections: keep,
    ));
    _samples.add(_Sample(time, ball?.center));
    while (_window.isNotEmpty &&
        time - _window.first.timestamp > _maxWindowSeconds) {
      _window.removeAt(0);
      _samples.removeAt(0);
    }
  }

  void _abort(String reason) {
    lastRejectReason = reason;
    _atRim = false;
    _armed = false;
    _window.clear();
    _samples.clear();
  }

  /// End the current attempt: count it if it looks like a shot, drop it if not.
  LiveShotEvent? _finalise(
    Offset rimCenter,
    BoundingBox rimBBox,
    double rimWidth,
    double timeSeconds,
  ) {
    if (timeSeconds - _lastShotTime <= refractorySeconds) {
      // Same shot still rattling around the rim — not a second attempt.
      _abort('refractory');
      return null;
    }

    final reason = _looksLikeAShot(rimCenter, rimWidth);
    if (reason != null) {
      debugPrint('🚫 Live: ignored non-shot near the rim ($reason)');
      _abort(reason);
      return null;
    }

    final ballPoints = [for (final s in _samples) if (s.pos != null) s.pos!];
    final result = _scoreWindow(rimCenter, rimBBox, rimWidth, ballPoints);
    final made = result.made;
    final releaseSpot = releaseSpotOf(ballPoints, rimCenter);
    // Same point in rim widths from the rim: the camera-free unit the shot map
    // projects back onto the court.
    final releaseFromRim = releaseSpot == null || rimWidth <= 0
        ? null
        : (releaseSpot - rimCenter) / rimWidth;
    _logAttempt(result, rimCenter, rimBBox, rimWidth);

    // Shot type (layup / jump shot / floater) from the same buffered arc. Purely
    // geometric — no pose is available live — so it matches the offline label.
    final shotType = ShotTypeClassifier.classify(
      ballTrajectory: ballPoints,
      rimCenter: rimCenter,
      rimWidth: rimWidth,
    ).type;

    total++;
    if (made) {
      makes++;
      streak++;
    } else {
      misses++;
      streak = 0;
    }
    _lastShotTime = timeSeconds;
    lastRejectReason = null;
    _atRim = false;
    _armed = false;
    _window.clear();
    _samples.clear();
    return LiveShotEvent(
      made: made,
      total: total,
      makes: makes,
      misses: misses,
      streak: streak,
      shotType: shotType,
      method: result.method,
      releaseSpot: releaseSpot,
      releaseFromRim: releaseFromRim,
    );
  }

  /// Dump the finalised attempt: the rim, the deciding rule, and the ball path
  /// in rim-relative units (x and y as multiples of the rim width from its
  /// centre, so a trace is readable without knowing the camera resolution).
  /// `.` marks a frame where the ball was not detected. This is what turns "it
  /// called my brick a make" into a specific rule and a specific path.
  void _logAttempt(
    MakeResult result,
    Offset rimCenter,
    BoundingBox rimBBox,
    double rimWidth,
  ) {
    final path = StringBuffer();
    for (final s in _samples) {
      final p = s.pos;
      if (p == null) {
        path.write('. ');
        continue;
      }
      final dx = (p.dx - rimCenter.dx) / rimWidth;
      final dy = (p.dy - rimCenter.dy) / rimWidth;
      path.write('(${dx.toStringAsFixed(2)},${dy.toStringAsFixed(2)}) ');
    }
    debugPrint(
      '🏀 ${result.made ? "MAKE" : "MISS"} via "${result.method}" — '
      'rim ${rimWidth.toStringAsFixed(0)}px wide, '
      'box h=${(rimBBox.y2 - rimBBox.y1).abs().toStringAsFixed(0)}px, '
      '${_samples.length} frames\n   path: $path',
    );
  }

  /// Does the buffered window look like a shot, or just a ball near the hoop?
  /// Returns null when it passes, otherwise the reason it was rejected.
  ///
  /// The three tests are deliberately about *motion*, because that is what
  /// separates a shot from the things that used to be miscounted:
  ///  1. enough of the trajectory was actually seen,
  ///  2. the ball moved at shot speed at some point (carrying and holding are
  ///     far slower), and
  ///  3. the ball got up to rim height (dribbling and holding never do).
  String? _looksLikeAShot(Offset rimCenter, double rimWidth) {
    final seen = [for (final s in _samples) if (s.pos != null) s];
    if (seen.length < minBallSamples) return 'only ${seen.length} ball samples';

    var peakSpeed = 0.0;
    var highest = double.infinity; // smallest y == highest point on screen
    for (int i = 0; i < seen.length; i++) {
      final p = seen[i].pos!;
      if (p.dy < highest) highest = p.dy;
      if (i == 0) continue;
      // Skip gaps where the track coasted out and re-seeded: the jump across
      // them is a different ball (or the same ball much later), not motion.
      final dt = seen[i].time - seen[i - 1].time;
      if (dt <= 0 || dt > maxSampleGapSeconds) continue;
      final speed = (p - seen[i - 1].pos!).distance / dt / rimWidth;
      if (speed > peakSpeed) peakSpeed = speed;
    }

    if (peakSpeed < minShotSpeed) {
      return 'too slow (${peakSpeed.toStringAsFixed(1)} rim widths/s)';
    }
    if (requireRimHeight && highest > rimCenter.dy) {
      return 'never reached rim height';
    }

    // A shot rises to one apex and falls. A dribble goes up and down on every
    // bounce, so counting direction changes catches dribbling even when the
    // camera's upward tilt (ground rig) projects a waist-high ball above the
    // rim's screen height and the speed/height tests both pass.
    final reversals = _verticalReversals(seen, rimWidth);
    if (reversals > maxVerticalReversals) {
      return 'ball bounced ($reversals direction changes) — not a shot arc';
    }

    // Shooting-motion gate: when the shooter (a `person` box) is visible, the
    // attempt must show a genuine shooting motion — either the model's `shoot`
    // class fired near the shooter over several frames, or a geometric release
    // was captured (the ball at the hands, then leaving them upward). This
    // rejects a dribble (ball down by the waist, no sustained `shoot`) and a
    // pass/rebound through the rim (ball never at the shooter's hands), which
    // the kinematic tests alone let through. (Two signals because the release
    // itself often happens before the ball is near enough to the rim for the
    // window to have started buffering.) With no person detected we fall back to
    // the kinematic tests only.
    final hasPerson = _window.any((f) => f.detections.any((d) => d.isPerson));
    if (hasPerson) {
      final shootFrames =
          _window.where((f) => f.detections.any((d) => d.isShoot)).length;
      final hasShoot = shootFrames >= minShootFrames;
      final samples = <ReleaseSample>[
        for (int i = 0; i < _window.length; i++)
          _releaseSample(_window[i], _samples[i].pos, rimWidth),
      ];
      final hasRelease =
          ReleaseDetector.findRelease(samples, config: _liveRelease) != null;
      if (!hasShoot && !hasRelease) {
        return 'no shooting motion / release from the shooter';
      }
    }
    return null;
  }

  /// Release tuning for the live rig. Distances are measured against the
  /// **shooter's own body height** rather than the rim width, because the two
  /// scale completely differently with distance from the camera: a shooter under
  /// the basket and one at the arc have very different body-to-rim pixel ratios,
  /// while the ball-to-head distance at release is always about the same
  /// fraction of a body.
  static const _liveRelease = ReleaseConfig(
    holdRadiusFactor: 0.33, // × body height — head down to roughly mid-chest
    lookAheadFrames: 12,
    minUpFrames: 3,
    minRiseFactor: 0.35, // × body height (~60 cm); a dribble bounce is less
    motionWindowFrames: 4,
  );

  /// Fraction of the body box, measured down from its top, within which the ball
  /// counts as being **up at the shooter's head** — a shooting position. Below
  /// it the ball is at the waist or the floor, i.e. being dribbled or carried.
  static const _shoulderFraction = 0.25;

  ReleaseSample _releaseSample(FrameData f, Offset? ball, double rimWidth) {
    final person = f.detections.where((d) => d.isPerson).firstOrNull;
    if (person == null) return ReleaseSample(ball: ball, scale: rimWidth);

    final height = (person.bbox.y2 - person.bbox.y1).abs().clamp(1.0, 100000.0);
    final width = (person.bbox.x2 - person.bbox.x1).abs();
    // Top-centre of the person box ≈ where the hands are at the top of a
    // shooting motion.
    final hand = Offset(person.bbox.centerX, person.bbox.y1);
    // A real shooting motion has the ball up at head height, next to the
    // shooter. Requiring that — instead of the old `hand != null`, which was
    // true on every frame a person was visible and so gated nothing — is what
    // makes this a discriminator: a dribbled ball is down at the waist.
    final ballUpAtHead = ball != null &&
        ball.dy <= person.bbox.y1 + height * _shoulderFraction &&
        ball.dx >= person.bbox.x1 - width &&
        ball.dx <= person.bbox.x2 + width;
    final shooting = f.detections.any((d) => d.isShoot) || ballUpAtHead;
    return ReleaseSample(
      ball: ball,
      hand: hand,
      shootingMotion: shooting,
      scale: height,
    );
  }

  /// How many times the ball changed vertical direction by more than
  /// [minReversalTravel] rim widths — one turn for a shot, one per bounce for a
  /// dribble.
  int _verticalReversals(List<_Sample> seen, double rimWidth) {
    final threshold = minReversalTravel * rimWidth;
    var reversals = 0;
    var direction = 0; // -1 = rising on screen, +1 = falling
    var pivot = seen.first.pos!.dy;
    for (int i = 1; i < seen.length; i++) {
      final y = seen[i].pos!.dy;
      final travel = y - pivot;
      if (travel <= -threshold) {
        if (direction == 1) reversals++;
        direction = -1;
        pivot = y;
      } else if (travel >= threshold) {
        if (direction == -1) reversals++;
        direction = 1;
        pivot = y;
      } else if ((direction == -1 && y < pivot) ||
          (direction == 1 && y > pivot)) {
        pivot = y; // still going the same way — trail the turning point
      }
    }
    return reversals;
  }

  /// Run the shared [MakeDetector] over the buffered attempt window.
  MakeResult _scoreWindow(
    Offset rimCenter,
    BoundingBox rimBBox,
    double rimWidth,
    List<Offset> ballPoints,
  ) {
    return MakeDetector.detect(
      frames: _window,
      ballPoints: ballPoints,
      rimCenter: rimCenter,
      rimBBox: rimBBox,
      rimRadius: rimWidth / 2,
    );
  }
}
