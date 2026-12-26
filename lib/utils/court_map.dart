import 'dart:math' as math;
import 'dart:ui';

import 'package:hooplab/models/live_workout.dart';
import 'package:hooplab/models/recording_mode.dart';
import 'package:hooplab/models/session.dart';
import 'package:hooplab/utils/shot_type_classifier.dart';

/// The half court HoopLab draws its shot maps on, in **feet**.
///
/// Court coordinates are `(x, y)`: `x` runs across the court (0 = the middle,
/// ±25 = the sidelines) and `y` runs away from the baseline (0 = baseline,
/// 47 = the half-court line). The rim therefore sits at `(0, 5.25)`.
///
/// Dimensions are the standard full-size markings (NBA/college); a high-school
/// or FIBA court differs mainly in the three-point radius, which only changes
/// where the arc is drawn, not how shots are placed.
class HalfCourt {
  const HalfCourt._();

  /// Sideline to sideline.
  static const double width = 50.0;

  /// Baseline to the half-court line.
  static const double length = 47.0;

  /// Rim centre, measured out from the baseline.
  static const double rimFromBaseline = 5.25;
  static const double rimDiameter = 1.5;
  static const double rimHeight = 10.0;

  /// Backboard: 6 ft wide, its face 4 ft in from the baseline.
  static const double backboardFromBaseline = 4.0;
  static const double backboardWidth = 6.0;

  /// The key / paint: 16 ft wide, running from the baseline to the free-throw
  /// line 19 ft out, with a 6 ft radius circle centred on that line.
  static const double laneWidth = 16.0;
  static const double freeThrowFromBaseline = 19.0;
  static const double freeThrowCircleRadius = 6.0;

  /// Restricted-area arc under the basket.
  static const double restrictedAreaRadius = 4.0;

  /// Three-point line: a 23.75 ft arc around the rim that meets the straight
  /// corner segments 22 ft from the middle, 14 ft up from the baseline.
  static const double threePointRadius = 23.75;
  static const double threePointCornerX = 22.0;
  static const double threePointCornerY = 14.0;

  /// Centre circle (only its near half falls inside a half court).
  static const double centerCircleRadius = 6.0;

  static const Offset rim = Offset(0, rimFromBaseline);

  /// The floor itself: x ∈ [-25, 25], y ∈ [0, 47].
  static bool contains(Offset courtSpot, {double slack = 0}) =>
      courtSpot.dx >= -width / 2 - slack &&
      courtSpot.dx <= width / 2 + slack &&
      courtSpot.dy >= -slack &&
      courtSpot.dy <= length + slack;

  /// Pull a spot just outside the lines back onto the floor.
  static Offset clampToCourt(Offset courtSpot) => Offset(
        courtSpot.dx.clamp(-width / 2, width / 2),
        courtSpot.dy.clamp(0.0, length),
      );

  /// True when a spot is beyond the three-point line (corners included).
  static bool isThree(Offset courtSpot) {
    if (courtSpot.dx.abs() >= threePointCornerX) return true;
    return (courtSpot - rim).distance >= threePointRadius;
  }
}

/// Which corner the camera films from: the half-court/sideline corner on the
/// left of the court as the map is drawn, or the one on the right.
///
/// Nothing in a recording says which of the two the phone was actually on, so
/// the map assumes [left] (matching the diagram in `RecordingAngleGuide`). A
/// session filmed from the other corner reads as a mirror image of itself.
enum CourtSide { left, right }

/// A shot placed on the half court.
class CourtShot {
  final bool made;

  /// Where it was taken from, in court feet (see [HalfCourt]).
  final Offset spot;
  final ShotType type;

  const CourtShot({
    required this.made,
    required this.spot,
    this.type = ShotType.unknown,
  });
}

/// A workout or session's shots placed on the court, plus a count of the ones
/// that could not be placed (no release seen, or the geometry put them off the
/// floor). Both numbers are shown so the map never silently drops attempts.
class CourtShotMap {
  final List<CourtShot> shots;
  final int unlocated;

  const CourtShotMap({required this.shots, required this.unlocated});

  static const empty = CourtShotMap(shots: [], unlocated: 0);

  bool get isEmpty => shots.isEmpty;
  bool get isNotEmpty => shots.isNotEmpty;
  int get total => shots.length + unlocated;
}

/// Turns a shot's on-screen release point into a spot on the floor.
///
/// ## The idea
///
/// HoopLab prescribes exactly one camera position — the corner where the
/// half-court line meets a sideline, phone landscape, aimed across the court at
/// the rim. That fixes the camera's place on the floor, which is what makes the
/// inverse projection possible at all: a release point in the frame is a ray out
/// of a *known* spot, and the only unknown left is how far along that ray the
/// shooter stood.
///
/// Both inputs are measured **relative to the rim, in rim widths**, the unit the
/// rest of the pipeline already works in (shot typing, make detection). That is
/// what removes every camera unknown: the rim is a 1.5 ft circle at a
/// known distance, so its on-screen width *is* the lens calibration. No focal
/// length, resolution, aspect ratio or zoom needs to be known or stored.
///
///  * **Horizontally** the offset is an angle off the camera→rim line — a
///    well-conditioned bearing, and the strongest signal on the map.
///  * **Vertically** the offset is the perspective drop between the rim (10 ft)
///    and the ball at release (~8 ft). That drop shrinks with distance, which is
///    what pins the shot down along the ray.
///
/// ## How accurate this is
///
/// Enough to read *where a player shoots from* — clusters, sides, in/out of the
/// paint, roughly inside or outside the arc. Not enough to measure a shot's
/// distance. The depth solve leans on assumptions that vary shot to shot
/// (release height, camera height, standing exactly on the corner), and it gets
/// softer the further out the shot is, where a rim-width of on-screen error
/// covers several feet of floor. Shots whose geometry lands off the court are
/// reported as unlocated rather than being dragged onto the nearest line.
class CourtProjection {
  /// Which corner the phone filmed from.
  final CourtSide side;

  /// How high the lens sat, in feet.
  final double cameraHeight;

  const CourtProjection({
    this.side = CourtSide.left,
    this.cameraHeight = tripodCameraHeight,
  });

  /// Tripod rig: mounted "waist–chest height" per the setup tip.
  static const double tripodCameraHeight = 4.5;

  /// Ground rig: phone resting on the floor, tilted up.
  static const double groundCameraHeight = 0.4;

  /// Camera height for the rig the footage was shot on.
  factory CourtProjection.forMode(
    RecordingMode mode, {
    CourtSide side = CourtSide.left,
  }) =>
      CourtProjection(
        side: side,
        cameraHeight: switch (mode) {
          RecordingMode.tripod => tripodCameraHeight,
          RecordingMode.ground => groundCameraHeight,
        },
      );

  /// Height the ball leaves the hands, in feet. A layup is finished up at the
  /// rim, a jump shot released from around the shooter's head — a difference
  /// worth keeping, because release height is what sets the depth scale.
  static double releaseHeightFor(ShotType type) => switch (type) {
        ShotType.layup => 9.0,
        ShotType.floater => 8.4,
        ShotType.jumpshot => 8.0,
        ShotType.unknown => 8.2,
      };

  /// Depth along the camera axis is only believable inside this band; outside
  /// it the vertical offset has degenerated (a release level with the rim's
  /// apparent height implies an infinitely distant shot).
  static const double _minDepth = 6.0;
  static const double _maxDepth = 80.0;

  /// Nobody shoots from further out than this; anything past it is noise.
  static const double _maxShotDistance = 32.0;

  /// How far outside the lines a solved spot may land before it is thrown away
  /// instead of being nudged back on.
  static const double _courtSlack = 5.0;

  /// Where the phone stands, in court feet.
  Offset get cameraSpot => side == CourtSide.left
      ? const Offset(-HalfCourt.width / 2, HalfCourt.length)
      : const Offset(HalfCourt.width / 2, HalfCourt.length);

  /// Floor distance from the camera to the rim (~48.7 ft from the corner).
  double get cameraToRim => (HalfCourt.rim - cameraSpot).distance;

  /// Unit vector from the camera to the rim — the camera's forward axis.
  Offset get _forward => (HalfCourt.rim - cameraSpot) / cameraToRim;

  /// The camera's right in the image: forward rotated -90° (screen x grows to
  /// the right, and the court's y axis runs away from the baseline).
  Offset get _right => Offset(_forward.dy, -_forward.dx);

  /// Tangent of the angle one rim width subtends at the camera. The rim is a
  /// 1.5 ft circle whose silhouette is always its diameter wide, whatever angle
  /// it is seen from, so this holds for the corner view.
  double get radiansPerRimWidth => HalfCourt.rimDiameter / cameraToRim;

  /// Place a shot on the court from its release point, given as an offset from
  /// the rim **in rim widths** (x right, y down — screen axes).
  ///
  /// Returns null when the geometry cannot place it on the floor.
  Offset? project(Offset releaseFromRim, {ShotType type = ShotType.unknown}) {
    final releaseHeight = releaseHeightFor(type);
    final rise = releaseHeight - cameraHeight;
    // A release level with the lens carries no depth information at all.
    if (rise.abs() < 0.5) return null;

    final du = releaseFromRim.dx * radiansPerRimWidth;
    final dv = releaseFromRim.dy * radiansPerRimWidth;

    // The rim's apparent height above the lens, minus the release point's
    // apparent drop below it, leaves the release point's own elevation angle —
    // and with a known release height that gives the distance.
    final elevation = (HalfCourt.rimHeight - cameraHeight) / cameraToRim - dv;
    final depth = rise / elevation;
    if (!depth.isFinite || depth < _minDepth || depth > _maxDepth) return null;

    final spot = cameraSpot + _forward * depth + _right * (depth * du);
    if ((spot - HalfCourt.rim).distance > _maxShotDistance) return null;
    if (!HalfCourt.contains(spot, slack: _courtSlack)) return null;
    return HalfCourt.clampToCourt(spot);
  }
}

/// Where a shot was launched from, in the same coordinate space as the points
/// themselves.
///
/// The launch is the part of the arc up to its apex (the highest point, i.e.
/// smallest screen y); the release is the point on that upswing furthest from
/// the rim — the ball at the shooter's hands, before it travels in. Falls back
/// to the first sighting, and returns null with no path.
///
/// Shared by the live tracker and the offline map so a shot scored live and the
/// same shot re-analysed from the gallery land on the same spot.
Offset? releaseSpotOf(List<Offset> ballPoints, Offset rimCenter) {
  if (ballPoints.isEmpty) return null;
  var apex = 0;
  for (var i = 1; i < ballPoints.length; i++) {
    if (ballPoints[i].dy < ballPoints[apex].dy) apex = i;
  }
  var spot = ballPoints.first;
  var bestDist = (spot - rimCenter).distanceSquared;
  for (var i = 0; i <= apex; i++) {
    final d = (ballPoints[i] - rimCenter).distanceSquared;
    if (d > bestDist) {
      bestDist = d;
      spot = ballPoints[i];
    }
  }
  return spot;
}

/// Builds the court maps the summary screens draw, from either pipeline's saved
/// shots. Live and offline store their release points differently — live keeps
/// the rim-relative offset the tracker measured, offline keeps raw video pixels
/// plus the rim it scored against — so each gets its own adapter, and both end
/// up in the same rim-width unit before projection.
class CourtShotMapper {
  const CourtShotMapper._();

  /// Live workout → court map. The rig is recorded on the workout, so the
  /// camera height matches how it was actually filmed.
  static CourtShotMap fromLiveWorkout(
    LiveWorkout workout, {
    CourtSide side = CourtSide.left,
  }) {
    final projection = CourtProjection.forMode(workout.mode, side: side);
    final shots = <CourtShot>[];
    var unlocated = 0;
    for (final shot in workout.shots) {
      // Workouts saved before the tracker measured a rim-relative release fall
      // back to an estimate from the frame position they did keep.
      final rel = shot.releaseFromRim ?? legacyReleaseFromRim(shot.spot);
      final spot =
          rel == null ? null : projection.project(rel, type: shot.shotType);
      if (spot == null) {
        unlocated++;
        continue;
      }
      shots.add(CourtShot(made: shot.made, spot: spot, type: shot.shotType));
    }
    return CourtShotMap(shots: shots, unlocated: unlocated);
  }

  /// Analysed video session → court map. [mode] is the rig the footage was shot
  /// on (sessions don't record it, so the caller passes the current setting).
  static CourtShotMap fromSavedShots(
    List<SavedShot> saved, {
    RecordingMode mode = RecordingMode.tripod,
    CourtSide side = CourtSide.left,
  }) {
    final projection = CourtProjection.forMode(mode, side: side);
    final shots = <CourtShot>[];
    var unlocated = 0;
    for (final shot in saved) {
      final spot = _projectSaved(shot, projection);
      if (spot == null) {
        unlocated++;
        continue;
      }
      shots.add(CourtShot(made: shot.isMake, spot: spot, type: shot.shotType));
    }
    return CourtShotMap(shots: shots, unlocated: unlocated);
  }

  /// Offline shots carry the ball path, the rim they were scored against and
  /// the rim's width, all in native video pixels — dividing through by the rim
  /// width gives the rim-relative offset the projection wants. Sessions saved
  /// before the rim width was recorded have no scale, so they cannot be placed.
  static Offset? _projectSaved(SavedShot shot, CourtProjection projection) {
    final rim = shot.hoopPosition;
    final rimWidth = shot.rimWidth;
    if (rim == null || rimWidth == null || rimWidth <= 0) return null;
    final release = releaseSpotOf(shot.ballTrajectory, rim);
    if (release == null) return null;
    return projection.project(
      (release - rim) / rimWidth,
      type: shot.shotType,
    );
  }
}

/// Coarse rim-relative release offset for live workouts saved before the
/// tracker recorded one, recovered from the frame-normalised release point.
///
/// Those records only kept where the ball was in the frame (x over the frame's
/// width, y over its height). Two things make an estimate possible anyway: the
/// live view guides the user to keep the rim centred, and recording is locked
/// to landscape. So assume the rim sat at the middle of a 16:9 frame and that
/// the lens is an ordinary phone wide angle, and convert. It is rough — good
/// enough to keep old workouts on the map, not a substitute for the measured
/// offset new ones store.
Offset? legacyReleaseFromRim(Offset? framePoint) {
  if (framePoint == null) return null;
  const frameAspect = 16 / 9;
  // Focal length in frame widths for a ~65° horizontal field of view.
  const focal = 0.5 / _tanHalfFov;
  // How wide the rim reads in that frame, as a fraction of the frame width.
  final rimWidth = focal * (HalfCourt.rimDiameter / _cornerToRim);
  if (rimWidth <= 0) return null;
  return Offset(
    (framePoint.dx - 0.5) / rimWidth,
    // y was normalised over the frame height; rescale it to frame widths so
    // both axes share one angular scale.
    ((framePoint.dy - 0.5) / frameAspect) / rimWidth,
  );
}

const double _tanHalfFov = 0.637; // tan(32.5°)
final double _cornerToRim =
    (HalfCourt.rim - const Offset(-HalfCourt.width / 2, HalfCourt.length))
        .distance;

/// Angle of the arc break-point on the three-point line, measured at the rim.
/// Exposed so the painter and any zone logic agree on where the arc meets the
/// straight corner segments.
final double threePointBreakAngle = math.atan2(
  HalfCourt.threePointCornerY - HalfCourt.rimFromBaseline,
  HalfCourt.threePointCornerX,
);
