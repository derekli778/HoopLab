import 'package:flutter_test/flutter_test.dart';
import 'package:hooplab/models/clip.dart';
import 'package:hooplab/utils/ball_tracker.dart';

Detection _ball(Offset c, {double confidence = 0.9}) => Detection(
      trackId: 0,
      bbox: BoundingBox(
        x1: c.dx - 10,
        y1: c.dy - 10,
        x2: c.dx + 10,
        y2: c.dy + 10,
      ),
      confidence: confidence,
      timestamp: 0,
      label: 'ball',
    );

void main() {
  const scale = 60.0; // rim width in px

  group('BallTracker', () {
    test('seeds on the most confident ball', () {
      final t = BallTracker();
      final chosen = t.update(
        [_ball(const Offset(50, 50), confidence: 0.4), _ball(const Offset(500, 500), confidence: 0.95)],
        0,
        scale: scale,
      );
      expect(chosen!.center, const Offset(500, 500));
    });

    test('stays on its ball when a more confident one appears elsewhere', () {
      // The bug this exists to prevent: another player's ball outscoring ours on
      // confidence, the "ball" teleporting across the court, and the jump
      // reading as an approach to the rim.
      final t = BallTracker();
      t.update([_ball(const Offset(400, 300))], 0, scale: scale);

      for (var i = 1; i <= 4; i++) {
        final chosen = t.update(
          [
            _ball(const Offset(400, 300), confidence: 0.6), // ours, still there
            _ball(Offset(100, 20.0 * i), confidence: 0.99), // someone else's
          ],
          i * 0.1,
          scale: scale,
        );
        expect(chosen!.center, const Offset(400, 300));
      }
    });

    test('follows its ball through a fast shot arc', () {
      final t = BallTracker();
      const arc = [
        Offset(400, 300),
        Offset(340, 220),
        Offset(280, 150),
        Offset(220, 110),
      ];
      for (var i = 0; i < arc.length; i++) {
        final chosen = t.update([_ball(arc[i])], i * 0.1, scale: scale);
        expect(chosen!.center, arc[i]);
      }
    });

    test('coasts through a frame with no ball, then re-locks', () {
      final t = BallTracker();
      t.update([_ball(const Offset(400, 300))], 0, scale: scale);
      expect(t.update([], 0.1, scale: scale), isNull);
      expect(t.hasTrack, isTrue);
      final chosen = t.update([_ball(const Offset(380, 280))], 0.2, scale: scale);
      expect(chosen!.center, const Offset(380, 280));
    });

    test('re-seeds once the track has been lost longer than the coast', () {
      final t = BallTracker(
        config: const BallTrackerConfig(coastSeconds: 0.3),
      );
      t.update([_ball(const Offset(400, 300))], 0, scale: scale);
      final chosen = t.update([_ball(const Offset(60, 60))], 1.0, scale: scale);
      expect(chosen!.center, const Offset(60, 60));
    });

    test('rejects a ball that jumps further than physics allows', () {
      final t = BallTracker();
      t.update([_ball(const Offset(400, 300))], 0, scale: scale);
      // 2000px away one frame later, with our ball simply not detected.
      expect(
        t.update([_ball(const Offset(2400, 300))], 0.033, scale: scale),
        isNull,
      );
    });
  });
}
