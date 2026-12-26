import 'package:flutter_test/flutter_test.dart';
import 'package:hooplab/models/live_workout.dart';
import 'package:hooplab/models/recording_mode.dart';
import 'package:hooplab/models/session.dart';
import 'package:hooplab/utils/court_map.dart';
import 'package:hooplab/utils/shot_type_classifier.dart';

/// Forward model: where a shot taken at [courtSpot] would appear on screen,
/// relative to the rim and in rim widths. This is the projection
/// [CourtProjection.project] inverts, written out independently so the tests can
/// send a known court position through the camera and check it comes back.
Offset onScreen(
  Offset courtSpot,
  CourtProjection projection, {
  ShotType type = ShotType.unknown,
}) {
  final releaseHeight = CourtProjection.releaseHeightFor(type);
  final camera = projection.cameraSpot;
  final toRim = HalfCourt.rim - camera;
  final rimDistance = toRim.distance;
  final forward = toRim / rimDistance;
  final right = Offset(forward.dy, -forward.dx);

  final d = courtSpot - camera;
  final depth = d.dx * forward.dx + d.dy * forward.dy;
  final lateral = d.dx * right.dx + d.dy * right.dy;

  final u = lateral / depth;
  // Screen y grows downward: a point below the lens reads positive.
  final v = -(releaseHeight - projection.cameraHeight) / depth +
      (HalfCourt.rimHeight - projection.cameraHeight) / rimDistance;
  return Offset(u, v) / projection.radiansPerRimWidth;
}

void expectNear(Offset actual, Offset expected, {double feet = 0.5}) {
  expect(
    (actual - expected).distance,
    lessThan(feet),
    reason: 'expected $expected, got $actual',
  );
}

void main() {
  const projection = CourtProjection();

  group('half court dimensions', () {
    test('rim sits inside the paint, in front of the backboard', () {
      expect(HalfCourt.rimFromBaseline,
          greaterThan(HalfCourt.backboardFromBaseline));
      expect(HalfCourt.rimFromBaseline, lessThan(HalfCourt.freeThrowFromBaseline));
      expect(HalfCourt.laneWidth / 2, lessThan(HalfCourt.width / 2));
    });

    test('three-point arc meets the corner segments where they break', () {
      final breakPoint = const Offset(
            HalfCourt.threePointCornerX,
            HalfCourt.threePointCornerY,
          ) -
          HalfCourt.rim;
      // The straight corner line ends exactly on the arc (within an inch).
      expect((breakPoint.distance - HalfCourt.threePointRadius).abs(),
          lessThan(0.1));
    });

    test('classifies twos and threes', () {
      expect(HalfCourt.isThree(const Offset(0, 30)), isTrue); // top of the key
      expect(HalfCourt.isThree(const Offset(23, 4)), isTrue); // corner
      expect(HalfCourt.isThree(const Offset(0, 19)), isFalse); // free throw
      expect(HalfCourt.isThree(HalfCourt.rim), isFalse);
    });
  });

  group('projection', () {
    test('camera stands on the half-court/sideline corner, ~48.7 ft out', () {
      expect(projection.cameraSpot, const Offset(-25, 47));
      expect(projection.cameraToRim, closeTo(48.66, 0.05));
      // A 1.5 ft rim at that range subtends ~1.8°.
      expect(projection.radiansPerRimWidth, closeTo(0.0308, 0.0005));
    });

    test('recovers the spot a shot was taken from', () {
      const spots = [
        Offset(0, 25), // top of the key
        Offset(0, 19), // free-throw line
        Offset(-12, 10), // camera-side block
        Offset(14, 16), // far wing
        Offset(0, 8), // just outside the restricted area
      ];
      for (final spot in spots) {
        final screen = onScreen(spot, projection, type: ShotType.jumpshot);
        final back = projection.project(screen, type: ShotType.jumpshot);
        expect(back, isNotNull, reason: 'no solution for $spot');
        expectNear(back!, spot);
      }
    });

    test('a layup released at rim height lands at the rim', () {
      // Release 9 ft up is 1 ft (⅔ of a rim width) below the 10 ft rim, and
      // level with it on screen means it is the same distance away.
      final spot = projection.project(
        const Offset(0, 2 / 3),
        type: ShotType.layup,
      );
      expect(spot, isNotNull);
      expectNear(spot!, HalfCourt.rim, feet: 0.3);
    });

    test('shots left of the rim on screen are on the far side of the court', () {
      // Filming from the left corner, the camera looks diagonally across the
      // floor, so the far (right-hand) side of the court falls on the left of
      // the frame. Getting this backwards would mirror every map.
      final farSide = projection.project(
        const Offset(-12, 1.2),
        type: ShotType.jumpshot,
      );
      expect(farSide, isNotNull);
      expect(farSide!.dx, greaterThan(2));

      final nearSide = projection.project(
        const Offset(8, 1.2),
        type: ShotType.jumpshot,
      );
      expect(nearSide, isNotNull);
      expect(nearSide!.dx, lessThan(-2));
    });

    test('filming from the other corner mirrors the map', () {
      // Standing on the opposite corner flips the view left-to-right, so the
      // mirrored release must come back as the mirrored spot.
      const other = CourtProjection(side: CourtSide.right);
      const screen = Offset(-9, 1.0);
      final left = projection.project(screen, type: ShotType.jumpshot);
      final right = other.project(
        Offset(-screen.dx, screen.dy),
        type: ShotType.jumpshot,
      );
      expect(left, isNotNull);
      expect(right, isNotNull);
      expectNear(right!, Offset(-left!.dx, left.dy));
    });

    test('the ground rig sees the same court from a lower lens', () {
      final ground = CourtProjection.forMode(RecordingMode.ground);
      expect(ground.cameraHeight, lessThan(1.0));
      const spot = Offset(-6, 18);
      final screen = onScreen(spot, ground, type: ShotType.jumpshot);
      final back = ground.project(screen, type: ShotType.jumpshot);
      expect(back, isNotNull);
      expectNear(back!, spot);
    });

    test('drops releases whose geometry puts them off the floor', () {
      // Far below the rim on screen → the sight line never comes down on the
      // court (an infinitely distant shot).
      expect(projection.project(const Offset(0, 12)), isNull);
      // Miles off to the side → past the sideline.
      expect(projection.project(const Offset(-70, 1)), isNull);
      // Above the rim by a mile → practically on top of the lens.
      expect(projection.project(const Offset(0, -40)), isNull);
    });

    test('a layup is placed nearer the rim than a jump shot on the same ray', () {
      const screen = Offset(-2, 0.9);
      final layup = projection.project(screen, type: ShotType.layup);
      final jumper = projection.project(screen, type: ShotType.jumpshot);
      expect(layup, isNotNull);
      expect(jumper, isNotNull);
      expect(
        (layup! - HalfCourt.rim).distance,
        lessThan((jumper! - HalfCourt.rim).distance),
      );
    });
  });

  group('release spot', () {
    test('is the point on the upswing furthest from the rim', () {
      const rim = Offset(100, 100);
      final path = [
        const Offset(40, 160), // release: low and far from the rim
        const Offset(60, 120),
        const Offset(80, 90), // apex
        const Offset(100, 105), // through the rim, further along
      ];
      expect(releaseSpotOf(path, rim), const Offset(40, 160));
    });

    test('is null with nothing tracked', () {
      expect(releaseSpotOf(const [], Offset.zero), isNull);
    });
  });

  group('mapping saved shots', () {
    SavedShot saved({
      required bool made,
      Offset? hoop,
      double? rimWidth,
      List<Offset> path = const [],
    }) =>
        SavedShot(
          id: 1,
          startTime: 0,
          endTime: 1,
          prediction: made ? 'MAKE' : 'MISS',
          ballTrajectory: path,
          hoopPosition: hoop,
          rimWidth: rimWidth,
          shotType: ShotType.jumpshot,
        );

    test('places a shot from video pixels and the rim width', () {
      const rim = Offset(960, 420);
      const rimWidth = 48.0;
      // A release two rim widths left of the rim and one below it.
      final release = rim + const Offset(-2 * rimWidth, 1 * rimWidth);
      final map = CourtShotMapper.fromSavedShots([
        saved(made: true, hoop: rim, rimWidth: rimWidth, path: [release, rim]),
      ]);
      expect(map.shots, hasLength(1));
      expect(map.unlocated, 0);
      expect(map.shots.single.made, isTrue);
      expect(HalfCourt.contains(map.shots.single.spot), isTrue);
    });

    test('counts shots with no rim scale as unlocated', () {
      final map = CourtShotMapper.fromSavedShots([
        saved(made: true, hoop: const Offset(960, 420), path: const [Offset(0, 0)]),
        saved(made: false, rimWidth: 40, path: const [Offset(0, 0)]),
      ]);
      expect(map.shots, isEmpty);
      expect(map.unlocated, 2);
      expect(map.total, 2);
    });
  });

  group('mapping live workouts', () {
    LiveWorkout workout(List<LiveShotRecord> shots) => LiveWorkout(
          id: 'w',
          createdAt: DateTime(2026, 1, 1),
          mode: RecordingMode.tripod,
          shots: shots,
        );

    test('places shots from the rim-relative release the tracker measured', () {
      final map = CourtShotMapper.fromLiveWorkout(workout([
        const LiveShotRecord(
          made: true,
          shotType: ShotType.jumpshot,
          releaseFromRim: Offset(-3, 0.8),
        ),
        const LiveShotRecord(made: false),
      ]));
      expect(map.shots, hasLength(1));
      expect(map.unlocated, 1);
      expect(map.shots.single.made, isTrue);
      expect(HalfCourt.contains(map.shots.single.spot), isTrue);
    });

    test('falls back to the frame position on older workouts', () {
      // Saved before the tracker recorded a rim-relative release: only the
      // 0–1 frame position is available.
      final map = CourtShotMapper.fromLiveWorkout(workout([
        const LiveShotRecord(
          made: true,
          shotType: ShotType.jumpshot,
          spot: Offset(0.42, 0.52),
        ),
      ]));
      expect(map.shots, hasLength(1));
      expect(HalfCourt.contains(map.shots.single.spot), isTrue);
    });
  });

  test('live shot records round-trip the rim-relative release', () {
    const record = LiveShotRecord(
      made: true,
      shotType: ShotType.floater,
      spot: Offset(0.3, 0.45),
      releaseFromRim: Offset(-2.5, 1.1),
    );
    final restored = LiveShotRecord.fromJson(record.toJson());
    expect(restored.releaseFromRim, const Offset(-2.5, 1.1));
    expect(restored.spot, const Offset(0.3, 0.45));
    expect(LiveShotRecord.fromJson(const LiveShotRecord(made: false).toJson())
        .releaseFromRim, isNull);
  });

  test('saved shots round-trip the rim width', () {
    final shot = SavedShot(
      id: 3,
      startTime: 1,
      endTime: 2,
      prediction: 'MAKE',
      ballTrajectory: const [Offset(1, 2)],
      hoopPosition: const Offset(3, 4),
      rimWidth: 44.5,
    );
    expect(SavedShot.fromJson(shot.toJson()).rimWidth, 44.5);
    final legacy = Map<String, dynamic>.from(shot.toJson())..remove('rim_width');
    expect(SavedShot.fromJson(legacy).rimWidth, isNull);
  });
}
