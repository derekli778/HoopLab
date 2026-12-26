import 'dart:ui' show Size;

import 'package:flutter_test/flutter_test.dart';
import 'package:hooplab/models/clip.dart';
import 'package:hooplab/models/live_workout.dart';
import 'package:hooplab/models/recording_mode.dart';
import 'package:hooplab/services/audio_feedback.dart';
import 'package:hooplab/utils/court_map.dart';
import 'package:hooplab/utils/live_shot_tracker.dart';

/// End-to-end pass over the live workout: frames in one end, a saved workout and
/// a shot map out the other.
///
/// The per-unit tests each cover one link (does the tracker score this arc, does
/// the model add up, does the projection land on the floor). This walks the
/// whole chain the way the live page does — a multi-shot run on one clock,
/// through the same record-building the page performs, then save/reload and the
/// court map — because the failures that survive unit tests live in the joins:
/// a clock that lets the refractory swallow the next shot, counters that drift
/// from the saved list, a release spot that normalises into the wrong space.

Detection _det(
  String label,
  Offset c, {
  double w = 20,
  double h = 20,
  double confidence = 0.9,
}) =>
    Detection(
      trackId: 0,
      bbox: BoundingBox(
        x1: c.dx - w / 2,
        y1: c.dy - h / 2,
        x2: c.dx + w / 2,
        y2: c.dy + h / 2,
      ),
      confidence: confidence,
      timestamp: 0,
      label: label,
    );

const _rim = Offset(100, 100);
Detection _rimDet() => _det('rim', _rim, w: 60, h: 45);

// A made shot: arcs in, drops through the ring, is lost in the net for a couple
// of frames (the occlusion that signals going through), reappears below.
const _makePath = <Offset?>[
  Offset(300, 60),
  Offset(200, 80),
  Offset(140, 95),
  Offset(100, 100),
  null,
  null,
  Offset(80, 200),
  Offset(40, 320),
];

// A miss: comes in near the rim but stays wide and never crosses the opening.
// The last point carries it clear of the rim zone on either rig's re-arm radius,
// so the attempt finalises from the arc itself rather than from whatever frame
// happens to come next.
const _missPath = <Offset?>[
  Offset(400, 60),
  Offset(300, 80),
  Offset(240, 95),
  Offset(200, 110),
  Offset(180, 130),
  Offset(170, 160),
  Offset(200, 260),
  Offset(240, 340),
];

/// Drives [LiveShotTracker] on a single running clock and mirrors exactly what
/// `_LiveWorkoutPageState._onResult` does with each event, so whatever this
/// accumulates is what the page would have saved.
class _LiveRun {
  /// Camera frame the detections live in, and the gap between them (~10 fps,
  /// matching the paths the tracker tests use).
  static const Size frameSize = Size(640, 480);
  static const double step = 0.1;

  final LiveShotTracker tracker;

  final List<LiveShotRecord> records = [];
  int bestStreak = 0;
  double _t = 0;

  _LiveRun(this.tracker);

  Offset get _frameCenter => Offset(frameSize.width / 2, frameSize.height / 2);

  void _frame(Offset? ball) {
    final event = tracker.onDetections(
      [_rimDet(), if (ball != null) _det('ball', ball)],
      _t,
      frameCenter: _frameCenter,
    );
    _t += step;
    if (event == null) return;

    if (event.streak > bestStreak) bestStreak = event.streak;

    // The page normalises the pixel release spot against the frame so the shot
    // map does not depend on the camera's resolution.
    Offset? spot;
    final raw = event.releaseSpot;
    if (raw != null && frameSize.width > 0 && frameSize.height > 0) {
      spot = Offset(
        (raw.dx / frameSize.width).clamp(0.0, 1.0),
        (raw.dy / frameSize.height).clamp(0.0, 1.0),
      );
    }
    records.add(LiveShotRecord(
      made: event.made,
      shotType: event.shotType,
      spot: spot,
      releaseFromRim: event.releaseFromRim,
    ));
  }

  /// Ball parked well outside the rim's vicinity: arms the tracker and lets the
  /// refractory window expire — the walk back out before the next attempt.
  void _rest() {
    for (var i = 0; i < 18; i++) {
      _frame(const Offset(560, 300));
    }
  }

  /// Walk out with the ball, then take a shot — the order a real attempt
  /// happens in. The tracker only counts an attempt that started from clearly
  /// away from the rim, so a run that opens mid-arc is not a run it should score.
  void shoot({required bool made}) {
    _rest();
    for (final p in made ? _makePath : _missPath) {
      _frame(p);
    }
  }

  LiveWorkout build() => LiveWorkout(
        id: 'run-1',
        createdAt: DateTime(2026, 7, 29, 10, 30),
        mode: RecordingMode.tripod,
        shots: List.of(records),
      );
}

void main() {
  group('live workout end to end', () {
    // Shot script: 5 attempts, 3 made, with a 2-in-a-row streak in the middle.
    const script = [true, false, true, true, false];

    late _LiveRun run;

    setUp(() {
      run = _LiveRun(LiveShotTracker.forMode(RecordingMode.tripod));
      for (final made in script) {
        run.shoot(made: made);
      }
    });

    test('every attempt in the run is scored exactly once', () {
      // The join that breaks first: back-to-back shots on one clock, where the
      // refractory window or a stale rim lock silently drops attempts.
      expect(run.tracker.total, script.length);
      expect(run.records.length, script.length);
      expect(
        [for (final r in run.records) r.made],
        script,
        reason: 'scored verdicts should follow the script in order',
      );
    });

    test('tracker counters agree with the record it hands the page', () {
      final workout = run.build();
      expect(workout.total, run.tracker.total);
      expect(workout.makes, run.tracker.makes);
      expect(workout.misses, run.tracker.misses);
      expect(workout.makes, 3);
      expect(workout.misses, 2);
      expect(workout.makePercentage, closeTo(60, 0.001));
    });

    test('best streak seen live matches the saved workout', () {
      // The page tracks the running best itself; the summary recomputes it from
      // the saved shots. They must not disagree.
      expect(run.build().longestStreak, run.bestStreak);
      expect(run.bestStreak, 2);
    });

    test('release spots normalise into the frame, not out of it', () {
      final located = run.build().locatedShots;
      expect(located, isNotEmpty, reason: 'shots should carry a release spot');
      for (final s in located) {
        expect(s.spot!.dx, inInclusiveRange(0.0, 1.0));
        expect(s.spot!.dy, inInclusiveRange(0.0, 1.0));
      }
    });

    test('survives a save/reload round trip unchanged', () {
      final workout = run.build();
      final reloaded = LiveWorkout.fromJson(workout.toJson());

      expect(reloaded.total, workout.total);
      expect(reloaded.makes, workout.makes);
      expect(reloaded.longestStreak, workout.longestStreak);
      expect(reloaded.mode, workout.mode);
      expect(
        [for (final s in reloaded.shots) s.made],
        [for (final s in workout.shots) s.made],
      );
      expect(
        [for (final s in reloaded.shots) s.releaseFromRim],
        [for (final s in workout.shots) s.releaseFromRim],
      );
    });

    test('the saved workout projects onto the half court', () {
      final map = CourtShotMapper.fromLiveWorkout(run.build());
      expect(map.shots.length + map.unlocated, run.records.length);
      expect(map.shots, isNotEmpty, reason: 'shots should land on the floor');
      for (final s in map.shots) {
        expect(
          HalfCourt.contains(s.spot, slack: 1),
          isTrue,
          reason: '${s.spot} should sit on the half court',
        );
      }
    });

    test('a reload of the saved workout maps the same as the live one', () {
      final live = CourtShotMapper.fromLiveWorkout(run.build());
      final reloaded = CourtShotMapper.fromLiveWorkout(
        LiveWorkout.fromJson(run.build().toJson()),
      );
      expect(reloaded.shots.length, live.shots.length);
      expect(reloaded.unlocated, live.unlocated);
    });

    test('reset clears the run so a second workout starts clean', () {
      run.tracker.reset();
      run.records.clear();
      expect(run.tracker.total, 0);
      expect(run.tracker.makes, 0);
      expect(run.tracker.streak, 0);

      run.shoot(made: true);
      expect(run.tracker.total, 1);
      expect(run.records.single.made, isTrue);
    });
  });

  group('live workout on the ground rig', () {
    test('the same run scores on the ground rig too', () {
      final run = _LiveRun(LiveShotTracker.forMode(RecordingMode.ground));
      for (final made in [true, false, true]) {
        run.shoot(made: made);
      }
      expect(run.tracker.total, 3);
      expect(run.tracker.makes, 2);
      expect([for (final r in run.records) r.made], [true, false, true]);
    });
  });

  group('LiveFeedbackPrefs round trip', () {
    test('a normal selection survives encode/decode', () {
      final decoded = decodeLiveFeedbackPrefs(
        encodeLiveFeedbackPrefs(
          {LiveFeedbackType.makeMiss, LiveFeedbackType.streak},
          true,
        ),
      );
      expect(
        decoded.enabled,
        {LiveFeedbackType.makeMiss, LiveFeedbackType.streak},
      );
      expect(decoded.audioOn, isTrue);
    });

    test('turning every callout off persists as off', () {
      // Regression: an empty selection used to encode to nothing, which loaded
      // back as "no saved preference" and switched the make/miss call on again.
      final decoded = decodeLiveFeedbackPrefs(
        encodeLiveFeedbackPrefs(<LiveFeedbackType>{}, true),
      );
      expect(decoded.enabled, isNotNull);
      expect(decoded.enabled, isEmpty);
    });

    test('a muted workout stays muted', () {
      final decoded = decodeLiveFeedbackPrefs(
        encodeLiveFeedbackPrefs({LiveFeedbackType.total}, false),
      );
      expect(decoded.audioOn, isFalse);
      expect(decoded.enabled, {LiveFeedbackType.total});
    });

    test('unmuting persists too', () {
      final decoded = decodeLiveFeedbackPrefs(
        encodeLiveFeedbackPrefs({LiveFeedbackType.total}, true),
      );
      expect(decoded.audioOn, isTrue);
    });

    test('a file written before the version marker still loads', () {
      final decoded = decodeLiveFeedbackPrefs('makeMiss\nstreak');
      expect(decoded.enabled, {
        LiveFeedbackType.makeMiss,
        LiveFeedbackType.streak,
      });
      expect(decoded.audioOn, isTrue);
    });

    test('an empty legacy file keeps the default rather than reading as none',
        () {
      // Nothing was recorded, so there is no selection to restore.
      expect(decodeLiveFeedbackPrefs('').enabled, isNull);
    });

    test('unknown lines are ignored', () {
      final decoded = decodeLiveFeedbackPrefs('v2\nmakeMiss\nbogus');
      expect(decoded.enabled, {LiveFeedbackType.makeMiss});
    });
  });
}
