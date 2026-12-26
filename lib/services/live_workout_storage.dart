import 'package:hooplab/models/live_workout.dart';
import 'package:hooplab/services/json_list_file.dart';

/// Persists saved live workouts to a JSON file in the documents directory,
/// mirroring [SessionStorage] but kept in its own file so the video-analysis
/// history and the live-workout history never interfere with each other.
class LiveWorkoutStorage {
  static final _store = JsonListFile<LiveWorkout>(
    'live_workouts.json',
    fromJson: LiveWorkout.fromJson,
    toJson: (w) => w.toJson(),
  );

  static Future<List<LiveWorkout>> loadAll() => _store.read();

  static Future<void> save(LiveWorkout workout) async {
    final workouts = await loadAll();
    final idx = workouts.indexWhere((w) => w.id == workout.id);
    if (idx >= 0) {
      workouts[idx] = workout;
    } else {
      workouts.insert(0, workout);
    }
    await _store.write(workouts);
  }

  static Future<void> delete(String id) async {
    final workouts = await loadAll();
    workouts.removeWhere((w) => w.id == id);
    await _store.write(workouts);
  }
}
