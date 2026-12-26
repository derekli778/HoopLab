import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:hooplab/models/clip.dart';
import 'package:hooplab/models/recording_mode.dart';
import 'package:hooplab/models/rim_plan.dart';
import 'package:hooplab/models/session.dart';
import 'package:hooplab/pages/rim_setup.dart';
import 'package:hooplab/services/recording_mode_storage.dart';
import 'package:hooplab/services/session_storage.dart';
import 'package:hooplab/utils/analysis_planner.dart';
import 'package:hooplab/utils/make_detector.dart';
import 'package:hooplab/utils/shot_detector.dart';
import 'package:hooplab/utils/shot_quality_evaluator.dart';
import 'package:hooplab/utils/shot_type_classifier.dart';
import 'package:hooplab/utils/shooting_form_analyzer.dart';
import 'package:hooplab/widgets/clean_video_player.dart';
import 'package:hooplab/widgets/trajectory_overlay.dart';
import 'package:hooplab/utils/trajectory_prediction.dart';
import 'package:hooplab/utils/shooting_pose_detector.dart';
import 'package:ultralytics_yolo/ultralytics_yolo.dart';
import 'package:pro_video_editor/pro_video_editor.dart';
import 'package:google_mlkit_pose_detection/google_mlkit_pose_detection.dart';
import 'package:ffmpeg_kit_flutter_new/ffmpeg_kit.dart';
import 'package:ffmpeg_kit_flutter_new/ffprobe_kit.dart';
import 'package:ffmpeg_kit_flutter_new/return_code.dart';
import 'package:path/path.dart' as p;

class ViewerPage extends StatefulWidget {
  final String? videoPath;

  /// Which hoop to analyse, per section of the video. Flows that already know
  /// (e.g. a rim chosen while trimming) can pass it in; otherwise the user
  /// picks one on the rim-setup screen before analysis, and an empty plan
  /// means "use the rim nearest the middle of the frame".
  final RimPlan? rimPlan;

  const ViewerPage({super.key, this.videoPath, this.rimPlan});

  @override
  State<ViewerPage> createState() => _ViewerPageState();
}

class _ViewerPageState extends State<ViewerPage> {
  bool isAnalyzing = false;
  bool isUploading = false;
  String analysisStatus = '';
  late Clip clip;

  // Clean video player
  final GlobalKey<CleanVideoPlayerState> _videoPlayerKey = GlobalKey();
  Duration _currentVideoPosition = Duration.zero;
  Duration? _sliderSeekPosition; // Track slider position separately
  Timer? _sliderSeekDebouncer;
  StreamSubscription? analysisSubscription;
  YOLO? yoloModel;
  // Completes true once the model has actually loaded (false if it failed).
  // Analysis awaits this rather than checking `yoloModel != null`, which is set
  // before loading finishes and stays set even when loading throws.
  Future<bool>? _yoloReady;
  ShootingPoseDetector? poseDetector;
  int totalFramesToProcess = 0;
  int framesProcessed = 0;
  int totalDetections = 0;
  int shootingFramesDetected = 0; // Track frames with shooting motion
  int currentShotIndex = 0; // Track which shot we're viewing
  bool _isCancelled = false; // Track if extraction is cancelled
  Directory? _framesDir; // Temp dir for extracted frames, cleaned up after analysis

  // Frames are extracted at a capped resolution to keep per-frame inference
  // fast. YOLO boxes and ML Kit landmarks are scaled back up by these factors
  // so the overlay and every downstream pixel-threshold heuristic keep working
  // in native video pixels — downscaling stays invisible to everything but the
  // extract/detect hot path.
  double _analysisScaleX = 1.0;
  double _analysisScaleY = 1.0;

  // Native video dimensions, captured during frame extraction. Detections are
  // stored in native pixels, so this gives the frame's middle for picking the
  // centre-most rim (the only hoop we score) when several are in view.
  Size? _nativeVideoSize;

  // Cap the long edge of extracted frames. YOLO letterboxes to 640 internally
  // and ML Kit resizes further, so past this we only pay extra JPEG decode /
  // encode cost for detail the models never actually see.
  static const int _kMaxFrameLongSide = 1280;

  // The coarse planning pass only has to answer "could a shot be happening
  // around here?", so it runs at a fraction of the rate and resolution of the
  // real pass — and without pose, which is the expensive part. 640 is YOLO's
  // own letterbox size, so nothing is lost to the detector.
  //
  // The rate lives on AnalysisPlannerConfig, not here: it is only safe because
  // that config's rim-proximity window is loose, so the two must be read (and
  // changed) together.
  static final double _kCoarseFps = const AnalysisPlannerConfig().coarseFps;
  static const int _kCoarseFrameLongSide = 640;

  // JPEG quality for extracted frames (FFmpeg -q:v, lower is better). The dense
  // pass feeds pose estimation, which reads fine detail off a small crop of the
  // player, so it stays high. The coarse pass only needs boxes good enough to
  // say "look here", and its frames are written, read back and decoded once
  // each — so a cheaper encode is a straight saving on all three.
  static const int _kDenseJpegQuality = 3;
  static const int _kCoarseJpegQuality = 6;

  // Below this duration, analyse the whole video and skip planning. Short clips
  // have little to save, and they are exactly the ones a user scrubs frame by
  // frame — so they keep pose (and the skeleton overlay) everywhere.
  static const double _kMinDurationForStaging = 45.0;

  // Frames from each densely-analysed span, kept as separate lists. Shot
  // segmentation runs per span so its frame-counted thresholds only ever see a
  // uniformly-sampled, native-rate timeline. Empty means the whole video was
  // analysed as one span.
  final List<List<FrameData>> _denseSegments = [];

  // Per-frame / per-detection logs help when debugging detection but flood the
  // platform log channel and measurably slow the hot loop. Flip on only when
  // diagnosing detection quality.
  static const bool _kVerboseFrameLogs = false;

  // Locks onto the player who first held the ball; tracked via bbox IoU across
  // frames so pose detection stays on the same person after the ball leaves.
  Rect? _shooterBbox;

  // Throttles the analysis progress repaint. Rebuilding the viewer tree once
  // per analyzed frame put a full layout+paint of the player, overlay and heat
  // map on the same thread as the analysis, dozens of times a second, to move a
  // progress bar by a pixel.
  DateTime? _lastProgressPaint;
  static const Duration _kProgressPaintInterval = Duration(milliseconds: 100);

  // What the current analysis pass is doing, for the progress line — the coarse
  // planning scan and the real analysis are very different waits.
  String _progressLabel = 'Analyzing';

  // Detection settings. There is one prescribed recording angle (half-court /
  // sideline corner, camera aimed at the rim), so there is no mode to choose.
  bool showPoseSkeleton = false; // Toggle to show pose bones

  // The hoop to analyse, per section of the video — chosen by the user before
  // analysis on the rim-setup screen. Empty means "nearest the frame's middle",
  // the rule the app used before rims could be picked.
  RimPlan _rimPlan = RimPlan.empty;

  // Video handled by CleanVideoPlayer

  // Clean display - just show ball trajectory
  @override
  void initState() {
    super.initState();
    _rimPlan = widget.rimPlan ?? RimPlan.empty;
    initializeYoloModel();
    initializeVideoPlayer();
    initializeClip();
  }

  // Video listener handled by CleanVideoPlayer

  // Video position tracking handled by CleanVideoPlayer callback


  /// Source video geometry and timing, probed once per analysis run so the
  /// coarse and dense passes don't each pay for it.
  Future<
      ({double fps, int width, int height, double durationSeconds})?>
      _probeVideo() async {
    final videoFile = File(widget.videoPath!);
    if (!videoFile.existsSync()) {
      debugPrint('❌ Video file does not exist: ${widget.videoPath}');
      return null;
    }

    // Get actual video metadata using ProVideoEditor
    debugPrint('📊 Getting video metadata using ProVideoEditor...');

    final video = EditorVideo.file(widget.videoPath!);
    final metadata = await ProVideoEditor.instance.getMetadata(video);

    final videoDurationSeconds = metadata.duration.inMilliseconds / 1000.0;
    final videoWidth = metadata.resolution.width.toInt();
    final videoHeight = metadata.resolution.height.toInt();
    _nativeVideoSize = Size(videoWidth.toDouble(), videoHeight.toDouble());

    debugPrint(
      '📊 Video metadata: ${videoWidth}x$videoHeight, ${videoDurationSeconds}s',
    );

    // Get video FPS using FFprobe
    debugPrint('📊 Getting video FPS with FFprobe...');
    final probeSession = await FFprobeKit.getMediaInformation(
      widget.videoPath!,
    );
    final mediaInfo = probeSession.getMediaInformation();

    // Extract FPS from media info
    double videoFPS = 30.0; // Default fallback
    if (mediaInfo != null) {
      final streams = mediaInfo.getStreams();
      for (final stream in streams) {
        final streamType = stream.getType();
        if (streamType == 'video') {
          final fpsString = stream.getAverageFrameRate();
          if (fpsString != null && fpsString.isNotEmpty) {
            // FPS comes as fraction like "30000/1001" or "30/1"
            final parts = fpsString.split('/');
            if (parts.length == 2) {
              final num = double.tryParse(parts[0]) ?? 30.0;
              final den = double.tryParse(parts[1]) ?? 1.0;
              videoFPS = num / den;
            }
          }
          break;
        }
      }
    }

    debugPrint('🎬 Video native FPS: ${videoFPS.toStringAsFixed(2)}');

    return (
      fps: videoFPS,
      width: videoWidth,
      height: videoHeight,
      durationSeconds: videoDurationSeconds,
    );
  }

  /// Extract JPEG frames into [outputDir] at [fps], capped to [longSide] on the
  /// long edge, optionally restricted to a `[startSeconds, +durationSeconds]`
  /// slice of the video.
  ///
  /// Returns the frame paths in presentation order together with the factors
  /// that map extracted pixels back to native video pixels — the caller owns
  /// applying them, because the coarse and dense passes extract at different
  /// resolutions and must not share a cached scale.
  Future<({List<String> paths, double scaleX, double scaleY})?> _extractFrames({
    required ({double fps, int width, int height, double durationSeconds}) info,
    required double fps,
    required int longSide,
    required Directory outputDir,
    required int jpegQuality,
    double? startSeconds,
    double? durationSeconds,
  }) async {
    // Downscale frames to a model-friendly resolution — the single biggest
    // analysis speed-up. YOLO's native JPEG decode, the method-channel
    // payload, and especially the crop decode/encode all scale with pixel
    // count, so a 4K frame costs ~9x a 720p one for detail the models
    // never see. We only ever downscale, keep dimensions even for the JPEG
    // encoder, and record the exact ratio so coordinates map back to native.
    final sourceLongSide =
        info.width > info.height ? info.width : info.height;
    var scaleFilter = '';
    var extractedWidth = info.width;
    var extractedHeight = info.height;
    if (sourceLongSide > longSide) {
      final ratio = longSide / sourceLongSide;
      extractedWidth = (info.width * ratio).round() & ~1; // force even
      extractedHeight = (info.height * ratio).round() & ~1;
      scaleFilter = 'scale=$extractedWidth:$extractedHeight:flags=bilinear';
    }

    final outputPattern = p.join(outputDir.path, 'frame_%06d.jpg');

    // The `fps` filter is only worth its cost when we actually want a different
    // cadence than the source — asking for the native rate makes it a no-op
    // resampler that still walks every frame.
    final filters = <String>[
      if ((fps - info.fps).abs() > 0.01) 'fps=$fps',
      if (scaleFilter.isNotEmpty) scaleFilter,
    ];
    final filterArg = filters.isEmpty ? '' : '-vf "${filters.join(',')}" ';
    // `-ss` ahead of `-i` is the fast seek: FFmpeg jumps to the keyframe before
    // the target instead of decoding the whole preamble, which is the entire
    // point of extracting only the spans we care about. Since FFmpeg 2.1 it is
    // still frame-accurate — it decodes forward to the exact position.
    final seekArg = startSeconds == null || startSeconds <= 0
        ? ''
        : '-ss ${startSeconds.toStringAsFixed(3)} ';
    final durationArg =
        durationSeconds == null ? '' : '-t ${durationSeconds.toStringAsFixed(3)} ';
    final ffmpegCommand =
        '$seekArg-i "${widget.videoPath}" $durationArg$filterArg'
        '-q:v $jpegQuality "$outputPattern"';

    debugPrint('📹 FFmpeg command: $ffmpegCommand');

    final session = await FFmpegKit.execute(ffmpegCommand);
    final returnCode = await session.getReturnCode();

    if (!ReturnCode.isSuccess(returnCode)) {
      debugPrint('❌ FFmpeg failed with return code: $returnCode');
      final output = await session.getOutput();
      debugPrint('FFmpeg output: $output');
      return null;
    }

    final paths =
        outputDir
            .listSync()
            .whereType<File>()
            .where((f) => f.path.endsWith('.jpg'))
            .map((f) => f.path)
            .toList()
          ..sort();

    return (
      paths: paths,
      scaleX: info.width / extractedWidth,
      scaleY: info.height / extractedHeight,
    );
  }


  void _showErrorDialog(String title, String message) {
    if (!mounted) return;

    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: Text(message),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('OK'),
          ),
        ],
      ),
    );
  }

  void _segmentShots() {
    if (clip.frames.isEmpty) return;

    // The detector (and every downstream scorer) is tuned to the camera rig the
    // user selected in Settings — tripod (level, true geometry) vs on-the-ground
    // (tilted up, foreshortened vertical). It segments on the ball's approach to
    // a rim, uses pose / "shoot" motion only to rescue ambiguous shots, and
    // falls back to motion windows so it never silently detects nothing.
    final mode = recordingModeNotifier.value;
    debugPrint('🏀 Detecting shots (${mode.storageKey} rig)...');
    // Which hoop to score is the user's call: the rim plan carries the hoop
    // they picked for each section of the video. With no plan, fall back to the
    // rim nearest the middle of the frame — the hoop they were told to centre.
    final frameCenter = _nativeVideoSize == null
        ? null
        : Offset(_nativeVideoSize!.width / 2, _nativeVideoSize!.height / 2);

    // Each densely-analysed span is segmented independently. Within a span the
    // cadence is the native frame rate, exactly as when the whole video is
    // analysed in one go, so every frame-counted threshold in ShotDetector and
    // MakeDetector keeps the meaning it was tuned for. When the video was
    // analysed whole there is a single segment and this is the original path.
    // Segments are then cut again wherever the chosen hoop changes, so no
    // segment is ever measured against two different rims.
    final segments = _rimSegments(
      _denseSegments.isEmpty ? [clip.frames] : _denseSegments,
      frameCenter,
    );
    final cfg = ShotDetectorConfig.forMode(mode);

    List<({({List<FrameData> frames, Offset? anchor}) segment, ShotWindow window})>
        findWindows({required bool allowFallback}) {
      final found = <({
        ({List<FrameData> frames, Offset? anchor}) segment,
        ShotWindow window
      })>[];
      for (final segment in segments) {
        if (segment.frames.isEmpty) continue;
        final windows = ShotDetector.detect(
          segment.frames,
          config: cfg,
          frameCenter: segment.anchor,
          allowFallback: allowFallback,
        );
        for (final w in windows) {
          found.add((segment: segment, window: w));
        }
      }
      return found;
    }

    // The motion-window fallback exists so a clip never silently yields nothing.
    // Run it only if *no* span found a shot: applied per span it would
    // manufacture a shot in every span geometry had already rejected, inflating
    // the count on exactly the videos staging is used for.
    var found = findWindows(allowFallback: segments.length == 1);
    if (found.isEmpty && segments.length > 1) {
      found = findWindows(allowFallback: true);
    }

    // Spans are analysed in video order already, but sort explicitly so shot
    // numbering and next/previous navigation always follow the video.
    found.sort((a, b) => a.segment.frames[a.window.startIndex].timestamp
        .compareTo(b.segment.frames[b.window.startIndex].timestamp));

    final shots = <Shot>[];
    for (final entry in found) {
      final w = entry.window;
      final shotFrames =
          entry.segment.frames.sublist(w.startIndex, w.endIndex + 1);

      // Refine the target hoop per shot, restricted to the rim the user chose
      // for this stretch of video, falling back to the rim the detector locked
      // onto.
      final targetHoop =
          _findTargetHoop(shotFrames, frameCenter: entry.segment.anchor) ??
              w.hoop;

      final ballPositions = <Offset>[];
      for (final f in shotFrames) {
        final b = f.detections.where((d) => d.isBall).firstOrNull;
        if (b != null) ballPositions.add(b.center);
      }

      final shot = Shot(
        id: shots.length,
        frames: shotFrames,
        startTime: shotFrames.first.timestamp,
        endTime: shotFrames.last.timestamp,
        hoopPosition: targetHoop,
      );

      // Score only when we have a hoop and enough of an arc; otherwise the shot
      // is still surfaced (unscored) rather than dropped.
      if (targetHoop != null && ballPositions.length >= 3) {
        final hoopBBox =
            _computeHoopBBoxForTarget(shotFrames, targetHoop) ?? w.hoopBBox;
        _scoreShot(shot, ballPositions, targetHoop, hoopBBox, mode);
      }

      shots.add(shot);
    }

    setState(() {
      clip.shots = shots;
      currentShotIndex = shots.isNotEmpty ? 0 : -1;
    });

    debugPrint('🏀 Shot detection complete: ${shots.length} shot(s)');
  }

  /// Pair each stretch of analysed frames with the hoop chosen for it.
  ///
  /// Without a rim plan this is a no-op: every segment gets [frameCenter], the
  /// centred-hoop rule the app has always used. With one, a segment that runs
  /// across a section boundary is cut there, because a segment is measured
  /// against a single rim from start to finish — the ball's distance to "the
  /// hoop" has to mean one hoop.
  List<({List<FrameData> frames, Offset? anchor})> _rimSegments(
    List<List<FrameData>> segments,
    Offset? frameCenter,
  ) {
    final plan = _rimPlan;
    if (plan.isEmpty) {
      return [
        for (final frames in segments)
          if (frames.isNotEmpty) (frames: frames, anchor: frameCenter),
      ];
    }

    final out = <({List<FrameData> frames, Offset? anchor})>[];
    for (final segment in segments) {
      if (segment.isEmpty) continue;
      var current = <FrameData>[];
      var currentIndex = plan.indexAt(segment.first.timestamp);
      for (final frame in segment) {
        final index = plan.indexAt(frame.timestamp);
        if (index != currentIndex && current.isNotEmpty) {
          out.add((
            frames: current,
            anchor: plan.sections[currentIndex].anchor,
          ));
          current = <FrameData>[];
        }
        currentIndex = index;
        current.add(frame);
      }
      if (current.isNotEmpty) {
        out.add((frames: current, anchor: plan.sections[currentIndex].anchor));
      }
    }
    debugPrint(
      '🎯 Rim plan: ${plan.length} section(s) → ${out.length} segment(s)',
    );
    return out;
  }

  /// Score a segmented shot: MAKE/MISS + accuracy from the model's "made"
  /// label (preferred) or rim-crossing geometry, plus an independent
  /// shooting-form quality score. Populates [shot] in place. Shared by both
  /// segmentation paths so scoring stays identical.
  void _scoreShot(
    Shot shot,
    List<Offset> ballPositions,
    Offset targetHoop,
    BoundingBox? hoopBBox,
    RecordingMode mode,
  ) {
    final hoopRadius = hoopBBox != null ? hoopBBox.width / 2 : 30.0;

    // The rim's on-screen width is the clip's only real-world scale reference
    // (a rim is 1.5 ft across), so keep it: the shot map reads release points in
    // rim widths to place them on a court.
    shot.rimWidth = hoopBBox?.width.abs();

    // Make/miss from several independent signals (made label, ball through the
    // rim opening, net-occlusion swish, rim crossing) so clean makes register
    // even when the Y-axis crossing geometry can't see them. This is the same
    // detection used live and is intentionally camera-independent — a make is a
    // make regardless of the rig — so no per-mode config is applied here.
    final finalResult = MakeDetector.detect(
      frames: shot.frames,
      ballPoints: ballPositions,
      rimCenter: targetHoop,
      rimBBox: hoopBBox,
      rimRadius: hoopRadius,
    );

    // Shooting-form quality, independent of whether the shot went in. The arc /
    // release-angle bands are shifted for the ground rig, whose upward tilt
    // makes every arc read flatter on screen.
    final quality = ShotQualityEvaluator.evaluateShotQuality(
      ballTrajectory: ballPositions,
      hoopPosition: targetHoop,
      hoopRadius: hoopRadius,
      profile: ShotArcProfile.forMode(mode),
    );

    // Shot type (layup / jump shot / floater) from the ball's arc relative to
    // the rim. Purely geometric and camera-independent — the same classifier the
    // live tracker uses — so a shot labelled live and the same shot re-analysed
    // here get the same type.
    final typeResult = ShotTypeClassifier.classify(
      ballTrajectory: ballPositions,
      rimCenter: targetHoop,
      rimWidth: hoopBBox?.width ?? hoopRadius * 2,
    );
    shot.shotType = typeResult.type;
    debugPrint('🏷️ Shot ${shot.id} type: ${typeResult.type.label} '
        '(${typeResult.reason}, conf ${typeResult.confidence.toStringAsFixed(2)})');

    // Body mechanics (arm angles + knee bend) from the shooter's pose track.
    // Measured in 3D so the same posture reads consistently regardless of where
    // on the court the shooter stands relative to the camera.
    final shooterPoses = <Pose>[];
    for (final f in shot.frames) {
      final p = f.poses;
      if (p != null && p.isNotEmpty) shooterPoses.add(p.first);
    }
    final form = ShootingFormAnalyzer.analyze(shooterPoses);

    final verdict = finalResult.made ? 'MAKE' : 'MISS';
    debugPrint('🏀 Shot ${shot.id}: $verdict via ${finalResult.method} '
        '(${finalResult.confidence.name} confidence)');
    if (form.hasData) {
      debugPrint('🧍 Form: set=${form.setElbowAngle?.round()}° '
          'release=${form.releaseElbowAngle?.round()}° '
          'knee=${form.kneeBendAngle?.round()}° '
          'depth=${form.usedDepth} score=${form.postureScore?.round()}');
    }

    // Lead with body-mechanics cues (arm/knees — what the shooter can actually
    // change), then the ball-flight cues.
    final cues = <String>[...form.cues, ...quality.cues];

    // Blend the flight-quality score with the posture score when we have both.
    final hasFlight = quality.overallScore > 0;
    double? combinedScore;
    if (hasFlight && form.postureScore != null) {
      combinedScore = quality.overallScore * 0.5 + form.postureScore! * 0.5;
    } else if (hasFlight) {
      combinedScore = quality.overallScore;
    } else if (form.postureScore != null) {
      combinedScore = form.postureScore;
    }

    final feedbackText = cues.isNotEmpty ? cues.join(' • ') : null;
    shot.formScore = combinedScore;
    shot.feedback = feedbackText;
    shot.verdictMethod = finalResult.method;
    shot.prediction =
        feedbackText != null ? '$verdict • $feedbackText' : verdict;

    if (finalResult.confidence != ShotConfidence.high) {
      debugPrint(
        '⚠️ Shot ${shot.id} ${finalResult.confidence} confidence (${finalResult.method})',
      );
    }
  }

  /// Find the target hoop for a shot.
  ///
  /// When [frameCenter] is given we only ever score the rim the user centred,
  /// so the hoop nearest the middle of the frame wins outright and the
  /// multi-hoop rim-crossing disambiguation below is skipped. Without it (e.g.
  /// unit tests) it falls back to picking which hoop the ball went through.
  Offset? _findTargetHoop(List<FrameData> shotFrames, {Offset? frameCenter}) {
    if (shotFrames.isEmpty) return null;

    // Collect all unique hoop positions across shot frames
    Map<String, List<Offset>> hoopPositions = {};

    for (final frame in shotFrames) {
      final hoopDetections = frame.detections
          .where((d) => d.isRim)
          .toList();

      for (final hoop in hoopDetections) {
        final hoopPos = Offset(hoop.bbox.centerX, hoop.bbox.centerY);

        // Group hoops by proximity (within 50 pixels = same hoop)
        bool foundGroup = false;
        for (final key in hoopPositions.keys) {
          final existingPositions = hoopPositions[key]!;
          final avgPos = _averageOffset(existingPositions);

          if ((hoopPos - avgPos).distance < 50) {
            existingPositions.add(hoopPos);
            foundGroup = true;
            break;
          }
        }

        if (!foundGroup) {
          hoopPositions['hoop_${hoopPositions.length}'] = [hoopPos];
        }
      }
    }

    if (hoopPositions.isEmpty) {
      debugPrint('❌ No hoops detected in shot frames');
      return null;
    }

    debugPrint('🎯 Found ${hoopPositions.length} unique hoop(s) in shot');

    // Centre-most rim wins: only the hoop the user framed in the middle is
    // scored, so the ball never gets attributed to a background rim.
    if (frameCenter != null) {
      Offset? centerMost;
      var bestDistance = double.infinity;
      for (final positions in hoopPositions.values) {
        final avg = _averageOffset(positions);
        final distance = (avg - frameCenter).distanceSquared;
        if (distance < bestDistance) {
          bestDistance = distance;
          centerMost = avg;
        }
      }
      return centerMost;
    }

    // If only one hoop, easy choice
    if (hoopPositions.length == 1) {
      final positions = hoopPositions.values.first;
      return _averageOffset(positions);
    }

    // Multiple hoops: use rim crossing to identify which one the ball went
    // through. "Minimum proximity" fails here because a central background
    // hoop can have a small min-distance even if the ball never crossed it.
    //
    // Instead, run calculateShotAccuracyFromRimCrossing for each candidate.
    // A confirmed rim crossing (high/medium confidence) means the ball
    // actually passed through that hoop's plane. Low/insufficient confidence
    // means only a proximity estimate — ball never crossed that rim.
    final ballPositions = <Offset>[];
    for (final frame in shotFrames) {
      final ball = frame.detections
          .where((d) => d.isBall)
          .firstOrNull;
      if (ball != null) {
        ballPositions.add(Offset(ball.bbox.centerX, ball.bbox.centerY));
      }
    }

    if (ballPositions.length >= 3) {
      Offset? bestHoop;
      double bestAccuracy = -1;
      bool bestHasRimCrossing = false;

      for (final entry in hoopPositions.entries) {
        final avgHoopPos = _averageOffset(entry.value);
        final bbox = _computeHoopBBoxForTarget(shotFrames, avgHoopPos);
        final radius = bbox != null ? bbox.width / 2 : 30.0;

        final result = TrajectoryPredictor.calculateShotAccuracyFromRimCrossing(
          ballPoints: List.from(ballPositions),
          hoopPosition: avgHoopPos,
          hoopBBox: bbox,
          hoopRadius: radius,
          // No frames: static bbox, no dynamic tracking during hoop selection
        );

        final hasRimCrossing = result.confidence == ShotConfidence.high ||
            result.confidence == ShotConfidence.medium;

        debugPrint(
          '  Hoop at (${avgHoopPos.dx.toInt()}, ${avgHoopPos.dy.toInt()}): '
          'accuracy=${result.accuracy.toStringAsFixed(1)}% '
          'confidence=${result.confidence} rimCrossing=$hasRimCrossing',
        );

        // Priority: confirmed rim crossing > proximity estimate.
        // Within the same tier, higher accuracy wins.
        if (!bestHasRimCrossing && hasRimCrossing) {
          bestHasRimCrossing = true;
          bestAccuracy = result.accuracy;
          bestHoop = avgHoopPos;
        } else if (bestHasRimCrossing == hasRimCrossing &&
            result.accuracy > bestAccuracy) {
          bestAccuracy = result.accuracy;
          bestHoop = avgHoopPos;
        }
      }

      // Only trust the rim-crossing result if it was a confirmed crossing.
      // A proximity estimate (no confirmed crossing) is unreliable from the
      // diagonal corner angle — fall through to direction-of-travel instead.
      if (bestHoop != null && bestHasRimCrossing) {
        debugPrint(
          '✅ Target hoop selected by rim crossing: '
          '(${bestHoop.dx.toInt()}, ${bestHoop.dy.toInt()})',
        );
        return bestHoop;
      }

      // TIER 2: Direction of travel.
      // The ball always moves toward the target hoop regardless of view angle.
      // Dot product of (travel direction) · (vector from last ball pos to hoop)
      // is positive for the target hoop and negative (or smaller) for hoops
      // behind/beside the ball's path.  This is the same logic used in the
      // trajectory overlay to draw the red ring on the correct hoop.
      final firstBall = ballPositions.first;
      final lastBall = ballPositions.last;
      final travelDx = lastBall.dx - firstBall.dx;
      final travelDy = lastBall.dy - firstBall.dy;
      final travelMagSq = travelDx * travelDx + travelDy * travelDy;

      if (travelMagSq > 100) {
        Offset? dirHoop;
        double bestDirAlignment = double.negativeInfinity;

        for (final entry in hoopPositions.entries) {
          final avgHoopPos = _averageOffset(entry.value);
          final toHoopDx = avgHoopPos.dx - lastBall.dx;
          final toHoopDy = avgHoopPos.dy - lastBall.dy;
          final alignment = travelDx * toHoopDx + travelDy * toHoopDy;

          debugPrint(
            '  Direction check — hoop at (${avgHoopPos.dx.toInt()}, '
            '${avgHoopPos.dy.toInt()}): alignment=${alignment.toStringAsFixed(0)}',
          );

          if (alignment > bestDirAlignment) {
            bestDirAlignment = alignment;
            dirHoop = avgHoopPos;
          }
        }

        if (dirHoop != null && bestDirAlignment > 0) {
          debugPrint(
            '✅ Target hoop selected by direction of travel: '
            '(${dirHoop.dx.toInt()}, ${dirHoop.dy.toInt()})',
          );
          return dirHoop;
        }
      }

      // TIER 3: Endpoint proximity.
      // Direction was ambiguous (ball barely moved). Fall back to which hoop
      // the ball's final positions are closest to.
      final endStart = (ballPositions.length * 0.7).round().clamp(
        0,
        ballPositions.length - 1,
      );
      final endPositions = ballPositions.sublist(endStart);

      String? endpointHoopKey;
      double endpointClosestAvg = double.infinity;

      for (final hoopKey in hoopPositions.keys) {
        final avgHoopPos = _averageOffset(hoopPositions[hoopKey]!);
        double sumDist = 0;
        for (final pos in endPositions) {
          sumDist += (pos - avgHoopPos).distance;
        }
        final avgDist = sumDist / endPositions.length;

        debugPrint(
          '  Endpoint check — hoop at (${avgHoopPos.dx.toInt()}, '
          '${avgHoopPos.dy.toInt()}): avg endpoint dist=${avgDist.toStringAsFixed(1)}px',
        );

        if (avgDist < endpointClosestAvg) {
          endpointClosestAvg = avgDist;
          endpointHoopKey = hoopKey;
        }
      }

      if (endpointHoopKey != null) {
        final targetPos = _averageOffset(hoopPositions[endpointHoopKey]!);
        debugPrint(
          '✅ Target hoop selected by endpoint proximity: '
          '(${targetPos.dx.toInt()}, ${targetPos.dy.toInt()})',
        );
        return targetPos;
      }
    }

    // TIER 4: All-frame minimum proximity — last resort fallback.
    debugPrint('⚠️ Falling back to all-frame proximity-based hoop selection');
    Map<String, double> minDistances = {};

    for (final hoopKey in hoopPositions.keys) {
      final hoopPositionsList = hoopPositions[hoopKey]!;
      final avgHoopPos = _averageOffset(hoopPositionsList);
      double minDistance = double.infinity;

      for (final frame in shotFrames) {
        final ballDetections = frame.detections
            .where((d) => d.isBall)
            .toList();

        if (ballDetections.isNotEmpty) {
          final ballPos = Offset(
            ballDetections.first.bbox.centerX,
            ballDetections.first.bbox.centerY,
          );
          final distance = (ballPos - avgHoopPos).distance;
          if (distance < minDistance) minDistance = distance;
        }
      }
      minDistances[hoopKey] = minDistance;
    }

    String? targetHoopKey;
    double closestDistance = double.infinity;

    for (final entry in minDistances.entries) {
      debugPrint(
        '  Hoop ${entry.key}: min distance = ${entry.value.toStringAsFixed(1)}px',
      );
      if (entry.value < closestDistance) {
        closestDistance = entry.value;
        targetHoopKey = entry.key;
      }
    }

    if (targetHoopKey != null) {
      final targetHoopPositions = hoopPositions[targetHoopKey]!;
      final targetPos = _averageOffset(targetHoopPositions);
      debugPrint(
        '✅ Target hoop selected by proximity: '
        '(${targetPos.dx.toInt()}, ${targetPos.dy.toInt()})',
      );
      return targetPos;
    }

    return null;
  }

  /// Compute the average bounding box for a specific hoop directly from a
  /// list of frames. Filters to detections within 100px of [targetHoopPos]
  /// so background hoops don't pollute the result.
  BoundingBox? _computeHoopBBoxForTarget(
    List<FrameData> frames,
    Offset targetHoopPos,
  ) {
    double sumX1 = 0, sumY1 = 0, sumX2 = 0, sumY2 = 0;
    int count = 0;

    for (final frame in frames) {
      for (final d in frame.detections) {
        if (!d.isRim) {
          continue;
        }

        final center = Offset(d.bbox.centerX, d.bbox.centerY);
        if ((center - targetHoopPos).distance > 100) continue;

        sumX1 += d.bbox.x1;
        sumY1 += d.bbox.y1;
        sumX2 += d.bbox.x2;
        sumY2 += d.bbox.y2;
        count++;
      }
    }

    if (count == 0) return null;
    return BoundingBox(
      x1: sumX1 / count,
      y1: sumY1 / count,
      x2: sumX2 / count,
      y2: sumY2 / count,
    );
  }

  /// Calculate average of a list of offsets
  Offset _averageOffset(List<Offset> offsets) {
    if (offsets.isEmpty) return Offset.zero;

    double sumX = 0, sumY = 0;
    for (final offset in offsets) {
      sumX += offset.dx;
      sumY += offset.dy;
    }

    return Offset(sumX / offsets.length, sumY / offsets.length);
  }

  /// Get average hoop bounding box for a frame range
  /// Check if current shot has ended and auto-advance to next shot
  void _checkShotAutoAdvance(Duration position) {
    if (clip.shots.isEmpty ||
        currentShotIndex < 0 ||
        currentShotIndex >= clip.shots.length) {
      return;
    }

    final currentShot = clip.shots[currentShotIndex];
    final currentTimeSec = position.inMilliseconds / 1000.0;

    // Check if we've passed the end of the current shot (with small buffer)
    if (currentTimeSec > currentShot.endTime + 0.5) {
      // Move to next shot
      final nextIndex =
          (currentShotIndex + 1) %
          clip.shots.length; // Loop back to 0 after last shot

      setState(() {
        currentShotIndex = nextIndex;
      });

      // Seek to start of next shot
      final nextShot = clip.shots[nextIndex];
      //safeSeekTo(Duration(milliseconds: (nextShot.startTime * 1000).round()));
      _videoPlayerKey.currentState?.seekTo(
        Duration(milliseconds: (nextShot.startTime * 1000).round()),
      );

      debugPrint(
        '🔄 Auto-advanced to shot ${nextIndex + 1}/${clip.shots.length}',
      );
    }
  }

  void _deleteCurrentShot() {
    if (clip.shots.isEmpty ||
        currentShotIndex < 0 ||
        currentShotIndex >= clip.shots.length) {
      return;
    }

    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Delete Shot'),
        content: Text(
          'Delete shot ${currentShotIndex + 1}? This cannot be undone.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () {
              Navigator.of(context).pop();
              setState(() {
                clip.shots.removeAt(currentShotIndex);

                // Adjust currentShotIndex after deletion
                if (clip.shots.isEmpty) {
                  currentShotIndex = -1;
                } else if (currentShotIndex >= clip.shots.length) {
                  currentShotIndex = clip.shots.length - 1;
                }

                debugPrint(
                  '🗑️ Shot deleted. ${clip.shots.length} shots remaining',
                );
              });
            },
            style: TextButton.styleFrom(foregroundColor: Colors.red),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
  }

  void initializeClip() {
    clip = Clip(
      id: "1",
      name: "Test Clip",
      videoPath: widget.videoPath!,
      frames: [],
    );
  }

  void initializeVideoPlayer() {
    // Video player initialization handled by CleanVideoPlayer widget
  }

  void initializeYoloModel() {
    _yoloReady = _loadYoloModel();
    _initPoseDetector();
  }

  Future<bool> _loadYoloModel() async {
    try {
      final model = YOLO(
        modelPath: 'best_float16',
        task: YOLOTask.detect,
        useMultiInstance: true,
      );
      yoloModel = model;
      final loaded = await model.loadModel();
      debugPrint(loaded
          ? '✅ YOLO model loaded successfully'
          : '❌ YOLO model reported it did not load');
      return loaded;
    } catch (e, st) {
      debugPrint('❌ Error initializing YOLO: $e');
      debugPrint('$st');
      return false;
    }
  }

  void _initPoseDetector() {
    try {
      poseDetector = ShootingPoseDetector(
        options: PoseDetectorOptions(
          mode: PoseDetectionMode.single,
          model: PoseDetectionModel.base,
        ),
      );
      debugPrint('✅ ML Kit pose detector initialized');
    } catch (e, st) {
      debugPrint('❌ Error initializing pose detector: $e');
      debugPrint('$st');
    }
  }

  @override
  void dispose() {
    _isCancelled = true; // Cancel any ongoing frame extraction
    _sliderSeekDebouncer?.cancel();
    analysisSubscription?.cancel();
    poseDetector?.dispose();
    // Each page creates its own native model instance (useMultiInstance), so
    // it must be released here or every analysis leaks one.
    yoloModel?.dispose();
    try {
      _framesDir?.deleteSync(recursive: true);
    } catch (_) {}
    super.dispose();
  }

  Rect? _selectShooterBbox(List<Rect> personBoxes, Offset? ballPosition) {
    if (personBoxes.isEmpty) return _shooterBbox;

    if (_shooterBbox == null) {
      // Not locked yet — wait for ball to appear, then pick the person whose
      // box contains (or is closest to) the ball.
      if (ballPosition == null) return null;
      Rect? best;
      double bestDist = double.infinity;
      for (final person in personBoxes) {
        if (person.contains(ballPosition)) {
          _shooterBbox = person;
          debugPrint('🔒 Shooter locked (ball inside person box)');
          return person;
        }
        final d = (person.center - ballPosition).distance;
        if (d < bestDist) {
          bestDist = d;
          best = person;
        }
      }
      // Only lock if the ball is near the person (roughly within 1 person-width)
      if (best != null && bestDist < best.width * 1.5) {
        _shooterBbox = best;
        debugPrint('🔒 Shooter locked (nearest to ball, ${bestDist.toStringAsFixed(0)}px)');
        return best;
      }
      return null;
    }

    // Already locked — pick person box with highest IoU to previous shooter box.
    Rect? best;
    double bestIoU = 0;
    for (final person in personBoxes) {
      final iou = _iou(person, _shooterBbox!);
      if (iou > bestIoU) {
        bestIoU = iou;
        best = person;
      }
    }
    if (best != null && bestIoU > 0.1) {
      _shooterBbox = best;
      return best;
    }
    // No overlap — likely brief occlusion. Keep last-known bbox.
    return _shooterBbox;
  }

  double _iou(Rect a, Rect b) {
    final ix1 = a.left > b.left ? a.left : b.left;
    final iy1 = a.top > b.top ? a.top : b.top;
    final ix2 = a.right < b.right ? a.right : b.right;
    final iy2 = a.bottom < b.bottom ? a.bottom : b.bottom;
    final iw = ix2 - ix1;
    final ih = iy2 - iy1;
    if (iw <= 0 || ih <= 0) return 0;
    final inter = iw * ih;
    final union = a.width * a.height + b.width * b.height - inter;
    return union <= 0 ? 0 : inter / union;
  }

  // Takes the already-in-memory frame bytes (read once for YOLO) so we decode
  // the JPEG a single time per frame instead of re-reading it from disk.
  //
  // The decode deliberately goes through `dart:ui` (the platform's
  // libjpeg-turbo/Skia path) rather than `img.decodeJpg`. JPEG entropy decoding
  // in pure Dart was the single largest cost in the whole analysis loop — a
  // full 1280x720 frame every frame — and it was being paid to keep a crop that
  // is a small fraction of that area. Cropping on a canvas means only the crop
  // is ever read back into Dart, so the expensive encoder now sees a few
  // hundred pixels a side instead of the entire frame.
  Future<({String path, Offset origin})?> _cropAroundBbox(
    Uint8List frameBytes,
    Rect bbox,
  ) async {
    ui.Image? frame;
    ui.Image? cropImage;
    try {
      final codec = await ui.instantiateImageCodec(frameBytes);
      final uiFrame = await codec.getNextFrame();
      codec.dispose();
      frame = uiFrame.image;

      // Pad 30% around the person so MLKit sees head + feet + limbs at full extension.
      const padRatio = 0.3;
      final padX = bbox.width * padRatio;
      final padY = bbox.height * padRatio;
      final left = (bbox.left - padX).clamp(0, frame.width.toDouble()).toInt();
      final top = (bbox.top - padY).clamp(0, frame.height.toDouble()).toInt();
      final right = (bbox.right + padX).clamp(0, frame.width.toDouble()).toInt();
      final bottom = (bbox.bottom + padY).clamp(0, frame.height.toDouble()).toInt();
      final cropW = right - left;
      final cropH = bottom - top;
      if (cropW < 32 || cropH < 32) return null;

      final recorder = ui.PictureRecorder();
      Canvas(recorder).drawImageRect(
        frame,
        Rect.fromLTWH(
          left.toDouble(),
          top.toDouble(),
          cropW.toDouble(),
          cropH.toDouble(),
        ),
        Rect.fromLTWH(0, 0, cropW.toDouble(), cropH.toDouble()),
        Paint()..filterQuality = FilterQuality.none,
      );
      final picture = recorder.endRecording();
      cropImage = await picture.toImage(cropW, cropH);
      picture.dispose();

      // Encoded by the engine (native code, off the Dart thread) rather than
      // with the pure-Dart `img.encodeJpg`, which ran on the UI isolate for
      // every frame and could make the progress UI stutter. ML Kit reads PNG
      // as happily as JPEG.
      final png = await cropImage.toByteData(format: ui.ImageByteFormat.png);
      if (png == null) return null;

      // No `flush: true`: that forces an fsync on every single frame for a
      // scratch file ML Kit reads back microseconds later in the same process.
      final dir = _framesDir?.path ?? Directory.systemTemp.path;
      final outPath = p.join(dir, 'shooter_crop.png');
      await File(outPath).writeAsBytes(png.buffer.asUint8List());
      return (path: outPath, origin: Offset(left.toDouble(), top.toDouble()));
    } catch (e) {
      debugPrint('❌ Crop failed: $e');
      return null;
    } finally {
      // These hold native image memory that GC won't reclaim promptly; leaking
      // one per frame is how an analysis run runs a device out of memory.
      frame?.dispose();
      cropImage?.dispose();
    }
  }

  void _showAnalysisCompleteSnackbar() {
    if (!mounted) return;
    final total = clip.shots.length;
    final makes = clip.shots
        .where((s) => s.prediction?.startsWith('MAKE') ?? false)
        .length;
    final misses = total - makes;
    final pct = total > 0 ? (makes / total * 100).toStringAsFixed(0) : '—';

    final messenger = ScaffoldMessenger.of(context);
    messenger.clearSnackBars();
    messenger.showSnackBar(
      SnackBar(
        behavior: SnackBarBehavior.floating,
        duration: const Duration(seconds: 6),
        content: Text(
          total == 0
              ? 'Analysis complete · no shots detected'
              : 'Analysis complete · $total shot${total == 1 ? '' : 's'} · '
                  '$makes made · $misses missed · $pct%',
          style: const TextStyle(fontWeight: FontWeight.w600),
        ),
        action: total == 0
            ? null
            : SnackBarAction(
                label: 'Save',
                onPressed: _promptSaveSession,
              ),
      ),
    );
  }

  SavedShot _toSavedShot(Shot shot) {
    // shot.prediction is "MAKE • feedback…" or "MISS • feedback…"; strip to bare verdict.
    String? verdict;
    if (shot.prediction != null) {
      final p = shot.prediction!;
      if (p.startsWith('MAKE')) {
        verdict = 'MAKE';
      } else if (p.startsWith('MISS')) {
        verdict = 'MISS';
      }
    }
    return SavedShot(
      id: shot.id,
      startTime: shot.startTime,
      endTime: shot.endTime,
      prediction: verdict,
      formScore: shot.formScore,
      feedback: shot.feedback,
      ballTrajectory: shot.ballTrajectory,
      hoopPosition: shot.hoopPosition,
      rimWidth: shot.rimWidth,
      shotType: shot.shotType,
    );
  }

  String _defaultSessionName() {
    final now = DateTime.now();
    const months = [
      'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun',
      'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
    ];
    final hour = now.hour % 12 == 0 ? 12 : now.hour % 12;
    final min = now.minute.toString().padLeft(2, '0');
    final ampm = now.hour < 12 ? 'AM' : 'PM';
    return '${months[now.month - 1]} ${now.day} · $hour:$min $ampm';
  }

  Future<void> _promptSaveSession() async {
    if (clip.shots.isEmpty) return;

    final makes = clip.shots.where((s) => s.prediction?.startsWith('MAKE') ?? false).length;
    final total = clip.shots.length;
    final controller = TextEditingController(text: _defaultSessionName());

    final String? name;
    try {
      name = await showDialog<String>(
        context: context,
        builder: (dialogCtx) => AlertDialog(
          title: const Text('Save session'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('$makes / $total made'),
              const SizedBox(height: 12),
              TextField(
                controller: controller,
                autofocus: true,
                decoration: const InputDecoration(
                  labelText: 'Session name',
                  border: OutlineInputBorder(),
                ),
                onSubmitted: (v) => Navigator.pop(dialogCtx, v.trim()),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogCtx),
              child: const Text('Cancel'),
            ),
            TextButton(
              onPressed: () =>
                  Navigator.pop(dialogCtx, controller.text.trim()),
              child: const Text('Save'),
            ),
          ],
        ),
      );
    } finally {
      controller.dispose();
    }

    if (name == null || name.isEmpty) return;

    final now = DateTime.now();
    final session = Session(
      id: now.microsecondsSinceEpoch.toString(),
      createdAt: now,
      updatedAt: now,
      videoPath: widget.videoPath ?? '',
      name: name,
      shots: clip.shots.map(_toSavedShot).toList(),
    );
    await SessionStorage.save(session);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('Saved "$name" · $makes/$total made'),
        behavior: SnackBarBehavior.floating,
      ),
    );
  }

  // Landmarks come back in crop-local pixels. Shift by the crop origin to reach
  // extracted-frame space, then scale up to native video pixels so poses line up
  // with the detections and the overlay (which all live in native coordinates).
  ShootingPoseResult _shiftPoseResult(ShootingPoseResult r, Offset origin) {
    Pose shift(Pose p) => Pose(
      landmarks: {
        for (final e in p.landmarks.entries)
          e.key: PoseLandmark(
            type: e.value.type,
            x: (e.value.x + origin.dx) * _analysisScaleX,
            y: (e.value.y + origin.dy) * _analysisScaleY,
            z: e.value.z,
            likelihood: e.value.likelihood,
          ),
      },
    );
    return ShootingPoseResult(
      isShootingMotion: r.isShootingMotion,
      poses: r.poses.map(shift).toList(),
      shootingConfidence: r.shootingConfidence,
      shootingPose: r.shootingPose == null ? null : shift(r.shootingPose!),
      shootingDuration: r.shootingDuration,
    );
  }

  Stream<FrameData> analyzeVideoFrames() async* {
    // Wait for the model rather than racing it: a tap on Analyze right after
    // the page opens would otherwise send every frame to an unloaded model,
    // each failure would be swallowed per frame, and the run would finish
    // "successfully" with zero shots.
    final ready = await (_yoloReady ?? Future.value(false));
    if (!ready || yoloModel == null) {
      debugPrint('❌ YOLO model not loaded');
      _showErrorDialog(
        'Detector Failed to Load',
        'The shot-detection model could not be loaded on this device, so the '
            'video was not analyzed. Restart the app and try again.',
      );
      return;
    }

    // Timed from the very start: FFmpeg decoding the video and writing frames
    // to disk is real time the user waits, and reporting only the per-frame
    // loop made the pipeline look far faster than it actually is.
    final totalStopwatch = Stopwatch()..start();
    _denseSegments.clear();

    if (mounted) {
      setState(() {
        isUploading = true;
        analysisStatus = 'Reading video…';
      });
    }
    final info = await _probeVideo();
    if (mounted) {
      setState(() => isUploading = false);
    }
    if (info == null) {
      debugPrint('❌ Video probe failed');
      _showErrorDialog(
        'Frame Extraction Failed',
        'Could not read the video. It may be missing or in an unsupported '
            'format.',
      );
      return;
    }
    if (_isCancelled) return;

    _framesDir?.deleteSync(recursive: true); // Clean up any previous run
    _framesDir = Directory.systemTemp.createTempSync('hooplab_frames');
    final framesDir = _framesDir!;
    final frameCenter = Offset(info.width / 2, info.height / 2);

    var extractionMs = 0;
    final analysisStopwatch = Stopwatch();

    try {
      // ---- Coarse planning pass ---------------------------------------------
      //
      // Most of a shooting session is not a shot: chasing the rebound, walking
      // back, dribbling, resetting. A cheap low-rate, low-resolution, pose-free
      // scan finds where the shots actually are, so the expensive full-fidelity
      // pass only runs there. Short clips skip this entirely — there is nothing
      // to save, and they are the ones users scrub frame by frame.
      var spans = const <AnalysisSpan>[];
      var coarseFrames = <FrameData>[];
      if (info.durationSeconds >= _kMinDurationForStaging) {
        if (mounted) {
          setState(() => analysisStatus = 'Scanning for shots…');
        }
        final coarseDir = Directory(p.join(framesDir.path, 'coarse'))
          ..createSync(recursive: true);
        final extractSw = Stopwatch()..start();
        final coarse = await _extractFrames(
          info: info,
          fps: _kCoarseFps,
          longSide: _kCoarseFrameLongSide,
          outputDir: coarseDir,
          jpegQuality: _kCoarseJpegQuality,
        );
        extractionMs += extractSw.elapsedMilliseconds;
        if (_isCancelled) return;

        if (coarse != null && coarse.paths.isNotEmpty) {
          totalFramesToProcess = coarse.paths.length;
          coarseFrames = await _analyzePass(
            frames: [
              for (int i = 0; i < coarse.paths.length; i++)
                (path: coarse.paths[i], timestamp: i / _kCoarseFps),
            ],
            scaleX: coarse.scaleX,
            scaleY: coarse.scaleY,
            runPose: false,
            progressLabel: 'Scanning for shots',
          ).toList();
          if (_isCancelled) return;

          spans = AnalysisPlanner.planDenseSpans(
            coarseFrames: coarseFrames,
            videoDurationSeconds: info.durationSeconds,
            frameCenter: frameCenter,
            rimPlan: _rimPlan.isEmpty ? null : _rimPlan,
          );
          debugPrint(
            '🗺️ Planner: ${spans.length} dense span(s) from '
            '${coarseFrames.length} coarse frames — $spans',
          );
        }
      }

      // The planner returns nothing when it cannot help: no rim was ever seen,
      // nothing looked like a shot, or the spans covered so much of the video
      // that staging would be pure overhead. All three mean "analyse it all".
      final staged = spans.isNotEmpty;
      if (!staged) {
        debugPrint('🎞️ Analysing the full video at native rate');
        coarseFrames = [];
      }

      // ---- Dense pass(es) ---------------------------------------------------
      final denseRanges = staged
          ? spans
          : [AnalysisSpan(0, info.durationSeconds)];

      // Progress is counted in dense frames — the coarse pass is already done
      // and its frames are cheap by comparison.
      totalFramesToProcess = denseRanges.fold<int>(
        0,
        (sum, s) => sum + (s.duration * info.fps).ceil(),
      );
      framesProcessed = 0;
      totalDetections = 0;
      analysisStopwatch.start();

      var coarseCursor = 0;
      for (int i = 0; i < denseRanges.length; i++) {
        if (_isCancelled) {
          debugPrint('❌ Analysis cancelled during dense pass');
          return;
        }
        final span = denseRanges[i];

        // Emit the coarse frames that fall before this span so the overlay has
        // a continuous timeline: detections stay visible while scrubbing the
        // parts of the video no shot happened in. They are never fed to shot
        // segmentation — only the uniform, native-rate dense frames are.
        while (coarseCursor < coarseFrames.length &&
            coarseFrames[coarseCursor].timestamp < span.startSeconds) {
          final f = coarseFrames[coarseCursor++];
          // Counted here rather than when the coarse pass produced it: the
          // coarse frames inside dense spans are thrown away, so only the ones
          // that survive into the timeline belong in the total.
          totalDetections += f.detections.length;
          yield f;
        }
        while (coarseCursor < coarseFrames.length &&
            coarseFrames[coarseCursor].timestamp <= span.endSeconds) {
          coarseCursor++; // superseded by the dense frames about to be emitted
        }

        final spanDir = Directory(p.join(framesDir.path, 'dense_$i'))
          ..createSync(recursive: true);
        final extractSw = Stopwatch()..start();
        final dense = await _extractFrames(
          info: info,
          fps: info.fps,
          longSide: _kMaxFrameLongSide,
          outputDir: spanDir,
          jpegQuality: _kDenseJpegQuality,
          startSeconds: staged ? span.startSeconds : null,
          durationSeconds: staged ? span.duration : null,
        );
        extractionMs += extractSw.elapsedMilliseconds;
        if (dense == null || _isCancelled) {
          if (_isCancelled) return;
          continue;
        }

        // Each span is analysed as its own independent, uniformly-sampled
        // timeline. That is what keeps the frame-counted thresholds in
        // ShotDetector and MakeDetector meaning exactly what they mean today —
        // within a span the cadence is the native frame rate, unchanged.
        final segment = <FrameData>[];
        // The shooter lock is per-span: spans can be minutes apart, so carrying
        // a stale bbox across them would crop pose from wherever the player
        // used to be standing.
        _shooterBbox = null;
        await for (final frame in _analyzePass(
          frames: [
            for (int j = 0; j < dense.paths.length; j++)
              (
                path: dense.paths[j],
                timestamp: span.startSeconds + j / info.fps,
              ),
          ],
          scaleX: dense.scaleX,
          scaleY: dense.scaleY,
          runPose: true,
        )) {
          segment.add(frame);
          yield frame;
        }
        if (segment.isNotEmpty) _denseSegments.add(segment);

        // Reclaim the span's frames now rather than holding every extracted
        // JPEG for the whole run.
        try {
          spanDir.deleteSync(recursive: true);
        } catch (_) {}
      }

      // Any coarse tail after the last dense span.
      while (coarseCursor < coarseFrames.length) {
        final f = coarseFrames[coarseCursor++];
        totalDetections += f.detections.length;
        yield f;
      }

      if (framesProcessed == 0) {
        debugPrint('❌ No frames could be extracted for analysis');
        _showErrorDialog(
          'Frame Extraction Failed',
          'No frames could be extracted from this video.',
        );
      }

      analysisStopwatch.stop();
      final elapsedMs = analysisStopwatch.elapsedMilliseconds;
      final fps = framesProcessed > 0 && elapsedMs > 0
          ? framesProcessed * 1000.0 / elapsedMs
          : 0.0;
      debugPrint('\n🏁 Analysis complete:');
      debugPrint('  Frames processed: $framesProcessed');
      debugPrint('  Total detections: $totalDetections');
      debugPrint(
        '  Average detections per frame: ${totalDetections / framesProcessed.clamp(1, double.infinity)}',
      );
      final totalMs = totalStopwatch.elapsedMilliseconds;
      final analysedSeconds = denseRanges.fold<double>(
        0,
        (sum, s) => sum + s.duration,
      );
      debugPrint(
        '  ⚡ Analysis speed: ${fps.toStringAsFixed(1)} fps '
        '(${elapsedMs}ms for $framesProcessed frames, '
        '${(elapsedMs / framesProcessed.clamp(1, double.infinity)).toStringAsFixed(1)}ms/frame)',
      );
      debugPrint(
        '  ⏱️ End-to-end: ${totalMs}ms '
        '($extractionMs ms extraction + ${elapsedMs}ms analysis)',
      );
      if (staged) {
        debugPrint(
          '  🗺️ Staged: densely analysed ${analysedSeconds.toStringAsFixed(1)}s '
          'of ${info.durationSeconds.toStringAsFixed(1)}s '
          '(${(100 * analysedSeconds / info.durationSeconds).toStringAsFixed(0)}%)',
        );
      }
    } finally {
      // Clean up temp frames directory
      try {
        _framesDir?.deleteSync(recursive: true);
        _framesDir = null;
      } catch (e) {
        debugPrint('⚠️ Failed to clean up temp frames: $e');
      }
    }
  }

  /// One detection pass over an already-extracted set of [frames], each carrying
  /// its on-disk path and its absolute timestamp in video time.
  ///
  /// [scaleX]/[scaleY] map this pass's extracted pixels back to native video
  /// pixels, so every detection and landmark this yields is in native
  /// coordinates regardless of what resolution the pass ran at.
  ///
  /// When [runPose] is false the ML Kit crop and pose work is skipped entirely.
  /// That is the whole economy of the coarse planning pass: it only needs boxes
  /// to decide *where* to look properly, and pose is by far the most expensive
  /// thing done per frame.
  Stream<FrameData> _analyzePass({
    required List<({String path, double timestamp})> frames,
    required double scaleX,
    required double scaleY,
    required bool runPose,
    String progressLabel = 'Analyzing',
  }) async* {
    _progressLabel = progressLabel;
    // Consumed by the box scaling below and by _shiftPoseResult. Passes run
    // strictly one after another, so setting them per pass is safe.
    _analysisScaleX = scaleX;
    _analysisScaleY = scaleY;

    // Reading a frame off disk and running YOLO over it are both work the Dart
    // isolate merely waits on. Kicking off frame N+1's read + inference *before*
    // doing frame N's crop / pose work lets native inference overlap the ML Kit
    // and JPEG encode instead of strictly alternating with them. Everything
    // order-dependent — `_selectShooterBbox`'s lock, and every consumer
    // downstream — still runs in strict frame order; only the waiting overlaps.
    Future<({Uint8List bytes, Map<String, dynamic> results})?> predictFrame(
      int i,
    ) async {
      try {
        final bytes = await File(frames[i].path).readAsBytes();
        final results = await yoloModel!.predict(
          bytes,
          confidenceThreshold: 0.25,
        );
        return (bytes: bytes, results: results);
      } catch (e) {
        // Swallowed here so a failed prefetch can never surface as an unhandled
        // async error after the loop has moved on (or been cancelled).
        debugPrint('❌ Frame $i inference failed: $e');
        return null;
      }
    }

    final frameCount = frames.length;
    var pending = frameCount > 0 ? predictFrame(0) : null;

    for (int idx = 0; idx < frameCount; idx += 1) {
      // Check if cancelled during analysis
      if (_isCancelled) {
        debugPrint('❌ Analysis cancelled during YOLO processing');
        return;
      }

      final prefetched = await pending;
      // Queue the next frame now so its inference runs during this frame's pose
      // work rather than after it.
      pending = idx + 1 < frameCount ? predictFrame(idx + 1) : null;
      if (prefetched == null) continue;

      try {
        final frameNumber = idx;
        final preciseTimestampMs = frames[idx].timestamp * 1000;

        if (_kVerboseFrameLogs) {
          debugPrint(
            '\n🎯 Processing frame #$frameNumber at ${preciseTimestampMs}ms...',
          );
        }

        final frameBytes = prefetched.bytes;
        final results = prefetched.results;

        // Extract ball position + all person boxes from YOLO results
        Offset? ballPosition;
        final personBoxes = <Rect>[];
        if (results.containsKey('boxes') && results['boxes'] is List) {
          final boxes = results['boxes'] as List;
          for (var box in boxes) {
            if (box is Map) {
              final className =
                  box['class_id']?.toString() ?? box['class']?.toString() ?? '';
              final x1 = (box['x1'] ?? 0).toDouble();
              final y1 = (box['y1'] ?? 0).toDouble();
              final x2 = (box['x2'] ?? 0).toDouble();
              final y2 = (box['y2'] ?? 0).toDouble();
              final lower = className.toLowerCase();
              if (lower.contains('ball')) {
                ballPosition ??= Offset((x1 + x2) / 2, (y1 + y2) / 2);
              } else if (lower.contains('person')) {
                personBoxes.add(Rect.fromLTRB(x1, y1, x2, y2));
              }
            }
          }
        }

        // Pick the shooter box for this frame — lock on first ball-holding
        // frame, then track by IoU so we stay on the same player.
        final Rect? shooterBbox =
            runPose ? _selectShooterBbox(personBoxes, ballPosition) : null;

        // Run MLKit pose on a padded crop around the shooter — full frames
        // downscale the player too small for the model to resolve keypoints.
        // Landmarks come back in crop-local space; _shiftPoseResult shifts by
        // the crop origin and scales back to native coordinates.
        ShootingPoseResult? poseResult;
        if (shooterBbox != null && poseDetector != null) {
          final crop = await _cropAroundBbox(frameBytes, shooterBbox);
          if (crop != null) {
            final inputImage = InputImage.fromFilePath(crop.path);
            poseResult = _shiftPoseResult(
              await poseDetector!.detectShootingPose(inputImage),
              crop.origin,
            );
            // Not deleted: the crop always lands on the same scratch path and is
            // overwritten next frame, so unlinking it here was a syscall per
            // frame to delete a file we immediately recreate. The whole frames
            // directory is removed when analysis finishes.
          }
        }

        if (_kVerboseFrameLogs) {
          debugPrint(
            '🏃 Pose detection: shooterLocked=${_shooterBbox != null}, '
            'isShootingMotion=${poseResult?.isShootingMotion ?? false}, '
            'confidence=${poseResult?.shootingConfidence.toStringAsFixed(2) ?? "0.00"}',
          );
        }

        // Parse detections from YOLO results
        final frameDetections = <Detection>[];
        int detectionsInFrame = 0;

        try {
          if (results.containsKey('boxes') && results['boxes'] is List) {
            final boxes = results['boxes'] as List;
            if (_kVerboseFrameLogs) {
              debugPrint('📦 Found ${boxes.length} boxes in results');
            }

            for (var box in boxes) {
              if (box is Map) {
                // YOLO coords are in extracted-frame pixels; scale back to
                // native so all downstream heuristics and the overlay match.
                final x1 = (box['x1'] ?? 0).toDouble() * _analysisScaleX;
                final y1 = (box['y1'] ?? 0).toDouble() * _analysisScaleY;
                final x2 = (box['x2'] ?? 0).toDouble() * _analysisScaleX;
                final y2 = (box['y2'] ?? 0).toDouble() * _analysisScaleY;
                final confidence = (box['confidence'] ?? 0).toDouble();
                final className =
                    box['class_id']?.toString() ??
                    box['class']?.toString() ??
                    'unknown';

                if (confidence > 0.3) {
                  final detection = Detection(
                    trackId: detectionsInFrame,
                    bbox: BoundingBox(x1: x1, y1: y1, x2: x2, y2: y2),
                    confidence: confidence,
                    timestamp: preciseTimestampMs / 1000.0,
                    label: className,
                  );
                  frameDetections.add(detection);
                  detectionsInFrame++;

                  if (_kVerboseFrameLogs) {
                    debugPrint(
                      '✅ Detection: $className (${(confidence * 100).toStringAsFixed(1)}%) at ($x1, $y1, $x2, $y2)',
                    );
                  }
                }
              }
            }
          }
        } catch (e) {
          debugPrint('❌ Error parsing results: $e');
        }

        totalDetections += detectionsInFrame;
        framesProcessed++;
        _maybeRepaintProgress();

        if (_kVerboseFrameLogs) {
          debugPrint(
            '📊 Frame #$frameNumber summary: $detectionsInFrame detections (Total: $totalDetections)',
          );
        }

        // The model has a dedicated "shoot" class — a direct, essentially-free
        // shooting signal (it comes out of the same YOLO pass). Fuse it with
        // ML Kit pose so shot segmentation still fires when the skeleton is
        // unclear. This can only ever ADD shooting frames, never remove them.
        double shootConfidence = 0.0;
        for (final d in frameDetections) {
          if (d.isShoot && d.confidence > shootConfidence) {
            shootConfidence = d.confidence;
          }
        }
        final poseShooting = poseResult?.isShootingMotion ?? false;
        final poseConfidence = poseResult?.shootingConfidence ?? 0.0;
        final isShooting = poseShooting || shootConfidence >= 0.45;
        final shootingConfidence =
            poseConfidence > shootConfidence ? poseConfidence : shootConfidence;

        yield FrameData(
          frameNumber: frameNumber,
          timestamp: preciseTimestampMs / 1000.0,
          detections: frameDetections,
          isShootingMotion: isShooting,
          shootingConfidence: shootingConfidence,
          poses: poseResult?.poses, // Store pose data for visualization
        );
      } catch (e) {
        debugPrint('❌ Error processing frame at ${e}ms: $e');
      }
    }
  }

  /// Pre-analysis card for choosing which hoop each part of the video is shot
  /// at. Analysis can only score one hoop at a time; this is where the user
  /// says which, instead of the app guessing from the frame's middle.
  Widget _buildRimPlanCard() {
    final scheme = Theme.of(context).colorScheme;
    final chosen = _rimPlan.isNotEmpty;
    final sections = _rimPlan.length;

    return Container(
      padding: const EdgeInsets.all(12),
      margin: const EdgeInsets.only(bottom: 12),
      decoration: BoxDecoration(
        color: Colors.orange.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: Colors.orange.withValues(alpha: 0.3)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Icon(Icons.gps_fixed, color: Colors.orange, size: 20),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  chosen
                      ? 'Rim: $sections section${sections == 1 ? '' : 's'}'
                      : 'Rim: auto (centered hoop)',
                  style: const TextStyle(
                    fontWeight: FontWeight.bold,
                    fontSize: 14,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  chosen
                      ? 'Each section is scored against the hoop you picked '
                          'for it.'
                      : 'Only the hoop nearest the middle of the frame is '
                          'scored. Pick it yourself if other hoops are in '
                          'view, or if you moved baskets mid-video.',
                  style: TextStyle(
                    fontSize: 12,
                    color: scheme.onSurface.withValues(alpha: 0.7),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          TextButton(
            onPressed: widget.videoPath == null ? null : _openRimSetup,
            child: Text(chosen ? 'Edit' : 'Choose'),
          ),
        ],
      ),
    );
  }

  Future<void> _openRimSetup() async {
    final path = widget.videoPath;
    if (path == null) return;
    final plan = await Navigator.of(context).push<RimPlan>(
      MaterialPageRoute(
        builder: (_) => RimSetupPage(
          videoPath: path,
          initialPlan: _rimPlan.isEmpty ? null : _rimPlan,
        ),
      ),
    );
    if (plan != null && mounted) {
      setState(() => _rimPlan = plan);
    }
  }

  /// Repaint the analysis progress UI, at most once per
  /// [_kProgressPaintInterval].
  void _maybeRepaintProgress() {
    if (!mounted) return;
    final now = DateTime.now();
    if (_lastProgressPaint != null &&
        now.difference(_lastProgressPaint!) < _kProgressPaintInterval) {
      return;
    }
    _lastProgressPaint = now;
    setState(() {
      analysisStatus = '$_progressLabel... $framesProcessed/$totalFramesToProcess';
    });
  }

  Widget _buildVideoPlayerWithOverlay() {
    // Determine which frames to show in overlay
    List<FrameData> overlayFrames = [];
    Shot? currentShot;

    if (clip.shots.isNotEmpty &&
        currentShotIndex >= 0 &&
        currentShotIndex < clip.shots.length) {
      // Show only current shot's trajectory
      currentShot = clip.shots[currentShotIndex];
      overlayFrames = currentShot.frames;
    } else if (clip.frames.isNotEmpty) {
      // Fallback to all frames if no shots segmented
      overlayFrames = clip.frames;
    }

    return CleanVideoPlayer(
      key: _videoPlayerKey,
      videoPath: widget.videoPath!,
      onPositionChanged: (position) {
        if (!mounted) return;

        // Schedule the setState call for the next frame to avoid calling during build
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) {
            setState(() {
              _currentVideoPosition = position;
            });

            // Auto-advance to next shot when current shot ends
            _checkShotAutoAdvance(position);
          }
        });
      },
      overlay: overlayFrames.isNotEmpty
          ? TrajectoryOverlay(
              frames: overlayFrames,
              currentVideoPosition: _currentVideoPosition,
              videoSize:
                  _videoPlayerKey.currentState?.videoSize ??
                  const Size(1920, 1080),
              showPoseSkeleton: showPoseSkeleton,
              // Draw against the hoop chosen for whatever moment is on screen,
              // so the overlay always shows the rim the shot was scored at.
              rimAnchor: _rimPlan.anchorAt(
                _currentVideoPosition.inMilliseconds / 1000.0,
              ),
            )
          : null,
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        title: const Text("Shot Analysis"),
        elevation: 0,
        actions: [
          // Pose skeleton toggle (only show after analysis with pose data)
          if (clip.frames.isNotEmpty && clip.frames.any((f) => f.poses != null))
            IconButton(
              icon: Icon(
                showPoseSkeleton
                    ? Icons.accessibility
                    : Icons.accessibility_outlined,
                color: showPoseSkeleton ? Colors.green : Colors.white,
              ),
              onPressed: () {
                setState(() {
                  showPoseSkeleton = !showPoseSkeleton;
                });
              },
              tooltip: showPoseSkeleton
                  ? 'Hide Pose Skeleton'
                  : 'Show Pose Skeleton',
            ),
        ],
      ),
      body: Stack(
        children: [
          Column(
            children: [
              // Video player — fixed height so it's always clearly visible
              // and never gets crushed by the controls below.
              SizedBox(
                width: double.infinity,
                height: (MediaQuery.of(context).size.height * 0.42)
                    .clamp(220.0, 480.0),
                child: ColoredBox(
                  color: Colors.black,
                  child: _buildVideoPlayerWithOverlay(),
                ),
              ),

              // Control panel — scrolls so it never overflows the screen.
              Expanded(
                child: SingleChildScrollView(
                  child: Container(
                    padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  color: Theme.of(context).colorScheme.surface,
                  borderRadius: const BorderRadius.only(
                    topLeft: Radius.circular(20),
                    topRight: Radius.circular(20),
                  ),
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    // Camera-rig reminder (only before analysis). Analysis is
                    // tuned to the rig selected in Settings, so show which one
                    // is active and how to set it up.
                    if (!isAnalyzing && clip.frames.isEmpty) ...[
                      ValueListenableBuilder<RecordingMode>(
                        valueListenable: recordingModeNotifier,
                        builder: (context, mode, _) => Container(
                          padding: const EdgeInsets.all(12),
                          margin: const EdgeInsets.only(bottom: 12),
                          decoration: BoxDecoration(
                            color: Colors.blue.withValues(alpha: 0.1),
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(
                              color: Colors.blue.withValues(alpha: 0.3),
                            ),
                          ),
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              const Icon(Icons.videocam_outlined,
                                  color: Colors.blue, size: 20),
                              const SizedBox(width: 10),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      'Analyzing for: ${mode.label}',
                                      style: const TextStyle(
                                        fontWeight: FontWeight.bold,
                                        fontSize: 14,
                                      ),
                                    ),
                                    const SizedBox(height: 4),
                                    Text(
                                      mode.setupTip,
                                      style: TextStyle(
                                        fontSize: 12,
                                        color: Theme.of(context)
                                            .colorScheme
                                            .onSurface
                                            .withValues(alpha: 0.7),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                      // Which hoop to score, per section of the video. Left
                      // alone, analysis falls back to the hoop nearest the
                      // middle of the frame, exactly as before.
                      _buildRimPlanCard(),
                    ],

                    // Analysis button
                    if (!isAnalyzing && clip.frames.isEmpty)
                      SizedBox(
                        width: double.infinity,
                        child: ElevatedButton.icon(
                          onPressed: () async {
                            setState(() {
                              isAnalyzing = true;
                              _isCancelled = false; // Reset cancellation flag
                              clip.frames.clear();
                              clip.shots.clear();
                              totalDetections = 0;
                              shootingFramesDetected = 0;
                              framesProcessed = 0;
                              currentShotIndex = 0;
                              _shooterBbox = null; // Re-lock shooter each run
                              _lastProgressPaint = null;
                            });

                            final subscription = analyzeVideoFrames().listen(
                              (frameData) {
                                if (!mounted) return;
                                // Collect every frame unconditionally. The
                                // repaint is throttled inside the analysis pass
                                // (_maybeRepaintProgress) — never the data.
                                clip.frames.add(frameData);
                                // totalDetections and framesProcessed already
                                // incremented in the analysis pass.
                                if (frameData.isShootingMotion) {
                                  shootingFramesDetected++;
                                }
                              },
                              onDone: () {
                                if (mounted) {
                                  setState(() {
                                    isAnalyzing = false;
                                  });
                                  _segmentShots();
                                  _showAnalysisCompleteSnackbar();
                                }
                              },
                              onError: (error) {
                                debugPrint('❌ Analysis error: $error');
                                if (mounted) {
                                  setState(() {
                                    isAnalyzing = false;
                                  });
                                }
                              },
                            );
                            analysisSubscription = subscription;
                          },
                          icon: const Icon(Icons.analytics),
                          label: const Text("Analyze Shot"),
                          style: ElevatedButton.styleFrom(
                            backgroundColor: const Color(0xFF1565C0),
                            foregroundColor: Colors.white,
                            padding: const EdgeInsets.symmetric(vertical: 16),
                            textStyle: const TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ),
                      ),

                    // Analysis in progress
                    if (isAnalyzing) ...[
                      Container(
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: Colors.blue.withValues(alpha: 0.1),
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(
                            color: Colors.blue.withValues(alpha: 0.3),
                          ),
                        ),
                        child: Column(
                          children: [
                            Row(
                              children: [
                                const SizedBox(
                                  width: 20,
                                  height: 20,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                  ),
                                ),
                                const SizedBox(width: 12),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        'Analyzing frames...',
                                        style: TextStyle(
                                          fontWeight: FontWeight.bold,
                                          color: Theme.of(
                                            context,
                                          ).colorScheme.onSurface,
                                        ),
                                      ),
                                      Text(
                                        '$framesProcessed frames • $totalDetections detections',
                                        style: TextStyle(
                                          fontSize: 12,
                                          color: Theme.of(context)
                                              .colorScheme
                                              .onSurface
                                              .withValues(alpha: 0.6),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                TextButton(
                                  onPressed: () {
                                    _isCancelled = true;
                                    analysisSubscription?.cancel();
                                    setState(() {
                                      isAnalyzing = false;
                                    });
                                  },
                                  child: const Text("Stop"),
                                ),
                              ],
                            ),
                            const SizedBox(height: 8),
                            // Pose detection indicator
                            Row(
                              children: [
                                Icon(
                                  Icons.accessibility_new,
                                  size: 16,
                                  color: shootingFramesDetected > 0
                                      ? Colors.green
                                      : Colors.grey,
                                ),
                                const SizedBox(width: 8),
                                Text(
                                  shootingFramesDetected > 0
                                      ? 'Pose detection: $shootingFramesDetected shooting frames detected 🏀'
                                      : 'Pose detection: active (no shooting motion yet)',
                                  style: TextStyle(
                                    fontSize: 11,
                                    color: shootingFramesDetected > 0
                                        ? Colors.green[700]
                                        : Colors.grey[600],
                                    fontWeight: shootingFramesDetected > 0
                                        ? FontWeight.bold
                                        : FontWeight.normal,
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ],

                    // Analysis complete - show results
                    if (!isAnalyzing && clip.frames.isNotEmpty) ...[
                      // Multi-shot navigation and prediction
                      if (clip.shots.isNotEmpty) ...[
                        _SessionSummary(shots: clip.shots),
                        const SizedBox(height: 12),
                        // Shot selector with navigation
                        Container(
                          padding: const EdgeInsets.all(12),
                          margin: const EdgeInsets.only(bottom: 12),
                          decoration: BoxDecoration(
                            color: Theme.of(context)
                                .colorScheme
                                .surfaceContainerHighest,
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(
                              color:
                                  Theme.of(context).colorScheme.outlineVariant,
                              width: 1,
                            ),
                          ),
                          child: Column(
                            children: [
                              Row(
                                mainAxisAlignment:
                                    MainAxisAlignment.spaceBetween,
                                children: [
                                  IconButton(
                                    onPressed: currentShotIndex > 0
                                        ? () {
                                            setState(() {
                                              currentShotIndex--;
                                              // Seek to shot start
                                              _videoPlayerKey.currentState?.seekTo(
                                                Duration(
                                                  milliseconds:
                                                      (clip
                                                                  .shots[currentShotIndex]
                                                                  .startTime *
                                                              1000)
                                                          .round(),
                                                ),
                                              );
                                            });
                                          }
                                        : null,
                                    icon: const Icon(Icons.arrow_back),
                                    color: const Color(0xFF1565C0),
                                    iconSize: 28,
                                  ),
                                  Expanded(
                                    child: Column(
                                      children: [
                                        Row(
                                          mainAxisAlignment:
                                              MainAxisAlignment.center,
                                          children: [
                                            Text(
                                              'Shot ${currentShotIndex + 1} of ${clip.shots.length}',
                                              style: const TextStyle(
                                                fontSize: 16,
                                                fontWeight: FontWeight.bold,
                                              ),
                                            ),
                                            const SizedBox(width: 8),
                                            // Delete button
                                            IconButton(
                                              icon: const Icon(
                                                Icons.delete_outline,
                                                size: 20,
                                              ),
                                              color: Colors.red,
                                              padding: EdgeInsets.zero,
                                              constraints:
                                                  const BoxConstraints(),
                                              onPressed: () {
                                                _deleteCurrentShot();
                                              },
                                              tooltip: 'Delete this shot',
                                            ),
                                          ],
                                        ),
                                        Text(
                                          '${clip.shots[currentShotIndex].startTime.toStringAsFixed(1)}s - ${clip.shots[currentShotIndex].endTime.toStringAsFixed(1)}s',
                                          style: TextStyle(
                                            fontSize: 12,
                                            color: Theme.of(context)
                                                .colorScheme
                                                .onSurface
                                                .withValues(alpha: 0.6),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                  IconButton(
                                    onPressed:
                                        currentShotIndex < clip.shots.length - 1
                                        ? () {
                                            setState(() {
                                              currentShotIndex++;
                                              // Seek to shot start
                                              _videoPlayerKey.currentState?.seekTo(
                                                Duration(
                                                  milliseconds:
                                                      (clip
                                                                  .shots[currentShotIndex]
                                                                  .startTime *
                                                              1000)
                                                          .round(),
                                                ),
                                              );
                                            });
                                          }
                                        : null,
                                    icon: const Icon(Icons.arrow_forward),
                                    color: const Color(0xFF1565C0),
                                    iconSize: 28,
                                  ),
                                ],
                              ),
                              const SizedBox(height: 8),

                              // Current shot result: MAKE/MISS verdict + form
                              if (clip.shots[currentShotIndex].prediction != null)
                                _ShotResultCard(
                                  shot: clip.shots[currentShotIndex],
                                ),
                            ],
                          ),
                        ),
                      ],
                      Row(
                        children: [
                          Expanded(
                            child: ElevatedButton.icon(
                              onPressed: () {
                                setState(() {
                                  clip.frames.clear();
                                  clip.shots.clear();
                                  _denseSegments.clear();
                                  totalDetections = 0;
                                  shootingFramesDetected = 0;
                                  framesProcessed = 0;
                                  currentShotIndex = 0;
                                  _shooterBbox = null;
                                  _lastProgressPaint = null;
                                });
                              },
                              icon: const Icon(Icons.refresh),
                              label: const Text("Re-analyze"),
                              style: ElevatedButton.styleFrom(
                                backgroundColor: Colors.grey[600],
                                foregroundColor: Colors.white,
                                padding:
                                    const EdgeInsets.symmetric(vertical: 12),
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: ElevatedButton.icon(
                              onPressed: clip.shots.isEmpty
                                  ? null
                                  : _promptSaveSession,
                              icon: const Icon(Icons.save_rounded),
                              label: const Text("Save Session"),
                              style: ElevatedButton.styleFrom(
                                padding:
                                    const EdgeInsets.symmetric(vertical: 12),
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 10),
                      // Compact one-line analysis footnote.
                      Text(
                        '${clip.frames.length} frames · $totalDetections detections'
                        '${shootingFramesDetected > 0 ? " · $shootingFramesDetected shooting" : ""}',
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          fontSize: 11,
                          color: Theme.of(context)
                              .colorScheme
                              .onSurface
                              .withValues(alpha: 0.5),
                        ),
                      ),
                    ],

                    const SizedBox(height: 12),

                    // Video position and controls
                    if (clip.frames.isNotEmpty) ...[
                      // Video seek slider
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 16),
                        child: Column(
                          children: [
                            Slider(
                              value:
                                  (_sliderSeekPosition ?? _currentVideoPosition)
                                      .inMilliseconds
                                      .toDouble()
                                      .clamp(
                                        0.0,
                                        (_videoPlayerKey
                                                .currentState
                                                ?.duration
                                                .inMilliseconds ?? 0)
                                            .toDouble(),
                                      ),
                              max:
                                  (_videoPlayerKey
                                          .currentState
                                          ?.duration
                                          .inMilliseconds ?? 0)
                                      .toDouble(),
                              onChanged: (value) {
                                final newPosition = Duration(
                                  milliseconds: value.round(),
                                );

                                // Update slider position immediately for responsive UI
                                setState(() {
                                  _sliderSeekPosition = newPosition;
                                });

                                // Debounce the actual seek to avoid overwhelming video decoder
                                _sliderSeekDebouncer?.cancel();
                                _sliderSeekDebouncer = Timer(
                                  const Duration(milliseconds: 150),
                                  () {
                                    _videoPlayerKey.currentState?.seekTo(
                                      newPosition,
                                    );
                                    setState(() {
                                      _sliderSeekPosition =
                                          null; // Clear override
                                    });
                                  },
                                );
                              },
                              onChangeEnd: (value) {
                                // Immediately seek when user releases slider
                                _sliderSeekDebouncer?.cancel();
                                final newPosition = Duration(
                                  milliseconds: value.round(),
                                );
                                _videoPlayerKey.currentState?.seekTo(
                                  newPosition,
                                );
                                setState(() {
                                  _sliderSeekPosition = null;
                                });
                              },
                              activeColor: const Color(0xFF1565C0),
                              inactiveColor: Colors.grey,
                            ),
                            Row(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                Text(
                                  '${_currentVideoPosition.inSeconds}s',
                                  style: const TextStyle(
                                    color: Colors.grey,
                                    fontSize: 12,
                                  ),
                                ),
                                Text(
                                  '${(_videoPlayerKey.currentState?.duration.inSeconds ?? 0)}s',
                                  style: const TextStyle(
                                    color: Colors.grey,
                                    fontSize: 12,
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),

                      const SizedBox(height: 8),
                      Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          IconButton(
                            onPressed: () {
                              // Skip back 1 second
                              final newPosition = Duration(
                                milliseconds:
                                    (_currentVideoPosition.inMilliseconds -
                                            1000)
                                        .clamp(0, double.infinity)
                                        .round(),
                              );
                              _videoPlayerKey.currentState?.seekTo(newPosition);
                            },
                            icon: const Icon(Icons.replay_10),
                            color: const Color(0xFF1565C0),
                            iconSize: 32,
                            tooltip: 'Back 1s',
                          ),

                          IconButton(
                            onPressed: () {
                              final playerState = _videoPlayerKey.currentState;
                              //playerState?.play();
                              if (playerState != null) {
                                if (playerState.isPlaying) {
                                  playerState.pause();
                                } else {
                                  playerState.play();
                                }
                              }
                            },
                            icon:
                                _videoPlayerKey.currentState?.isPlaying == true
                                ? const Icon(Icons.pause)
                                : const Icon(Icons.play_arrow),
                            color: const Color(0xFF1565C0),
                            iconSize: 40,
                          ),
                          IconButton(
                            onPressed: () {
                              // Skip forward 1 second
                              final maxDuration =
                                  _videoPlayerKey
                                      .currentState
                                      ?.duration
                                      .inMilliseconds ??
                                  10000;
                              final newPosition = Duration(
                                milliseconds:
                                    (_currentVideoPosition.inMilliseconds +
                                            1000)
                                        .clamp(0, maxDuration.toDouble())
                                        .round(),
                              );
                              _videoPlayerKey.currentState?.seekTo(newPosition);
                            },
                            icon: const Icon(Icons.forward_10),
                            color: const Color(0xFF1565C0),
                            iconSize: 32,
                            tooltip: 'Forward 1s',
                          ),
                          IconButton(
                            onPressed: () {
                              _videoPlayerKey.currentState?.seekTo(
                                Duration.zero,
                              );
                            },
                            icon: const Icon(Icons.restart_alt),
                            color: const Color(0xFF1565C0),
                            iconSize: 32,
                            tooltip: 'Restart',
                          ),
                        ],
                      ),
                    ],
                  ],
                ),
                  ),
                ),
              ),
            ],
          ),
          // Loading overlay when analyzing
          if (isAnalyzing || isUploading)
            Container(
              color: Colors.black54,
              child: Center(
                child: Card(
                  margin: const EdgeInsets.all(32),
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        // Show linear progress bar if we have total frames
                        if (totalFramesToProcess > 0) ...[
                          SizedBox(
                            width: 200,
                            child: LinearProgressIndicator(
                              value: framesProcessed / totalFramesToProcess,
                            ),
                          ),
                          const SizedBox(height: 12),
                          Text(
                            '$framesProcessed / $totalFramesToProcess frames',
                            style: TextStyle(
                              fontSize: 14,
                              color: Theme.of(context)
                                  .colorScheme
                                  .onSurface
                                  .withValues(alpha: 0.7),
                            ),
                          ),
                        ] else
                          const CircularProgressIndicator(),
                        const SizedBox(height: 16),
                        Text(
                          analysisStatus.isNotEmpty
                              ? analysisStatus
                              : 'Extracting and analyzing frames...',
                          style: const TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.bold,
                          ),
                          textAlign: TextAlign.center,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// Result card for a single shot: MAKE/MISS verdict, accuracy %, and the
/// shooting-form feedback. Color scales red→green with accuracy.
class _ShotResultCard extends StatelessWidget {
  final Shot shot;
  const _ShotResultCard({required this.shot});

  @override
  Widget build(BuildContext context) {
    final isMake = shot.isMake;
    final tint = isMake ? Colors.green : Colors.red;

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          colors: [tint.withValues(alpha: 0.2), tint.withValues(alpha: 0.05)],
        ),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: tint, width: 3),
      ),
      child: Column(
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(
                isMake ? Icons.check_circle : Icons.cancel,
                color: tint,
                size: 26,
              ),
              const SizedBox(width: 8),
              Text(
                isMake ? 'MAKE' : 'MISS',
                style: TextStyle(
                  fontSize: 28,
                  fontWeight: FontWeight.bold,
                  letterSpacing: 1.5,
                  color: tint,
                ),
              ),
            ],
          ),
          if (shot.verdictMethod != null) ...[
            const SizedBox(height: 4),
            Text(
              'via ${shot.verdictMethod}',
              style: TextStyle(
                fontSize: 11,
                fontStyle: FontStyle.italic,
                color: tint.withValues(alpha: 0.8),
              ),
            ),
          ],
          if (shot.formScore != null) ...[
            const SizedBox(height: 10),
            const Divider(height: 1),
            const SizedBox(height: 10),
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                const Icon(Icons.sports_basketball, size: 16, color: Colors.orange),
                const SizedBox(width: 6),
                Text(
                  'Form ${shot.formScore!.toStringAsFixed(0)}/100',
                  style: const TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
            ),
            if (shot.feedback != null) ...[
              const SizedBox(height: 8),
              _FormCues(feedback: shot.feedback!),
            ],
          ],
        ],
      ),
    );
  }

}

/// Renders the ` • `-joined form feedback as a left-aligned bulleted list so
/// longer, specific coaching cues stay readable.
class _FormCues extends StatelessWidget {
  final String feedback;
  const _FormCues({required this.feedback});

  @override
  Widget build(BuildContext context) {
    final cues = feedback
        .split(' • ')
        .map((c) => c.trim())
        .where((c) => c.isNotEmpty)
        .toList();
    if (cues.isEmpty) return const SizedBox.shrink();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (final cue in cues)
          Padding(
            padding: const EdgeInsets.only(bottom: 4),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.only(top: 5, right: 6),
                  child: Container(
                    width: 4,
                    height: 4,
                    decoration: BoxDecoration(
                      color: Theme.of(context)
                          .colorScheme
                          .onSurface
                          .withValues(alpha: 0.5),
                      shape: BoxShape.circle,
                    ),
                  ),
                ),
                Expanded(
                  child: Text(
                    cue,
                    style: TextStyle(
                      fontSize: 12,
                      height: 1.3,
                      color: Theme.of(context)
                          .colorScheme
                          .onSurface
                          .withValues(alpha: 0.8),
                    ),
                  ),
                ),
              ],
            ),
          ),
      ],
    );
  }
}

class _SessionSummary extends StatelessWidget {
  final List<Shot> shots;
  const _SessionSummary({required this.shots});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final total = shots.length;
    final makes = shots
        .where((s) => s.prediction?.startsWith('MAKE') ?? false)
        .length;
    final misses = total - makes;
    final pct = total > 0 ? makes / total * 100 : 0.0;
    final pctColor = total == 0
        ? cs.onSurface.withValues(alpha: 0.4)
        : pct >= 50
            ? Colors.green
            : pct >= 30
                ? Colors.orange
                : Colors.red;

    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: cs.primaryContainer.withValues(alpha: 0.4),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceAround,
            children: [
              _SummaryStat(label: 'Shots', value: '$total'),
              _SummaryStat(label: 'Makes', value: '$makes', color: Colors.green),
              _SummaryStat(label: 'Misses', value: '$misses', color: Colors.red),
              _SummaryStat(
                label: 'Make %',
                value: '${pct.toStringAsFixed(0)}%',
                color: pctColor,
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _SummaryStat extends StatelessWidget {
  final String label;
  final String value;
  final Color? color;
  const _SummaryStat({required this.label, required this.value, this.color});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          value,
          style: theme.textTheme.titleLarge?.copyWith(
            fontWeight: FontWeight.bold,
            color: color ?? theme.colorScheme.onSurface,
          ),
        ),
        const SizedBox(height: 2),
        Text(
          label,
          style: theme.textTheme.bodySmall?.copyWith(
            color: theme.colorScheme.onSurface.withValues(alpha: 0.65),
          ),
        ),
      ],
    );
  }
}
