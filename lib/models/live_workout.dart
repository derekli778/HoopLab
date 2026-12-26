import 'dart:ui';

import 'package:hooplab/models/recording_mode.dart';
import 'package:hooplab/utils/shot_type_classifier.dart';

/// One scored attempt from a live workout: whether it went in, what kind of shot
/// it was, and where it was released from.
///
/// The release is kept two ways. [spot] is where it sat in the frame (0–1, so it
/// is independent of the camera's resolution), which is what the live view draws
/// against. [releaseFromRim] is the same point measured **from the rim, in rim
/// widths** — the camera-free unit `CourtProjection` needs to put the shot on a
/// half court. Both are null when the release could not be located: the shot
/// still counts, it just has no place on the map.
class LiveShotRecord {
  final bool made;
  final ShotType shotType;
  final Offset? spot;
  final Offset? releaseFromRim;

  const LiveShotRecord({
    required this.made,
    this.shotType = ShotType.unknown,
    this.spot,
    this.releaseFromRim,
  });

  factory LiveShotRecord.fromJson(Map<String, dynamic> json) => LiveShotRecord(
        made: json['made'] == true,
        shotType: ShotType.values.firstWhere(
          (t) => t.name == json['shot_type'],
          orElse: () => ShotType.unknown,
        ),
        spot: _offset(json['spot']),
        releaseFromRim: _offset(json['release_from_rim']),
      );

  Map<String, dynamic> toJson() => {
        'made': made,
        'shot_type': shotType.name,
        'spot': _json(spot),
        'release_from_rim': _json(releaseFromRim),
      };

  static Offset? _offset(dynamic value) => value == null
      ? null
      : Offset(
          (value['dx'] as num).toDouble(),
          (value['dy'] as num).toDouble(),
        );

  static Map<String, double>? _json(Offset? offset) =>
      offset == null ? null : {'dx': offset.dx, 'dy': offset.dy};
}

/// A saved live-workout session: the shot-by-shot record of one run of the live
/// scoring view. Every headline figure the workout shows — makes, total, make %,
/// longest streak, the shot map — is derived from [shots], so the persisted list
/// is the single source of truth.
class LiveWorkout {
  final String id;
  final DateTime createdAt;
  final RecordingMode mode;
  final List<LiveShotRecord> shots;

  const LiveWorkout({
    required this.id,
    required this.createdAt,
    required this.mode,
    required this.shots,
  });

  int get total => shots.length;
  int get makes => shots.where((s) => s.made).length;
  int get misses => total - makes;
  double get makePercentage => total > 0 ? makes / total * 100 : 0;

  /// Longest run of consecutive makes, in the order the shots were taken.
  int get longestStreak {
    var best = 0, run = 0;
    for (final s in shots) {
      if (s.made) {
        run++;
        if (run > best) best = run;
      } else {
        run = 0;
      }
    }
    return best;
  }

  /// How many of each shot type were taken (only types that actually occurred).
  Map<ShotType, int> get shotTypeCounts {
    final counts = <ShotType, int>{};
    for (final s in shots) {
      if (s.shotType == ShotType.unknown) continue;
      counts[s.shotType] = (counts[s.shotType] ?? 0) + 1;
    }
    return counts;
  }

  /// The shots that have a location on the map, in taken order.
  List<LiveShotRecord> get locatedShots =>
      [for (final s in shots) if (s.spot != null) s];

  factory LiveWorkout.fromJson(Map<String, dynamic> json) => LiveWorkout(
        id: json['id'] ?? '',
        createdAt: DateTime.parse(json['created_at']),
        mode: RecordingModeInfo.fromStorageKey(json['mode'] ?? 'tripod'),
        shots: (json['shots'] as List<dynamic>? ?? [])
            .map((s) => LiveShotRecord.fromJson(s as Map<String, dynamic>))
            .toList(),
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'created_at': createdAt.toIso8601String(),
        'mode': mode.storageKey,
        'shots': shots.map((s) => s.toJson()).toList(),
      };
}
