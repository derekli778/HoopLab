import 'package:flutter_test/flutter_test.dart';
import 'package:hooplab/models/live_workout.dart';
import 'package:hooplab/models/recording_mode.dart';
import 'package:hooplab/utils/shot_type_classifier.dart';

LiveShotRecord _shot(bool made, {ShotType type = ShotType.unknown, Offset? spot}) =>
    LiveShotRecord(made: made, shotType: type, spot: spot);

LiveWorkout _workout(List<LiveShotRecord> shots) => LiveWorkout(
      id: 'w1',
      createdAt: DateTime(2026, 7, 24, 15, 7),
      mode: RecordingMode.tripod,
      shots: shots,
    );

void main() {
  group('LiveWorkout derived stats', () {
    test('counts makes, misses, total and make%', () {
      final w = _workout([_shot(true), _shot(false), _shot(true), _shot(true)]);
      expect(w.total, 4);
      expect(w.makes, 3);
      expect(w.misses, 1);
      expect(w.makePercentage, 75);
    });

    test('an empty workout has 0% and no streak, not a divide-by-zero', () {
      final w = _workout([]);
      expect(w.total, 0);
      expect(w.makePercentage, 0);
      expect(w.longestStreak, 0);
    });

    test('longestStreak is the longest run of consecutive makes', () {
      // makes: X . X X X . X X  -> longest run = 3
      final w = _workout([
        _shot(true),
        _shot(false),
        _shot(true),
        _shot(true),
        _shot(true),
        _shot(false),
        _shot(true),
        _shot(true),
      ]);
      expect(w.longestStreak, 3);
    });

    test('longestStreak of an all-makes workout is the shot count', () {
      final w = _workout([_shot(true), _shot(true), _shot(true)]);
      expect(w.longestStreak, 3);
    });

    test('shotTypeCounts tallies known types and ignores unknown', () {
      final w = _workout([
        _shot(true, type: ShotType.jumpshot),
        _shot(false, type: ShotType.jumpshot),
        _shot(true, type: ShotType.layup),
        _shot(true, type: ShotType.unknown),
      ]);
      expect(w.shotTypeCounts[ShotType.jumpshot], 2);
      expect(w.shotTypeCounts[ShotType.layup], 1);
      expect(w.shotTypeCounts.containsKey(ShotType.unknown), isFalse);
    });

    test('locatedShots keeps only shots that have a spot', () {
      final w = _workout([
        _shot(true, spot: const Offset(0.5, 0.4)),
        _shot(false),
        _shot(true, spot: const Offset(0.2, 0.6)),
      ]);
      expect(w.locatedShots.length, 2);
    });
  });

  group('LiveWorkout JSON', () {
    test('round-trips through JSON, spots and all', () {
      final w = _workout([
        _shot(true, type: ShotType.jumpshot, spot: const Offset(0.3, 0.45)),
        _shot(false, type: ShotType.layup),
      ]);

      final restored = LiveWorkout.fromJson(w.toJson());

      expect(restored.id, w.id);
      expect(restored.createdAt, w.createdAt);
      expect(restored.mode, RecordingMode.tripod);
      expect(restored.total, 2);
      expect(restored.makes, 1);
      expect(restored.shots.first.shotType, ShotType.jumpshot);
      expect(restored.shots.first.spot, const Offset(0.3, 0.45));
      expect(restored.shots[1].spot, isNull);
    });

    test('tolerates missing / malformed fields', () {
      final restored = LiveWorkout.fromJson({
        'id': 'x',
        'created_at': DateTime(2026, 1, 1).toIso8601String(),
        // no mode, no shots
      });
      expect(restored.mode, RecordingMode.tripod);
      expect(restored.total, 0);
    });
  });
}
