import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hooplab/models/live_workout.dart';
import 'package:hooplab/models/recording_mode.dart';
import 'package:hooplab/services/live_workout_storage.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

class _TempPathProvider extends PathProviderPlatform {
  _TempPathProvider(this.path);
  final String path;

  @override
  Future<String?> getApplicationDocumentsPath() async => path;
}

void main() {
  late Directory tempDir;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('hooplab_store_test');
    PathProviderPlatform.instance = _TempPathProvider(tempDir.path);
  });

  tearDown(() {
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  LiveWorkout workout(String id) => LiveWorkout(
        id: id,
        createdAt: DateTime(2026, 12, 24),
        mode: RecordingMode.tripod,
        shots: const [LiveShotRecord(made: true)],
      );

  test('an unreadable history file is kept, not overwritten, on the next save',
      () async {
    // A history file that was cut off mid-write.
    const truncated = '[{"id":"old-1","created_at":"2026-12-01T10:00:00.000"';
    final file = File('${tempDir.path}/live_workouts.json')
      ..writeAsStringSync(truncated);

    await LiveWorkoutStorage.save(workout('new'));

    // The new workout is saved...
    final all = await LiveWorkoutStorage.loadAll();
    expect(all.map((w) => w.id), ['new']);
    expect(file.existsSync(), isTrue);

    // ...and the old bytes survive in a backup instead of being destroyed.
    final backups = tempDir
        .listSync()
        .whereType<File>()
        .where((f) => f.path.contains('live_workouts.json.corrupt-'))
        .toList();
    expect(backups, hasLength(1));
    expect(backups.single.readAsStringSync(), truncated);
  });

  test('saving leaves no temp file behind', () async {
    await LiveWorkoutStorage.save(workout('a'));
    await LiveWorkoutStorage.save(workout('b'));
    final names = tempDir.listSync().map((e) => e.uri.pathSegments.last);
    expect(names, ['live_workouts.json']);
    expect((await LiveWorkoutStorage.loadAll()).map((w) => w.id), ['b', 'a']);
  });
}
