import 'package:flutter_test/flutter_test.dart';
import 'package:hooplab/utils/release_detector.dart';

// Distances are in a scale of 60 (rim width). Default config: held within 66px,
// needs ≥2 up-frames and ≥60px total rise after the hold, shooting motion within
// 6 frames.
ReleaseSample _s(Offset? ball, Offset? hand, {bool motion = false}) =>
    ReleaseSample(ball: ball, hand: hand, shootingMotion: motion, scale: 60);

void main() {
  group('ReleaseDetector', () {
    test('a shot — ball in hand, shooting motion, then up and away — releases',
        () {
      final hand = const Offset(100, 200);
      final s = [
        _s(const Offset(100, 200), hand, motion: true), // in the hand
        _s(const Offset(100, 180), hand, motion: true), // rising
        _s(const Offset(105, 150), hand, motion: true),
        _s(const Offset(110, 120), hand, motion: true), // clear of the hand, up
        _s(const Offset(120, 90), hand),
      ];
      expect(ReleaseDetector.findRelease(s), 0);
    });

    test('a dribble — ball down by the floor, no shooting motion — is not a '
        'release', () {
      final hand = const Offset(100, 200); // hands up
      final s = [
        _s(const Offset(100, 400), hand), // ball at the floor, far from hands
        _s(const Offset(100, 340), hand), // bounces up...
        _s(const Offset(100, 300), hand), // ...but from the floor, not the hand
        _s(const Offset(100, 380), hand),
      ];
      expect(ReleaseDetector.findRelease(s), isNull);
    });

    test('the ball leaving the hand DOWNward (a drop/pass) is not a release',
        () {
      final hand = const Offset(100, 200);
      final s = [
        _s(const Offset(100, 200), hand, motion: true),
        _s(const Offset(110, 240), hand, motion: true), // goes down
        _s(const Offset(120, 300), hand, motion: true),
      ];
      expect(ReleaseDetector.findRelease(s), isNull);
    });

    test('the ball going up but with NO shooting motion is not a release', () {
      // A ball tossed up / thrown that isn't a shot. Must be a shooting motion.
      final hand = const Offset(100, 200);
      final s = [
        _s(const Offset(100, 200), hand), // motion=false throughout
        _s(const Offset(100, 170), hand),
        _s(const Offset(105, 140), hand),
        _s(const Offset(110, 110), hand),
      ];
      expect(ReleaseDetector.findRelease(s), isNull);
    });

    test('a ball held but never leaving the hand is not a release', () {
      final hand = const Offset(100, 200);
      final s = [
        for (var i = 0; i < 8; i++)
          _s(Offset(100 + (i.isEven ? 2 : -2), 200), hand, motion: true),
      ];
      expect(ReleaseDetector.findRelease(s), isNull);
    });

    test('findAll returns one release per attempt', () {
      final hand = const Offset(100, 200);
      List<ReleaseSample> shot() => [
            _s(const Offset(100, 200), hand, motion: true),
            _s(const Offset(100, 175), hand, motion: true),
            _s(const Offset(105, 150), hand, motion: true),
            _s(const Offset(110, 120), hand, motion: true),
          ];
      final gap = [
        for (var i = 0; i < 6; i++) _s(const Offset(400, 400), hand),
      ];
      final s = [...shot(), ...gap, ...shot()];
      final releases = ReleaseDetector.findAll(s);
      expect(releases.length, 2);
    });
  });
}
