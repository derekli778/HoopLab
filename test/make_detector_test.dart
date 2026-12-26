import 'package:flutter_test/flutter_test.dart';
import 'package:hooplab/models/clip.dart';
import 'package:hooplab/utils/make_detector.dart';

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

/// Build frames from a list of ball positions (null = ball not detected that
/// frame — i.e. lost, e.g. hidden in the net). Optionally add a "made" label on
/// the given frames.
List<FrameData> _frames(List<Offset?> balls,
    {List<int> madeAt = const [], Offset? madePos}) {
  return [
    for (int i = 0; i < balls.length; i++)
      FrameData(
        frameNumber: i,
        timestamp: i / 30,
        detections: [
          if (balls[i] != null) _det('ball', balls[i]!, 20, 20),
          if (madeAt.contains(i))
            _det('made', madePos ?? const Offset(100, 100), 20, 20),
        ],
      ),
  ];
}

void main() {
  const rimCenter = Offset(100, 100);
  // width 60 → radius 30; opening box x∈[70,130], y∈[70,130].
  final rimBBox = BoundingBox(x1: 70, y1: 70, x2: 130, y2: 130);

  MakeResult run(List<Offset?> balls,
      {List<int> madeAt = const [], Offset? madePos}) {
    final pts = [for (final b in balls) if (b != null) b];
    return MakeDetector.detect(
      frames: _frames(balls, madeAt: madeAt, madePos: madePos),
      ballPoints: pts,
      rimCenter: rimCenter,
      rimBBox: rimBBox,
      rimRadius: 30,
    );
  }

  group('MakeDetector — makes (the ball falls through the rim)', () {
    test('a ball falling through the opening and out the bottom is a make', () {
      // The rule: crosses the ring plane inside the true opening, descending,
      // and continues out the bottom in the same column.
      final r = run(const [
        Offset(100, 40),
        Offset(100, 70),
        Offset(100, 100), // through the ring plane, dead centre
        Offset(100, 130),
        Offset(100, 180), // out the bottom
      ]);
      expect(r.made, isTrue);
      expect(r.method, 'through the rim');
    });

    test('a swish through the centre — lost in the net, then below — is a make',
        () {
      final r = run(const [
        Offset(100, 50), // above the ring, lined up with the opening
        null, // hidden in the net
        null,
        Offset(100, 180), // reappears below the rim
      ]);
      expect(r.made, isTrue);
      expect(r.method, 'through the rim');
    });

    test('an off-centre swish through the opening is a make', () {
      final r = run(const [
        Offset(120, 50), // inside the opening X-span, off to one side
        null,
        null,
        Offset(120, 180),
      ]);
      expect(r.made, isTrue);
    });

    test('a swish that never re-emerges (stays in the net) is a make', () {
      final r = run(const [
        Offset(100, 50),
        Offset(100, 105), // past the ring plane, into the net
        null, // swallowed by the net for the rest of the clip
        null,
        null,
      ]);
      expect(r.made, isTrue);
      expect(r.method, 'net swish');
    });

    test('a corroborated "made" label (ball drops into it) is a make', () {
      final r = run(
        const [
          Offset(100, 40),
          Offset(100, 80),
          Offset(100, 100),
          Offset(100, 120),
        ],
        madeAt: const [2, 3],
        madePos: const Offset(100, 100),
      );
      expect(r.made, isTrue);
      expect(r.method, 'made label');
    });
  });

  group('MakeDetector — misses', () {
    test('a stray "made" label with no ball near it does NOT force a make', () {
      // The "every shot reads a make" bug: the model emitted a `made` box near
      // the rim, but no ball ever dropped into it.
      final r = run(
        const [Offset(300, 300), Offset(310, 320), Offset(320, 340)],
        madeAt: const [1, 2],
        madePos: const Offset(105, 100),
      );
      expect(r.made, isFalse);
    });

    test('a single-frame "made" flicker does not score', () {
      // The class fires for a frame or two whenever a ball passes near the
      // hoop. One frame is noise, not a make — and here nothing else confirms
      // the ball came out the bottom.
      final r = run(
        const [
          Offset(100, 40),
          Offset(100, 80),
          Offset(100, 100),
          Offset(100, 120),
        ],
        madeAt: const [2],
        madePos: const Offset(100, 100),
      );
      expect(r.made, isFalse);
    });

    test('a ball lost above the rim is NOT a make', () {
      // The live false-positive: an attempt is finalised *because* the ball went
      // missing, so the window ends with the ball lost by construction. Merely
      // being lined up above the rim when the tracker drops it proves nothing.
      final r = run(const [
        Offset(100, 20),
        Offset(100, 45), // still above the rim's top edge (70)
        null, // tracker loses it — a brick bouncing away, or just a dropout
        null,
        null,
      ]);
      expect(r.made, isFalse);
      expect(r.method, 'no rim entry');
    });

    test('a ball lost at the rim\'s top edge is NOT a swish', () {
      // The clank the tracker loses: the ball arrives descending, is last seen
      // right at the top of the rim, then caroms off the front iron fast enough
      // that the ball track drops it. The net hangs *below* the ring, so nothing
      // up there can hide a ball — being lost at the top edge is not occlusion.
      final r = run(const [
        Offset(100, 40),
        Offset(100, 72), // at the rim's top edge, not yet through the ring
        null, // gone — bounced away, or just a dropout
        null,
        null,
      ]);
      expect(r.made, isFalse);
    });

    test('a ball that kicks sideways out of the column is not a make', () {
      // Caught the front of the rim: crosses the plane but skids out of the
      // hoop's column instead of dropping straight down through the net.
      final r = run(const [
        Offset(100, 40),
        Offset(100, 70),
        Offset(105, 100), // clips the ring
        Offset(150, 140),
        Offset(210, 190), // kicked well out to the side
      ]);
      expect(r.made, isFalse);
    });

    test('a ball stalling at ring height is not a make', () {
      // Held or dribbled at rim height (a dunk-height gather, a ball resting on
      // the rim): it crosses the plane, but nowhere near falling speed.
      final r = run(const [
        Offset(100, 98),
        Offset(100, 99),
        Offset(100, 100),
        Offset(100, 101),
        Offset(100, 102),
      ]);
      expect(r.made, isFalse);
    });

    test('a clear airball wide of the rim is a miss', () {
      final r = run(const [
        Offset(240, 60),
        Offset(240, 100),
        Offset(240, 150),
      ]);
      expect(r.made, isFalse);
      expect(r.method, 'no rim entry');
    });

    test('a ball travelling UP through the rim plane is not a make', () {
      final r = run(const [
        Offset(100, 180),
        Offset(100, 140),
        Offset(100, 100),
        Offset(100, 60),
        Offset(100, 20),
      ]);
      expect(r.made, isFalse);
    });

    test('a ball dropping past the rim, beside it, is not a make', () {
      // Continuously visible, off to the side of the opening — fell beside the
      // hoop, not through the net.
      final r = run(const [
        Offset(150, 60),
        Offset(150, 110),
        Offset(150, 160),
      ]);
      expect(r.made, isFalse);
    });

    test('a ball that enters then bounces back up off the rim is a rim-out', () {
      final r = run(const [
        Offset(100, 55),
        Offset(100, 100), // dropped into the opening
        Offset(100, 120),
        Offset(100, 45), // then popped back up above the rim
      ]);
      expect(r.made, isFalse);
      expect(r.method, 'rim-out');
    });
  });

  group('MakeDetector — off-centre makes through a wider rim opening', () {
    // Perspective rim: width 80 (radius 40), height 30. Centre (240,165);
    // opening box x∈[200,280], y∈[150,180].
    final wideRim = BoundingBox(x1: 200, y1: 150, x2: 280, y2: 180);
    const wideCenter = Offset(240, 165);

    MakeResult runWide(List<Offset?> balls) {
      final pts = [for (final b in balls) if (b != null) b];
      return MakeDetector.detect(
        frames: _frames(balls),
        ballPoints: pts,
        rimCenter: wideCenter,
        rimBBox: wideRim,
        rimRadius: 40,
      );
    }

    test('an edge swish that goes into the net is a make', () {
      final r = runWide(const [
        Offset(285, 90),
        Offset(282, 130),
        Offset(279, 160), // dropping into the right side of the ring
        null, // net
        null,
        Offset(274, 240), // out the bottom
      ]);
      expect(r.made, isTrue);
    });

    test('a clean off-centre swish lost in the net is a make', () {
      final r = runWide(const [
        Offset(285, 90),
        Offset(282, 130),
        Offset(279, 160),
        Offset(277, 178), // last seen inside the ring
        null, null, null, // lost in the net
      ]);
      expect(r.made, isTrue);
    });

    test('a shot long over the rim (crosses wide of the span) is a miss', () {
      final r = runWide(const [
        Offset(170, 80),
        Offset(160, 120),
        Offset(150, 160),
        Offset(140, 220),
        Offset(130, 300),
      ]);
      expect(r.made, isFalse);
    });
  });
}
