import 'package:flutter_test/flutter_test.dart';
import 'package:hooplab/models/clip.dart';
import 'package:hooplab/models/rim_plan.dart';
import 'package:hooplab/utils/analysis_planner.dart';

// ---- builders -------------------------------------------------------------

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

const _rimCenter = Offset(500, 200);
const _rimWidth = 60.0;

/// A coarse-pass frame: always carries the rim, optionally a ball and/or a
/// `shoot` box.
FrameData _frame(
  int i,
  double fps, {
  Offset? ball,
  bool shoot = false,
  bool made = false,
  bool rim = true,
}) =>
    FrameData(
      frameNumber: i,
      timestamp: i / fps,
      detections: [
        if (rim) _det('rim', _rimCenter, _rimWidth, 45),
        if (ball != null) _det('ball', ball, 24, 24),
        if (shoot) _det('shoot', const Offset(100, 400), 80, 160),
        if (made) _det('made', _rimCenter, 40, 40),
      ],
    );

/// A long stretch of video where the ball is nowhere near the rim.
List<FrameData> _idle(int from, int to, double fps) => [
      for (int i = from; i < to; i++)
        _frame(i, fps, ball: const Offset(100, 600)),
    ];

void main() {
  const fps = 8.0;

  group('AnalysisPlanner.planDenseSpans', () {
    test('returns no spans when no rim was ever detected', () {
      final frames = [
        for (int i = 0; i < 400; i++)
          _frame(i, fps, ball: _rimCenter, rim: false),
      ];

      final spans = AnalysisPlanner.planDenseSpans(
        coarseFrames: frames,
        videoDurationSeconds: 50,
      );

      // Empty is the caller's signal to analyse everything — never "no shots".
      expect(spans, isEmpty);
    });

    test('returns no spans for an empty coarse pass', () {
      expect(
        AnalysisPlanner.planDenseSpans(
          coarseFrames: const [],
          videoDurationSeconds: 50,
        ),
        isEmpty,
      );
    });

    test('brackets a ball-at-rim moment with lead and trail', () {
      // 100s of video; the ball only reaches the rim around t=50s.
      final frames = <FrameData>[
        ..._idle(0, 400, fps),
        _frame(400, fps, ball: _rimCenter),
        ..._idle(401, 800, fps),
      ];

      final spans = AnalysisPlanner.planDenseSpans(
        coarseFrames: frames,
        videoDurationSeconds: 100,
      );

      expect(spans, hasLength(1));
      const config = AnalysisPlannerConfig();
      // The release that starts a shot happens before the ball reaches the rim,
      // so the span must reach back far enough to contain it.
      expect(spans.first.startSeconds, closeTo(50 - config.leadSeconds, 0.01));
      expect(spans.first.endSeconds, closeTo(50 + config.trailSeconds, 0.01));
    });

    test('lead window comfortably exceeds a full shot flight', () {
      // ShotDetector abandons an attempt after maxShotSeconds (2.5) and looks
      // leadSeconds (up to 1.1) further back still. If the planner's lead were
      // shorter than that sum, a real release could fall outside the dense span
      // and the shot would be lost.
      const config = AnalysisPlannerConfig();
      expect(config.leadSeconds, greaterThan(2.5 + 1.1));
      expect(config.trailSeconds, greaterThan(0.9));
    });

    test('is looser than the shot detector it feeds', () {
      // The planner must over-include: its proximity test has to be more
      // permissive than ShotDetector's approachFactor (2.2 tripod / 2.7 ground)
      // or it would filter out shots before the real detector ever sees them.
      expect(const AnalysisPlannerConfig().rimProximityFactor, greaterThan(2.7));
    });

    test('the coarse rate leaves margin for missed ball sightings', () {
      // The coarse pass is the largest cost in planning, so the rate is worth
      // keeping low — but only as low as the candidate zone allows. A shot
      // crosses that zone in roughly a second, and ball detection misses
      // frames, so the rate has to give several independent chances to notice
      // it. Three is the floor: two sightings means a single miss halves the
      // evidence, and one means a single miss loses the shot entirely.
      const config = AnalysisPlannerConfig();
      expect(config.samplesOver(1.0), greaterThanOrEqualTo(3));
    });

    test('a shot seen only briefly at the rim is still planned for', () {
      // The worst realistic case: the ball is detected near the rim in a single
      // coarse frame, every neighbouring sighting having been missed. One
      // sighting must still be enough to plan a span — the safety margin is
      // there to make this case rare, not to make it survivable only in bulk.
      final frames = <FrameData>[
        ..._idle(0, 200, fps),
        _frame(200, fps, ball: _rimCenter),
        ..._idle(201, 600, fps),
      ];

      final spans = AnalysisPlanner.planDenseSpans(
        coarseFrames: frames,
        videoDurationSeconds: 150,
      );

      expect(spans, hasLength(1));
      // And the span it plans must still contain the release that preceded it.
      const config = AnalysisPlannerConfig();
      final anchor = 200 / fps;
      expect(spans.first.startSeconds, lessThanOrEqualTo(anchor - 3.6));
      expect(spans.first.endSeconds, greaterThanOrEqualTo(anchor + 0.9));
      expect(config.leadSeconds, greaterThan(3.6));
    });

    test('a shoot detection alone anchors a span, with no ball near the rim',
        () {
      final frames = <FrameData>[
        ..._idle(0, 400, fps),
        _frame(400, fps, ball: const Offset(100, 600), shoot: true),
        ..._idle(401, 800, fps),
      ];

      final spans = AnalysisPlanner.planDenseSpans(
        coarseFrames: frames,
        videoDurationSeconds: 100,
      );

      expect(spans, hasLength(1));
      expect(spans.first.startSeconds, lessThan(50));
      expect(spans.first.endSeconds, greaterThan(50));
    });

    test('a made detection alone anchors a span', () {
      final frames = <FrameData>[
        ..._idle(0, 400, fps),
        _frame(400, fps, ball: const Offset(100, 600), made: true),
        ..._idle(401, 800, fps),
      ];

      expect(
        AnalysisPlanner.planDenseSpans(
          coarseFrames: frames,
          videoDurationSeconds: 100,
        ),
        hasLength(1),
      );
    });

    test('merges candidates that are close together into one span', () {
      // Two rim visits half a second apart — one shot with a bounce, not two.
      final frames = <FrameData>[
        ..._idle(0, 400, fps),
        _frame(400, fps, ball: _rimCenter),
        _frame(401, fps, ball: const Offset(100, 600)),
        _frame(402, fps, ball: const Offset(100, 600)),
        _frame(403, fps, ball: const Offset(100, 600)),
        _frame(404, fps, ball: _rimCenter),
        ..._idle(405, 800, fps),
      ];

      final spans = AnalysisPlanner.planDenseSpans(
        coarseFrames: frames,
        videoDurationSeconds: 100,
      );

      expect(spans, hasLength(1));
    });

    test('keeps well-separated shots as separate spans', () {
      final frames = <FrameData>[
        ..._idle(0, 200, fps),
        _frame(200, fps, ball: _rimCenter), // t = 25s
        ..._idle(201, 800, fps),
        _frame(800, fps, ball: _rimCenter), // t = 100s
        ..._idle(801, 1200, fps),
      ];

      final spans = AnalysisPlanner.planDenseSpans(
        coarseFrames: frames,
        videoDurationSeconds: 150,
      );

      expect(spans, hasLength(2));
      expect(spans[0].endSeconds, lessThan(spans[1].startSeconds));
    });

    test('spans are clamped to the video and never overlap', () {
      // A candidate at the very start would otherwise plan a negative start.
      final frames = <FrameData>[
        _frame(0, fps, ball: _rimCenter),
        ..._idle(1, 800, fps),
        _frame(800, fps, ball: _rimCenter),
      ];

      final spans = AnalysisPlanner.planDenseSpans(
        coarseFrames: frames,
        videoDurationSeconds: 100,
      );

      expect(spans.first.startSeconds, 0);
      for (final s in spans) {
        expect(s.startSeconds, greaterThanOrEqualTo(0));
        expect(s.endSeconds, lessThanOrEqualTo(100));
        expect(s.duration, greaterThan(0));
      }
      for (int i = 1; i < spans.length; i++) {
        expect(spans[i].startSeconds, greaterThan(spans[i - 1].endSeconds));
      }
    });

    test('gives up on staging when candidates cover most of the video', () {
      // Ball at the rim constantly — staging would save nothing, so the caller
      // is told to just analyse everything.
      final frames = [
        for (int i = 0; i < 800; i++) _frame(i, fps, ball: _rimCenter),
      ];

      expect(
        AnalysisPlanner.planDenseSpans(
          coarseFrames: frames,
          videoDurationSeconds: 100,
        ),
        isEmpty,
      );
    });

    test('plans against the centre-most rim when two hoops are visible', () {
      // A second, off-centre hoop sits far to the right. A ball parked at that
      // neighbouring rim must not anchor a span.
      const frameCenter = Offset(500, 300);
      const otherRim = Offset(1400, 200);
      final frames = [
        for (int i = 0; i < 800; i++)
          FrameData(
            frameNumber: i,
            timestamp: i / fps,
            detections: [
              _det('rim', _rimCenter, _rimWidth, 45),
              _det('rim', otherRim, _rimWidth, 45),
              _det('ball', otherRim, 24, 24),
            ],
          ),
      ];

      final spans = AnalysisPlanner.planDenseSpans(
        coarseFrames: frames,
        videoDurationSeconds: 100,
        frameCenter: frameCenter,
      );

      expect(spans, isEmpty, reason: 'the other court\'s rim must not anchor');
    });
  });

  group('AnalysisPlanner.planDenseSpans with a rim plan', () {
    // The gym case: the hoop being shot at, and another one on the next court.
    const hoopA = _rimCenter; // (500, 200)
    const hoopB = Offset(1400, 220);
    const away = Offset(100, 600); // nowhere near either hoop

    /// A frame with both hoops always visible and the ball wherever [ball] says.
    FrameData twoHoopFrame(int i, Offset ball, {bool rims = true}) => FrameData(
          frameNumber: i,
          timestamp: i / fps,
          detections: [
            if (rims) _det('rim', hoopA, _rimWidth, 45),
            if (rims) _det('rim', hoopB, _rimWidth, 45),
            _det('ball', ball, 24, 24),
          ],
        );

    /// 100s of video: the ball reaches hoop A at t=25s and hoop B at t=75s.
    List<FrameData> twoHoopSession({bool rimsInSecondHalf = true}) => [
          for (int i = 0; i < 800; i++)
            twoHoopFrame(
              i,
              i == 200
                  ? hoopA
                  : i == 600
                      ? hoopB
                      : away,
              rims: rimsInSecondHalf || i < 400,
            ),
        ];

    test('plans each section against the hoop chosen for it', () {
      // The shooter starts on court A and moves to court B halfway through.
      final plan = RimPlan(const [
        RimSection(startSeconds: 0, endSeconds: 50, anchor: hoopA),
        RimSection(startSeconds: 50, endSeconds: 100, anchor: hoopB),
      ]);

      final spans = AnalysisPlanner.planDenseSpans(
        coarseFrames: twoHoopSession(),
        videoDurationSeconds: 100,
        rimPlan: plan,
      );

      expect(spans, hasLength(2));
      expect(spans[0].startSeconds, lessThan(25));
      expect(spans[0].endSeconds, greaterThan(25));
      expect(spans[1].startSeconds, lessThan(75));
      expect(spans[1].endSeconds, greaterThan(75));
    });

    test('the same footage without a plan loses the shot at the other hoop',
        () {
      // This is the behaviour the plan exists to fix: with only the centred-hoop
      // rule, the second half's shots are measured against hoop A and never
      // look like candidates at all.
      final spans = AnalysisPlanner.planDenseSpans(
        coarseFrames: twoHoopSession(),
        videoDurationSeconds: 100,
        frameCenter: const Offset(500, 300),
      );

      expect(spans, hasLength(1));
      expect(spans.first.endSeconds, greaterThan(25));
      expect(spans.first.startSeconds, lessThan(25));
    });

    test('a chosen hoop overrides the centred one', () {
      // Frame centre sits nearer hoop A, but the user picked hoop B: only the
      // shot at B may anchor a span.
      final plan = RimPlan.single(anchor: hoopB, durationSeconds: 100);

      final spans = AnalysisPlanner.planDenseSpans(
        coarseFrames: twoHoopSession(),
        videoDurationSeconds: 100,
        frameCenter: const Offset(500, 300),
        rimPlan: plan,
      );

      expect(spans, hasLength(1));
      expect(spans.first.startSeconds, lessThan(75));
      expect(spans.first.endSeconds, greaterThan(75));
    });

    test('a span never straddles a hoop change', () {
      // A shot at t=49s, with the hoop changing at t=50s. The span around it
      // must be cut at the boundary: a span is analysed and segmented against
      // one rim from start to finish.
      final frames = [
        for (int i = 0; i < 800; i++)
          twoHoopFrame(i, i == 392 ? hoopA : away), // 392/8 = 49s
      ];
      final plan = RimPlan(const [
        RimSection(startSeconds: 0, endSeconds: 50, anchor: hoopA),
        RimSection(startSeconds: 50, endSeconds: 100, anchor: hoopB),
      ]);

      final spans = AnalysisPlanner.planDenseSpans(
        coarseFrames: frames,
        videoDurationSeconds: 100,
        rimPlan: plan,
      );

      expect(spans, hasLength(2));
      expect(spans[0].endSeconds, 50);
      expect(spans[1].startSeconds, 50);
      // Cutting must not lose any of the video the shot needs.
      expect(spans[0].startSeconds, closeTo(45, 0.01));
      expect(spans[1].endSeconds, closeTo(51, 0.01));
    });

    test('sections split on the same hoop are not cut into extra spans', () {
      final plan = RimPlan.single(anchor: hoopA, durationSeconds: 100)
          .splitAt(50);
      final frames = [
        for (int i = 0; i < 800; i++)
          twoHoopFrame(i, i == 392 ? hoopA : away),
      ];

      final spans = AnalysisPlanner.planDenseSpans(
        coarseFrames: frames,
        videoDurationSeconds: 100,
        rimPlan: plan,
      );

      expect(spans, hasLength(1), reason: 'same hoop either side of the split');
    });

    test('a section that never sees its rim borrows a neighbour\'s geometry',
        () {
      // The detector loses the rim for the whole second half (glare, a player
      // standing in front of it). The section still has to be planned, so it
      // falls back to the nearest section that did see one.
      final frames = [
        for (int i = 0; i < 800; i++)
          twoHoopFrame(i, i == 600 ? hoopA : away, rims: i < 400),
      ];
      final plan = RimPlan(const [
        RimSection(startSeconds: 0, endSeconds: 50, anchor: hoopA),
        RimSection(startSeconds: 50, endSeconds: 100, anchor: hoopA),
      ]);

      final spans = AnalysisPlanner.planDenseSpans(
        coarseFrames: frames,
        videoDurationSeconds: 100,
        rimPlan: plan,
      );

      expect(spans, hasLength(1));
      expect(spans.first.startSeconds, lessThan(75));
      expect(spans.first.endSeconds, greaterThan(75));
    });

    test('an empty plan behaves exactly like no plan at all', () {
      final frames = <FrameData>[
        ..._idle(0, 400, fps),
        _frame(400, fps, ball: _rimCenter),
        ..._idle(401, 800, fps),
      ];

      expect(
        AnalysisPlanner.planDenseSpans(
          coarseFrames: frames,
          videoDurationSeconds: 100,
          rimPlan: RimPlan.empty,
        ),
        AnalysisPlanner.planDenseSpans(
          coarseFrames: frames,
          videoDurationSeconds: 100,
        ),
      );
    });
  });
}
