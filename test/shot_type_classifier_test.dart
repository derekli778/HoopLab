import 'package:flutter_test/flutter_test.dart';
import 'package:hooplab/utils/shot_type_classifier.dart';

void main() {
  // Rim centred at (100, 100), 60 px wide → 1 rim width = 60 px.
  const rimCenter = Offset(100, 100);
  const rimWidth = 60.0;

  ShotTypeResult run(List<Offset> ball) => ShotTypeClassifier.classify(
        ballTrajectory: ball,
        rimCenter: rimCenter,
        rimWidth: rimWidth,
      );

  group('ShotTypeClassifier', () {
    test('close, low arc laid in at the rim → layup', () {
      // Peaks barely above the rim and right on top of it.
      final r = run(const [
        Offset(170, 120),
        Offset(150, 105),
        Offset(120, 95),
        Offset(105, 92),
        Offset(100, 110),
        Offset(100, 140),
      ]);
      expect(r.type, ShotType.layup);
      expect(r.features.rangeAtApex, lessThan(1.5));
      expect(r.features.apexHeight, lessThan(1.6));
    });

    test('long arc peaking far from the rim → jump shot', () {
      final r = run(const [
        Offset(520, 160),
        Offset(460, 90),
        Offset(400, 40),
        Offset(340, 10),
        Offset(300, 0), // apex, ~3.3 rim widths out
        Offset(220, 20),
        Offset(160, 55),
        Offset(120, 90),
        Offset(100, 110),
        Offset(90, 150),
      ]);
      expect(r.type, ShotType.jumpshot);
      expect(r.features.rangeAtApex, greaterThanOrEqualTo(3.0));
    });

    test('short range but tall, steep arc → floater', () {
      final r = run(const [
        Offset(260, 120),
        Offset(230, 60),
        Offset(200, 10),
        Offset(180, -20), // apex, high (2.0 rw) but only ~1.3 rw out
        Offset(160, 0),
        Offset(140, 40),
        Offset(120, 80),
        Offset(105, 105),
        Offset(100, 130),
      ]);
      expect(r.type, ShotType.floater);
      expect(r.features.apexHeight, greaterThanOrEqualTo(2.0));
      expect(r.features.rangeAtApex, lessThan(3.0));
    });

    test('too few ball points → unknown', () {
      final r = run(const [Offset(120, 90), Offset(110, 100)]);
      expect(r.type, ShotType.unknown);
    });

    test('degenerate rim width → unknown, never divides by zero', () {
      final r = ShotTypeClassifier.classify(
        ballTrajectory: const [
          Offset(120, 90),
          Offset(110, 95),
          Offset(100, 110),
        ],
        rimCenter: rimCenter,
        rimWidth: 0,
      );
      expect(r.type, ShotType.unknown);
    });

    test('every result reports a confidence in [0.5, 0.95]', () {
      final r = run(const [
        Offset(170, 120),
        Offset(150, 105),
        Offset(120, 95),
        Offset(105, 92),
        Offset(100, 110),
        Offset(100, 140),
      ]);
      expect(r.confidence, inInclusiveRange(0.5, 0.95));
    });
  });
}
