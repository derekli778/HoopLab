import 'package:flutter_test/flutter_test.dart';
import 'package:google_mlkit_pose_detection/google_mlkit_pose_detection.dart';
import 'package:hooplab/utils/shooting_pose_detector.dart';

/// A pose from just the landmarks given, as (x, y) in image pixels (y down).
Pose pose(Map<PoseLandmarkType, (double, double)> points) => Pose(
      landmarks: {
        for (final e in points.entries)
          e.key: PoseLandmark(
            type: e.key,
            x: e.value.$1,
            y: e.value.$2,
            z: 0,
            likelihood: 0.99,
          ),
      },
    );

void main() {
  // Constructing it only creates the Dart wrapper; nothing native runs until
  // an image is processed.
  final detector = ShootingPoseDetector();

  test('an arm extending overhead scores as a full shooting motion', () {
    // Elbow bent ~129°: inside the 80–170° band of an arm still extending into
    // the shot (a dead-straight arm sits outside it).
    final p = pose({
      PoseLandmarkType.rightShoulder: (300, 400),
      PoseLandmarkType.rightElbow: (340, 340),
      PoseLandmarkType.rightWrist: (315, 260),
    });
    expect(detector.scoreShootingMotion(p), closeTo(1.0, 1e-9));
  });

  test('an arm hanging down scores zero', () {
    final p = pose({
      PoseLandmarkType.rightShoulder: (300, 400),
      PoseLandmarkType.rightElbow: (305, 480),
      PoseLandmarkType.rightWrist: (308, 560),
    });
    expect(detector.scoreShootingMotion(p), 0.0);
  });

  test('a left-handed shot scores the same as its right-handed mirror', () {
    final right = pose({
      PoseLandmarkType.rightShoulder: (300, 400),
      PoseLandmarkType.rightElbow: (330, 340),
      PoseLandmarkType.rightWrist: (320, 270),
    });
    final left = pose({
      PoseLandmarkType.leftShoulder: (-300, 400),
      PoseLandmarkType.leftElbow: (-330, 340),
      PoseLandmarkType.leftWrist: (-320, 270),
    });
    expect(
      detector.scoreShootingMotion(left),
      closeTo(detector.scoreShootingMotion(right), 1e-9),
    );
    expect(detector.scoreShootingMotion(left), greaterThan(0.5));
  });

  test('missing landmarks score zero instead of throwing', () {
    expect(detector.scoreShootingMotion(pose({})), 0.0);
    // A wrist with no shoulder can't be judged as raised.
    expect(
      detector.scoreShootingMotion(
        pose({PoseLandmarkType.rightWrist: (300, 100)}),
      ),
      0.0,
    );
  });

  test('a raised wrist with no visible elbow still counts, without the angle',
      () {
    final p = pose({
      PoseLandmarkType.rightShoulder: (300, 400),
      PoseLandmarkType.rightWrist: (300, 300),
    });
    // Wrist above shoulder (0.45) + well extended (0.30), no elbow term.
    expect(detector.scoreShootingMotion(p), closeTo(0.75, 1e-9));
  });

  test('both arms raised together get the set-shot bonus, capped at 1', () {
    final p = pose({
      PoseLandmarkType.rightShoulder: (340, 400),
      PoseLandmarkType.rightWrist: (330, 300),
      PoseLandmarkType.leftShoulder: (260, 400),
      PoseLandmarkType.leftWrist: (270, 300),
    });
    expect(detector.scoreShootingMotion(p), closeTo(0.90, 1e-9));
  });
}
