import 'package:flutter_test/flutter_test.dart';
import 'package:google_mlkit_pose_detection/google_mlkit_pose_detection.dart';
import 'package:hooplab/models/clip.dart';
import 'package:hooplab/utils/shot_detector.dart';

// ---- builders -------------------------------------------------------------

Pose _poseWithWrist(Offset wrist) => Pose(landmarks: {
      PoseLandmarkType.rightWrist: PoseLandmark(
        type: PoseLandmarkType.rightWrist,
        x: wrist.dx,
        y: wrist.dy,
        z: 0,
        likelihood: 0.9,
      ),
    });

/// A frame carrying a shooter pose (wrist), for the release-gated path.
FrameData _frameP(
  int i,
  double fps, {
  Offset? ball,
  Offset? wrist,
  Offset rim = const Offset(100, 100),
  bool motion = false,
}) =>
    FrameData(
      frameNumber: i,
      timestamp: i / fps,
      detections: [
        if (ball != null) _det('ball', ball, 24, 24),
        _det('rim', rim, 60, 45),
      ],
      isShootingMotion: motion,
      poses: wrist != null ? [_poseWithWrist(wrist)] : null,
    );

Detection _det(String label, Offset c, double w, double h) => Detection(
      trackId: 0,
      bbox: BoundingBox(
        x1: c.dx - w / 2,
        y1: c.dy - h / 2,
        x2: c.dx + w / 2,
        y2: c.dy + h / 2,
      ),
      confidence: 0.9,
      timestamp: 0,
      label: label,
    );

FrameData _frame(
  int i,
  double fps, {
  Offset? ball,
  Offset? rim,
  double rimW = 60,
  double rimH = 45,
  bool motion = false,
}) {
  final dets = <Detection>[];
  if (ball != null) dets.add(_det('ball', ball, 24, 24));
  if (rim != null) dets.add(_det('rim', rim, rimW, rimH));
  return FrameData(
    frameNumber: i,
    timestamp: i / fps,
    detections: dets,
    isShootingMotion: motion,
  );
}

List<FrameData> _seq(
  List<Offset?> balls, {
  Offset? rim,
  double fps = 30,
  Set<int> motionFrames = const {},
  double rimW = 60,
}) {
  return [
    for (int i = 0; i < balls.length; i++)
      _frame(
        i,
        fps,
        ball: balls[i],
        rim: rim,
        rimW: rimW,
        motion: motionFrames.contains(i),
      ),
  ];
}

/// far → near-the-rim → far, around rim (100,100) with rim width 60.
List<Offset> _arcToRim() => const [
      Offset(240, 260), // d ~3.5 (far)
      Offset(160, 110), // d ~1.0 (enters rim vicinity)
      Offset(115, 95), // apex
      Offset(105, 120),
      Offset(100, 160),
      Offset(95, 210), // d ~1.8 (still near)
      Offset(92, 260), // d ~2.7 (leaving)
      Offset(300, 360), // far
      Offset(300, 360),
      Offset(300, 360),
    ];

void main() {
  const rim = Offset(100, 100);

  group('ShotDetector — core (corner angle)', () {
    test('a clear arc into the rim is one shot', () {
      final balls = <Offset?>[
        for (int i = 0; i < 10; i++) const Offset(300, 350), // dribble far
        ..._arcToRim(),
      ];
      final shots = ShotDetector.detect(_seq(balls, rim: rim));
      expect(shots.length, 1);
      expect(shots.first.hoop, isNotNull);
    });

    test('works with NO pose/shoot data (ball trajectory alone)', () {
      final balls = <Offset?>[
        for (int i = 0; i < 10; i++) const Offset(300, 350),
        ..._arcToRim(),
      ];
      // motionFrames empty → no pose/shoot signal at all.
      final shots = ShotDetector.detect(_seq(balls, rim: rim));
      expect(shots.length, 1);
    });

    test('dribbling far from the rim yields no shots', () {
      final balls = <Offset?>[
        for (int i = 0; i < 30; i++) Offset(300 + (i % 3) * 10, 350 + (i % 2) * 8),
      ];
      final shots = ShotDetector.detect(_seq(balls, rim: rim));
      expect(shots, isEmpty);
    });

    test('a ball loitering AT the rim (never approached) is not a shot', () {
      // Always within the rim vicinity but never travelled in from far.
      final balls = <Offset?>[for (int i = 0; i < 30; i++) const Offset(110, 110)];
      final shots = ShotDetector.detect(_seq(balls, rim: rim));
      expect(shots, isEmpty);
    });

    test('two well-separated arcs are two shots', () {
      final balls = <Offset?>[
        for (int i = 0; i < 15; i++) const Offset(300, 350),
        ..._arcToRim(), // ~frames 15-24
        for (int i = 0; i < 70; i++) const Offset(300, 350), // long gap
        ..._arcToRim(), // ~frames 95-104
        for (int i = 0; i < 15; i++) const Offset(300, 350),
      ];
      final shots = ShotDetector.detect(_seq(balls, rim: rim));
      expect(shots.length, 2);
    });
  });

  group('ShotDetector — diagonal pass through the rim', () {
    // From the half-court/sideline corner the ball crosses the rim plane at an
    // angle rather than dropping straight down — the single tuned config still
    // segments it as one shot.
    test('a near-horizontal pass through the rim is one shot', () {
      const courtRim = Offset(300, 120);
      final balls = <Offset?>[
        for (int i = 0; i < 8; i++) const Offset(700, 120), // far to the side
        const Offset(500, 120), // d ~3.3 (far)
        const Offset(380, 120), // enters vicinity
        const Offset(300, 120), // apex (through rim)
        const Offset(220, 130),
        const Offset(120, 160), // leaving
        for (int i = 0; i < 8; i++) const Offset(60, 200),
      ];
      final shots = ShotDetector.detect(_seq(balls, rim: courtRim));
      expect(shots.length, 1);
    });
  });

  group('ShotDetector — centre-most rim (multiple hoops in frame)', () {
    // Two hoops are visible every frame: the one the user centred at (100,100)
    // and a background rim off to the side at (500,100). The ball arcs into the
    // centred rim only.
    List<FrameData> twoRimSeq(List<Offset?> balls) {
      const bgRim = Offset(500, 100);
      return [
        for (int i = 0; i < balls.length; i++)
          FrameData(
            frameNumber: i,
            timestamp: i / 30.0,
            detections: [
              if (balls[i] != null) _det('ball', balls[i]!, 24, 24),
              _det('rim', rim, 60, 45),
              _det('rim', bgRim, 60, 45),
            ],
          ),
      ];
    }

    final balls = <Offset?>[
      for (int i = 0; i < 10; i++) const Offset(300, 350),
      ..._arcToRim(), // arcs into the centred rim (100,100)
    ];

    test('scores the shot at the centred rim', () {
      final shots = ShotDetector.detect(
        twoRimSeq(balls),
        frameCenter: const Offset(100, 100), // centred rim is in the middle
      );
      expect(shots.length, 1);
      expect(shots.first.hoop, rim);
    });

    test('ignores an off-centre rim the ball never approached', () {
      // Frame centred on the background rim instead: the ball's arc into the
      // (now off-centre) rim at (100,100) is no longer the tracked hoop, so no
      // shot toward the centred (background) rim is found.
      final shots = ShotDetector.detect(
        twoRimSeq(balls),
        frameCenter: const Offset(500, 100),
      );
      expect(shots, isEmpty);
    });
  });

  group('ShotDetector — fail-proof fallbacks', () {
    test('no rim but shooting motion present still surfaces a window', () {
      final balls = <Offset?>[for (int i = 0; i < 30; i++) Offset(200 + i.toDouble(), 300)];
      final shots = ShotDetector.detect(
        _seq(balls, rim: null, motionFrames: {for (int i = 8; i < 22; i++) i}),
      );
      expect(shots, isNotEmpty);
      expect(shots.first.hoop, isNull); // unscored, but not dropped
    });

    test('no rim and no motion yields no shots', () {
      final balls = <Offset?>[for (int i = 0; i < 30; i++) Offset(200 + i.toDouble(), 300)];
      final shots = ShotDetector.detect(_seq(balls, rim: null));
      expect(shots, isEmpty);
    });

    test('empty input does not crash', () {
      expect(ShotDetector.detect(const []), isEmpty);
    });

    test('allowFallback: false suppresses the motion-window safety net', () {
      // Same input as the "no rim but shooting motion" case above, which the
      // fallback rescues. Callers that segment a video span by span turn the
      // fallback off so it cannot manufacture a shot in every span, and only
      // re-run with it on if no span found anything at all.
      final balls = <Offset?>[for (int i = 0; i < 30; i++) Offset(200 + i.toDouble(), 300)];
      final frames = _seq(balls, rim: null, motionFrames: {for (int i = 8; i < 22; i++) i});

      expect(ShotDetector.detect(frames), isNotEmpty);
      expect(ShotDetector.detect(frames, allowFallback: false), isEmpty);
    });

    test('allowFallback defaults to on, preserving whole-clip behaviour', () {
      final balls = <Offset?>[for (int i = 0; i < 30; i++) Offset(200 + i.toDouble(), 300)];
      final frames = _seq(balls, rim: null, motionFrames: {for (int i = 8; i < 22; i++) i});

      expect(
        ShotDetector.detect(frames).length,
        ShotDetector.detect(frames, allowFallback: true).length,
      );
    });

    test('allowFallback: false does not affect genuinely detected shots', () {
      // A real ball-arc-to-rim shot is found by geometry, so the fallback flag
      // is irrelevant to it — turning the safety net off must not cost a shot
      // that was actually detected.
      final balls = <Offset?>[
        for (int i = 0; i < 10; i++) Offset(400 - i * 30.0, 400 - i * 20.0),
        for (int i = 0; i < 10; i++) const Offset(100, 200),
      ];
      final frames = _seq(balls, rim: const Offset(100, 200));

      final withNet = ShotDetector.detect(frames);
      final withoutNet = ShotDetector.detect(frames, allowFallback: false);
      expect(withNet, isNotEmpty);
      expect(withoutNet.length, withNet.length);
    });
  });

  group('ShotDetector — robustness to gaps', () {
    test('a dropped-ball gap mid-arc still detects one shot', () {
      final arc = _arcToRim();
      final balls = <Offset?>[
        for (int i = 0; i < 10; i++) const Offset(300, 350),
        arc[0],
        arc[1],
        null, // YOLO lost the ball at the peak
        arc[3],
        arc[4],
        arc[5],
        arc[6],
        for (int i = 0; i < 8; i++) const Offset(300, 360),
      ];
      final shots = ShotDetector.detect(_seq(balls, rim: rim));
      expect(shots.length, 1);
    });
  });

  // With a shooter visible (pose present), a shot must begin with the ball
  // leaving the hand going up during a shooting motion — not merely approach the
  // rim. This is what rejects dribbles, passes, and rebounds.
  group('ShotDetector — release-gated (shooter visible)', () {
    test('a released shot is one shot, starting at the release frame', () {
      final frames = <FrameData>[
        _frameP(0, 30, ball: const Offset(60, 220), wrist: const Offset(60, 220), motion: true),
        _frameP(1, 30, ball: const Offset(65, 190), wrist: const Offset(60, 220), motion: true),
        _frameP(2, 30, ball: const Offset(78, 150), wrist: const Offset(60, 222), motion: true),
        _frameP(3, 30, ball: const Offset(95, 110), wrist: const Offset(62, 225), motion: true),
        _frameP(4, 30, ball: const Offset(105, 130)),
        _frameP(5, 30, ball: const Offset(100, 170)),
        _frameP(6, 30, ball: const Offset(96, 215)),
        _frameP(7, 30, ball: const Offset(300, 360)),
        _frameP(8, 30, ball: const Offset(300, 360)),
        _frameP(9, 30, ball: const Offset(300, 360)),
      ];
      final shots = ShotDetector.detect(frames);
      expect(shots.length, 1);
      expect(shots.first.startIndex, 0); // shot begins at release
    });

    test('dribbling with the shooter visible yields no shots', () {
      // Ball bounces up from the floor — far below the (raised) hands — and there
      // is no shooting motion.
      final frames = <FrameData>[
        for (int i = 0; i < 12; i++)
          _frameP(
            i,
            30,
            ball: Offset(100, i.isEven ? 400 : 330), // waist/floor bounce
            wrist: const Offset(100, 210), // hands up high
          ),
      ];
      final shots = ShotDetector.detect(frames);
      expect(shots, isEmpty);
    });

    test('a ball passing through the rim that never left the shooter\'s hand is '
        'not a shot', () {
      // Another player's ball crosses the rim; our shooter (pose) is off to the
      // side and never released it.
      final frames = <FrameData>[
        for (int i = 0; i < 8; i++)
          _frameP(
            i,
            30,
            ball: Offset(20.0 + i * 25, 100), // horizontal pass across the rim
            wrist: const Offset(260, 300), // shooter's hand, nowhere near the ball
          ),
      ];
      final shots = ShotDetector.detect(frames);
      expect(shots, isEmpty);
    });
  });
}
