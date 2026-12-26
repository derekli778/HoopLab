import 'package:flutter_test/flutter_test.dart';
import 'package:hooplab/models/rim_plan.dart';

// The two hoops in a gym: the one being shot at, and the one on the next court.
const _hoopA = Offset(500, 200);
const _hoopB = Offset(1400, 220);

RimPlan _twoSections() => RimPlan(const [
      RimSection(startSeconds: 0, endSeconds: 60, anchor: _hoopA),
      RimSection(startSeconds: 60, endSeconds: 120, anchor: _hoopB),
    ]);

void main() {
  group('RimPlan lookups', () {
    test('an empty plan has no opinion — callers fall back to the old rule',
        () {
      expect(RimPlan.empty.isEmpty, isTrue);
      expect(RimPlan.empty.anchorAt(10), isNull);
      expect(RimPlan.empty.indexAt(10), -1);
    });

    test('a single-section plan answers the same hoop everywhere', () {
      final plan = RimPlan.single(anchor: _hoopA, durationSeconds: 90);

      expect(plan.length, 1);
      expect(plan.anchorAt(0), _hoopA);
      expect(plan.anchorAt(45), _hoopA);
      expect(plan.anchorAt(89.9), _hoopA);
    });

    test('resolves the hoop chosen for each moment', () {
      final plan = _twoSections();

      expect(plan.anchorAt(0), _hoopA);
      expect(plan.anchorAt(59.9), _hoopA);
      expect(plan.anchorAt(60), _hoopB);
      expect(plan.anchorAt(119), _hoopB);
    });

    test('times outside the plan clamp to the nearest end', () {
      // Analysis probes the duration independently of the screen that built the
      // plan; a few frames of disagreement must never leave a moment without a
      // hoop to measure against.
      final plan = _twoSections();

      expect(plan.anchorAt(-5), _hoopA);
      expect(plan.indexAt(-5), 0);
      expect(plan.anchorAt(10000), _hoopB);
      expect(plan.indexAt(10000), 1);
    });

    test('reports the moments the hoop changes', () {
      expect(_twoSections().boundaries, [60]);
      expect(_twoSections().boundariesWithin(50, 70), [60]);
      expect(_twoSections().boundariesWithin(0, 60), isEmpty);
      expect(_twoSections().boundariesWithin(61, 100), isEmpty);
    });

    test('several sections on the same hoop are not a multi-rim video', () {
      // Splitting and leaving both halves on the same basket must not cost the
      // extra span-cutting analysis does for a real hoop change.
      final split = RimPlan.single(anchor: _hoopA, durationSeconds: 120)
          .splitAt(60);

      expect(split.length, 2);
      expect(split.usesMultipleRims, isFalse);
      expect(_twoSections().usesMultipleRims, isTrue);
      expect(RimPlan.empty.usesMultipleRims, isFalse);
    });
  });

  group('RimPlan editing', () {
    test('splitting keeps the timeline contiguous and inherits the hoop', () {
      final plan = RimPlan.single(anchor: _hoopA, durationSeconds: 120)
          .splitAt(45);

      expect(plan.length, 2);
      expect(plan.sections[0].startSeconds, 0);
      expect(plan.sections[0].endSeconds, 45);
      expect(plan.sections[1].startSeconds, 45);
      expect(plan.sections[1].endSeconds, 120);
      // Both halves keep the old hoop until the user changes one of them.
      expect(plan.sections.every((s) => s.anchor == _hoopA), isTrue);
    });

    test('a split that would leave a sliver is refused', () {
      final plan = RimPlan.single(anchor: _hoopA, durationSeconds: 120);

      expect(plan.splitAt(0.2), plan);
      expect(plan.splitAt(119.8), plan);
      expect(plan.splitAt(60).length, 2);
    });

    test('choosing a hoop only changes that section', () {
      final plan = _twoSections().withAnchor(1, const Offset(900, 210));

      expect(plan.sections[0].anchor, _hoopA);
      expect(plan.sections[1].anchor, const Offset(900, 210));
      expect(plan.sections[1].startSeconds, 60, reason: 'timing untouched');
    });

    test('removing a section hands its time to the previous one', () {
      final plan = RimPlan(const [
        RimSection(startSeconds: 0, endSeconds: 40, anchor: _hoopA),
        RimSection(startSeconds: 40, endSeconds: 80, anchor: _hoopB),
        RimSection(startSeconds: 80, endSeconds: 120, anchor: _hoopA),
      ]).removeSection(1);

      expect(plan.length, 2);
      expect(plan.sections[0].endSeconds, 80);
      expect(plan.sections[0].anchor, _hoopA);
      expect(plan.sections[1].startSeconds, 80);
      // No moment is left without a hoop.
      expect(plan.anchorAt(60), _hoopA);
    });

    test('removing the first section hands its time to the next', () {
      final plan = _twoSections().removeSection(0);

      expect(plan.length, 1);
      expect(plan.sections.single.startSeconds, 0);
      expect(plan.sections.single.anchor, _hoopB);
    });

    test('the last section cannot be removed — a video always has a hoop', () {
      final plan = RimPlan.single(anchor: _hoopA, durationSeconds: 60);

      expect(plan.removeSection(0), plan);
      expect(_twoSections().removeSection(7), _twoSections());
    });
  });

  group('RimPlan.clampedTo', () {
    test('stretches the last section to cover a longer video', () {
      final plan = _twoSections().clampedTo(200);

      expect(plan.length, 2);
      expect(plan.sections.last.endSeconds, 200);
      expect(plan.anchorAt(190), _hoopB);
    });

    test('trims sections past the end of a shorter video', () {
      final plan = _twoSections().clampedTo(30);

      expect(plan.length, 1);
      expect(plan.sections.single.endSeconds, 30);
      expect(plan.anchorAt(29), _hoopA);
    });

    test('a plan matching the video is unchanged', () {
      expect(_twoSections().clampedTo(120), _twoSections());
    });
  });
}
