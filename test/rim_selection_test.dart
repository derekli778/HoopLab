import 'package:flutter_test/flutter_test.dart';
import 'package:hooplab/models/clip.dart';
import 'package:hooplab/utils/rim_selection.dart';

Detection _det(String label, Offset c, {double w = 40, double h = 30}) =>
    Detection(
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

void main() {
  const frameCenter = Offset(640, 360); // centre of a 1280x720 frame

  group('centerMostRim', () {
    test('returns null when no rim is present', () {
      expect(centerMostRim([_det('ball', frameCenter)], frameCenter), isNull);
      expect(centerMostRim(const [], frameCenter), isNull);
    });

    test('returns the only rim when there is one', () {
      final rim = _det('rim', const Offset(200, 200));
      expect(centerMostRim([rim], frameCenter), same(rim));
    });

    test('picks the rim nearest the frame centre among several', () {
      final far = _det('rim', const Offset(120, 120));
      final near = _det('rim', const Offset(700, 380)); // closest to centre
      final other = _det('rim', const Offset(1180, 90));
      final chosen = centerMostRim([far, near, other], frameCenter);
      expect(chosen, same(near));
    });

    test('ignores non-rim detections when choosing', () {
      // A ball sits dead-centre, but it must not be selected — only rims count.
      final ball = _det('ball', frameCenter);
      final rimLeft = _det('rim', const Offset(300, 360));
      final rimRight = _det('rim', const Offset(1000, 360));
      final chosen = centerMostRim([ball, rimLeft, rimRight], frameCenter);
      expect(chosen, same(rimLeft)); // 340px away vs 360px away
    });

    test('matches legacy hoop/basket labels too', () {
      final hoop = _det('hoop', const Offset(650, 360));
      final basket = _det('basket', const Offset(900, 360));
      expect(centerMostRim([basket, hoop], frameCenter), same(hoop));
    });
  });

  group('RimLock', () {
    final centred = _det('rim', const Offset(660, 360), w: 60, h: 45);
    final neighbour = _det('rim', const Offset(1150, 340), w: 60, h: 45);

    test('locks onto the centre-most rim', () {
      final lock = RimLock();
      lock.update([centred, neighbour], 0, frameCenter: frameCenter);
      expect(lock.center!.dx, closeTo(660, 0.01));
      expect(lock.width, closeTo(60, 0.01));
    });

    test('keeps its hoop when the neighbouring one is the only rim in view', () {
      // The failure this prevents: the tracked rim drops out for a frame or two,
      // the hoop on the next court becomes the most central one, and every
      // ball-to-rim distance the shot tracker measures jumps with it.
      final lock = RimLock();
      lock.update([centred, neighbour], 0, frameCenter: frameCenter);
      for (var i = 1; i <= 5; i++) {
        lock.update([neighbour], i * 0.1, frameCenter: frameCenter);
      }
      expect(lock.center!.dx, closeTo(660, 0.01));
    });

    test('holds the rim through frames where nothing is detected', () {
      final lock = RimLock();
      lock.update([centred], 0, frameCenter: frameCenter);
      lock.update([], 0.1, frameCenter: frameCenter);
      lock.update([], 0.2, frameCenter: frameCenter);
      expect(lock.center!.dx, closeTo(660, 0.01));
    });

    test('follows its own hoop as it drifts', () {
      final lock = RimLock();
      lock.update([centred], 0, frameCenter: frameCenter);
      for (var i = 1; i <= 30; i++) {
        lock.update(
          [_det('rim', const Offset(690, 360), w: 60, h: 45)],
          i * 0.1,
          frameCenter: frameCenter,
        );
      }
      expect(lock.center!.dx, closeTo(690, 1));
    });

    test('re-acquires once its hoop has been gone long enough', () {
      final lock = RimLock();
      lock.update([centred], 0, frameCenter: frameCenter);
      lock.update([neighbour], 5.0, frameCenter: frameCenter);
      expect(lock.center!.dx, closeTo(1150, 0.01));
    });
  });
}
