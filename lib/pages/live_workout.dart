import 'dart:async';

import 'package:flutter/material.dart';
import 'package:hooplab/models/clip.dart';
import 'package:hooplab/models/live_workout.dart';
import 'package:hooplab/models/recording_mode.dart';
import 'package:hooplab/pages/live_workout_summary.dart';
import 'package:hooplab/services/audio_feedback.dart';
import 'package:hooplab/services/live_workout_storage.dart';
import 'package:hooplab/services/orientation_lock.dart';
import 'package:hooplab/services/recording_mode_storage.dart';
import 'package:hooplab/utils/live_shot_tracker.dart';
import 'package:hooplab/utils/shot_type_classifier.dart';
import 'package:hooplab/utils/rim_selection.dart';
import 'package:hooplab/widgets/center_rim_reticle.dart';
import 'package:hooplab/widgets/recording_angle_guide.dart';
import 'package:ultralytics_yolo/ultralytics_yolo.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

/// Live workout: points the camera at the hoop and scores every shot in real
/// time, counting makes / misses / streak / total with optional spoken cues.
class LiveWorkoutPage extends StatefulWidget {
  const LiveWorkoutPage({super.key});

  @override
  State<LiveWorkoutPage> createState() => _LiveWorkoutPageState();
}

class _LiveWorkoutPageState extends State<LiveWorkoutPage>
    with WidgetsBindingObserver {
  final YOLOViewController _yoloController = YOLOViewController();
  // Tuned to the camera rig selected in Settings (tripod vs on-the-ground).
  final LiveShotTracker _tracker =
      LiveShotTracker.forMode(recordingModeNotifier.value);
  final AudioFeedback _audio = AudioFeedback();
  final Stopwatch _clock = Stopwatch()..start();

  // Live counters
  int _total = 0, _makes = 0, _misses = 0, _streak = 0, _bestStreak = 0;

  // Shot-by-shot record of this run, accumulated so the workout can be saved on
  // exit. Each entry carries the make/miss, the shot type, and the normalized
  // release spot for the shot map.
  final List<LiveShotRecord> _records = [];

  // True once this run has been saved, so backing out again doesn't re-prompt.
  bool _saved = false;

  // One id per run, so a background draft and the final save are the same
  // entry in storage (saving replaces by id) rather than two workouts.
  String _runId = _newRunId();
  DateTime _runStarted = DateTime.now();
  static String _newRunId() => DateTime.now().microsecondsSinceEpoch.toString();

  // True while a draft of this run sits in storage without the user having
  // chosen to keep it; Discard must then delete it.
  bool _hasDraft = false;

  // Brief center flash after each scored shot
  bool? _lastMade;
  ShotType _lastShotType = ShotType.unknown;
  String _lastMethod = '';
  Timer? _flashTimer;

  // One-time positioning hint (the single supported recording angle).
  bool _showAngleHint = true;

  // Whether the tracked rim is currently near the middle of the frame. Drives
  // the center reticle so the user can tell they've framed the hoop correctly.
  bool _rimCentered = false;

  // How close (as a fraction of the frame, measured from the centre) the rim
  // must sit to read as "centered".
  static const double _kCenteredRadius = 0.2;

  // Which lens is live. The back camera is the default (the phone is normally
  // propped facing the hoop), but shooting alone with the phone in front of you
  // needs the front one, so both are available.
  bool _frontCamera = false;

  // Frame size in the detections' pixel space. Derived from the first result
  // that carries both a pixel and a normalized box, then kept — a frame where
  // every box is degenerate must not silently drop us back to "no frame centre",
  // which would unlock the rim.
  Size? _frameSize;

  @override
  void initState() {
    super.initState();
    // Live scoring uses the same landscape framing as recording, so lock the
    // screen sideways while this view is up.
    OrientationLock.landscape();
    WakelockPlus.enable();
    WidgetsBinding.instance.addObserver(this);
    _audio.init();
    LiveFeedbackPrefs.load();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _flashTimer?.cancel();
    _audio.stop();
    WakelockPlus.disable();
    OrientationLock.restore();
    super.dispose();
  }

  // Once the app is in the background iOS may kill it without warning, so the
  // run so far is written to storage as a draft before that can happen.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused && _records.isNotEmpty && !_saved) {
      _hasDraft = true;
      LiveWorkoutStorage.save(_buildWorkout());
    }
  }

  void _onResult(List<YOLOResult> results) {
    if (!mounted) return;
    final detections = [
      for (final r in results)
        Detection(
          trackId: 0,
          bbox: BoundingBox(
            x1: r.boundingBox.left,
            y1: r.boundingBox.top,
            x2: r.boundingBox.right,
            y2: r.boundingBox.bottom,
          ),
          confidence: r.confidence,
          timestamp: 0,
          label: r.className,
        ),
    ];

    // When multiple hoops are visible, both the tracker and the reticle key off
    // the rim nearest the middle of the frame — the one the user has centred.
    final frameSize = _frameSizeOf(results) ?? _frameSize;
    _frameSize = frameSize;
    final frameCenter = frameSize == null
        ? null
        : Offset(frameSize.width / 2, frameSize.height / 2);
    _updateRimCentered(detections, frameSize, frameCenter);

    final event = _tracker.onDetections(
      detections,
      _clock.elapsedMilliseconds / 1000.0,
      frameCenter: frameCenter,
    );
    if (event == null) return;

    setState(() {
      _total = event.total;
      _makes = event.makes;
      _misses = event.misses;
      _streak = event.streak;
      if (_streak > _bestStreak) _bestStreak = _streak;
      _lastMade = event.made;
      _lastShotType = event.shotType;
      _lastMethod = event.method;
    });

    // Record the shot for saving. The release spot arrives in pixel space;
    // normalise it against the frame so the shot map is resolution-independent.
    Offset? spot;
    final raw = event.releaseSpot;
    final fs = _frameSize;
    if (raw != null && fs != null && fs.width > 0 && fs.height > 0) {
      spot = Offset(
        (raw.dx / fs.width).clamp(0.0, 1.0),
        (raw.dy / fs.height).clamp(0.0, 1.0),
      );
    }
    _records.add(LiveShotRecord(
      made: event.made,
      shotType: event.shotType,
      spot: spot,
      // Already rim-relative and in rim widths, so it needs no frame size and
      // survives whatever resolution the camera happened to deliver.
      releaseFromRim: event.releaseFromRim,
    ));
    // New shots after a save mean there's something fresh to save again.
    _saved = false;

    _flashTimer?.cancel();
    _flashTimer = Timer(const Duration(milliseconds: 1200), () {
      if (mounted) setState(() => _lastMade = null);
    });

    if (LiveFeedbackPrefs.audioOn.value) {
      final phrase = liveAnnouncement(event, LiveFeedbackPrefs.enabled.value);
      if (phrase != null) _audio.speak(phrase);
    }
  }

  /// Recover the frame's pixel size from any detection by comparing its pixel
  /// box with its normalized ([0,1]) box, so we can locate the frame's centre
  /// without knowing the camera resolution up front.
  Size? _frameSizeOf(List<YOLOResult> results) {
    for (final r in results) {
      final nb = r.normalizedBox;
      if (nb.width > 1e-4 && nb.height > 1e-4) {
        final w = r.boundingBox.width / nb.width;
        final h = r.boundingBox.height / nb.height;
        if (w.isFinite && h.isFinite && w > 0 && h > 0) {
          return Size(w, h);
        }
      }
    }
    return null;
  }

  /// Flag whether the centre-most rim sits near the middle of the frame, so the
  /// reticle can confirm the hoop is framed. Measured in normalized units so it
  /// is independent of resolution and aspect ratio.
  void _updateRimCentered(
    List<Detection> detections,
    Size? frameSize,
    Offset? frameCenter,
  ) {
    var centered = false;
    if (frameSize != null && frameCenter != null) {
      final rim = centerMostRim(detections, frameCenter);
      if (rim != null) {
        final dx = (rim.center.dx - frameCenter.dx) / frameSize.width;
        final dy = (rim.center.dy - frameCenter.dy) / frameSize.height;
        centered = (dx * dx + dy * dy) <= _kCenteredRadius * _kCenteredRadius;
      }
    }
    if (centered != _rimCentered) {
      setState(() => _rimCentered = centered);
    }
  }

  void _reset() {
    _tracker.reset();
    _records.clear();
    _saved = false;
    // Reset throws the score away, so a background draft of it goes too.
    if (_hasDraft) LiveWorkoutStorage.delete(_runId);
    _hasDraft = false;
    _runId = _newRunId();
    _runStarted = DateTime.now();
    setState(() {
      _total = 0;
      _makes = 0;
      _misses = 0;
      _streak = 0;
      _bestStreak = 0;
      _lastMade = null;
    });
  }

  /// Handle leaving the live view. With shots recorded (and not already saved),
  /// offer to save the workout before popping; otherwise just leave.
  Future<void> _handleExit() async {
    final navigator = Navigator.of(context);
    if (_records.isEmpty || _saved) {
      navigator.pop();
      return;
    }
    final action = await showModalBottomSheet<_ExitAction>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => _SaveWorkoutSheet(workout: _buildWorkout()),
    );
    if (action == null) return; // dismissed — stay on the workout
    if (action != _ExitAction.save && _hasDraft) {
      await LiveWorkoutStorage.delete(_runId);
      _hasDraft = false;
    }
    if (action == _ExitAction.save) {
      await LiveWorkoutStorage.save(_buildWorkout());
      _saved = true;
      _hasDraft = false;
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Workout saved'),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    }
    navigator.pop();
  }

  /// Snapshot the run so far as a saveable workout.
  LiveWorkout _buildWorkout() => LiveWorkout(
        id: _runId,
        createdAt: _runStarted,
        mode: recordingModeNotifier.value,
        shots: List.of(_records),
      );

  /// Flip between the rear and front lenses.
  ///
  /// The score is kept — it's the same workout — but every piece of tracking
  /// state is thrown away: the two lenses have different resolutions and fields
  /// of view, so the locked rim, the ball track and any attempt in flight are
  /// all meaningless the moment the feed changes, and carrying them over would
  /// register the switch itself as a shot.
  Future<void> _switchCamera() async {
    await _yoloController.switchCamera();
    _tracker.resetTracking();
    if (!mounted) return;
    setState(() {
      _frontCamera = !_frontCamera;
      _frameSize = null;
      _rimCentered = false;
    });
  }

  void _openFeedbackSettings() {
    showModalBottomSheet(
      context: context,
      showDragHandle: true,
      builder: (_) => const _FeedbackSettingsSheet(),
    );
  }

  @override
  Widget build(BuildContext context) {
    final makePct = _total > 0 ? (_makes / _total * 100) : 0.0;

    return PopScope(
      // Intercept the system back gesture so an unsaved workout can offer to
      // save before the view is torn down.
      canPop: _records.isEmpty || _saved,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        _handleExit();
      },
      child: Scaffold(
        backgroundColor: Colors.black,
        body: Stack(
          fit: StackFit.expand,
          children: [
          // Live camera + on-device detection.
          YOLOView(
            modelPath: 'best_float16',
            task: YOLOTask.detect,
            controller: _yoloController,
            onResult: _onResult,
          ),

          // Center framing target: only the rim closest to the middle is
          // tracked, so this guides the user to put their hoop there. Turns
          // green once a rim is centred.
          CenterRimReticle(active: _rimCentered),

          // Center make/miss flash.
          if (_lastMade != null)
            Center(
              child: AnimatedOpacity(
                opacity: 1,
                duration: const Duration(milliseconds: 120),
                child: Container(
                  padding: const EdgeInsets.symmetric(
                      horizontal: 36, vertical: 20),
                  decoration: BoxDecoration(
                    color: (_lastMade! ? Colors.green : Colors.red)
                        .withValues(alpha: 0.85),
                    borderRadius: BorderRadius.circular(20),
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        _lastMade! ? 'MAKE' : 'MISS',
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 44,
                          fontWeight: FontWeight.w900,
                          letterSpacing: 2,
                        ),
                      ),
                      if (_lastShotType != ShotType.unknown)
                        Text(
                          _lastShotType.label,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 18,
                            fontWeight: FontWeight.w600,
                            letterSpacing: 1,
                          ),
                        ),
                      // Which rule decided it. On a wrong call this is the whole
                      // diagnosis — it says which test to go and tighten.
                      if (_lastMethod.isNotEmpty)
                        Text(
                          _lastMethod,
                          style: TextStyle(
                            color: Colors.white.withValues(alpha: 0.8),
                            fontSize: 13,
                            fontWeight: FontWeight.w500,
                            letterSpacing: 0.5,
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),

          // Top bar. Aligned to the top like every other overlay here: the
          // Stack sizes an unaligned child to fill, which stretched this Row to
          // the full height and left the controls and title floating in the
          // vertical middle of the camera feed.
          Align(
            alignment: Alignment.topCenter,
            child: SafeArea(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8),
                child: Row(
                  children: [
                    IconButton(
                      icon: const Icon(Icons.arrow_back, color: Colors.white),
                      onPressed: _handleExit,
                    ),
                    const Spacer(),
                    const Text(
                      'Live Workout',
                      style: TextStyle(
                        color: Colors.white,
                        fontWeight: FontWeight.w700,
                        fontSize: 18,
                      ),
                    ),
                    const Spacer(),
                    IconButton(
                      icon: Icon(
                        _frontCamera
                            ? Icons.camera_front
                            : Icons.camera_rear,
                        color: Colors.white,
                      ),
                      onPressed: _switchCamera,
                      tooltip: _frontCamera
                          ? 'Switch to rear camera'
                          : 'Switch to front camera',
                    ),
                    ValueListenableBuilder<bool>(
                      valueListenable: LiveFeedbackPrefs.audioOn,
                      builder: (_, on, __) => IconButton(
                        icon: Icon(
                          on ? Icons.volume_up : Icons.volume_off,
                          color: Colors.white,
                        ),
                        onPressed: () => LiveFeedbackPrefs.setAudioOn(!on),
                        tooltip: on ? 'Mute audio' : 'Unmute audio',
                      ),
                    ),
                    IconButton(
                      icon: const Icon(Icons.tune, color: Colors.white),
                      onPressed: _openFeedbackSettings,
                      tooltip: 'Audio feedback options',
                    ),
                  ],
                ),
              ),
            ),
          ),

          // Positioning hint: the single supported recording angle. Dismissible
          // so it never permanently covers the live view.
          if (_showAngleHint)
            Align(
              alignment: Alignment.topCenter,
              child: SafeArea(
                child: Container(
                  margin: const EdgeInsets.fromLTRB(16, 56, 16, 0),
                  padding: const EdgeInsets.fromLTRB(14, 8, 8, 14),
                  decoration: BoxDecoration(
                    color: Colors.black.withValues(alpha: 0.6),
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(color: Colors.white24),
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Row(
                        children: [
                          const Expanded(
                            child: Text(
                              'Stand at the half-court / sideline corner',
                              style: TextStyle(
                                color: Colors.white,
                                fontWeight: FontWeight.w700,
                                fontSize: 14,
                              ),
                            ),
                          ),
                          IconButton(
                            icon: const Icon(Icons.close,
                                color: Colors.white70, size: 20),
                            onPressed: () =>
                                setState(() => _showAngleHint = false),
                            tooltip: 'Dismiss',
                          ),
                        ],
                      ),
                      const SizedBox(
                        width: 180,
                        child: RecordingAngleGuide(
                          onDark: true,
                          showCaption: false,
                        ),
                      ),
                      const SizedBox(height: 8),
                      const Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(Icons.center_focus_strong,
                              color: Colors.orangeAccent, size: 15),
                          SizedBox(width: 6),
                          Flexible(
                            child: Text(
                              'Aim so the rim sits in the center box — only the '
                              'centered hoop is tracked',
                              style: TextStyle(
                                color: Colors.white70,
                                fontSize: 11,
                                fontWeight: FontWeight.w600,
                                height: 1.3,
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      const Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(Icons.screen_rotation,
                              color: Colors.orangeAccent, size: 15),
                          SizedBox(width: 6),
                          Text(
                            'Hold your phone sideways (landscape)',
                            style: TextStyle(
                              color: Colors.white70,
                              fontSize: 11,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      ValueListenableBuilder<RecordingMode>(
                        valueListenable: recordingModeNotifier,
                        builder: (_, mode, __) => Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Icon(Icons.videocam_outlined,
                                color: Colors.orangeAccent, size: 16),
                            const SizedBox(width: 6),
                            Flexible(
                              child: Text(
                                '${mode.shortLabel} mode · ${mode.setupTip}',
                                style: const TextStyle(
                                  color: Colors.white70,
                                  fontSize: 11,
                                  height: 1.3,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),

          // Bottom stat panel.
          Align(
            alignment: Alignment.bottomCenter,
            child: SafeArea(
              child: Container(
                margin: const EdgeInsets.all(16),
                padding: const EdgeInsets.symmetric(
                    horizontal: 16, vertical: 18),
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: 0.55),
                  borderRadius: BorderRadius.circular(20),
                  border: Border.all(color: Colors.white24),
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceAround,
                      children: [
                        _Stat(label: 'Makes', value: '$_makes', color: Colors.green),
                        _Stat(label: 'Misses', value: '$_misses', color: Colors.red),
                        _Stat(
                          label: 'Streak',
                          value: '$_streak',
                          color: Colors.orange,
                        ),
                        _Stat(label: 'Total', value: '$_total'),
                      ],
                    ),
                    const SizedBox(height: 12),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Text(
                          '${makePct.toStringAsFixed(0)}%  ·  best streak $_bestStreak',
                          style: const TextStyle(
                            color: Colors.white70,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(width: 16),
                        TextButton.icon(
                          onPressed: _reset,
                          icon: const Icon(Icons.refresh, color: Colors.white),
                          label: const Text('Reset',
                              style: TextStyle(color: Colors.white)),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
          ],
        ),
      ),
    );
  }
}

class _Stat extends StatelessWidget {
  final String label;
  final String value;
  final Color? color;
  const _Stat({required this.label, required this.value, this.color});

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          value,
          style: TextStyle(
            color: color ?? Colors.white,
            fontSize: 30,
            fontWeight: FontWeight.w800,
          ),
        ),
        Text(
          label,
          style: const TextStyle(color: Colors.white60, fontSize: 12),
        ),
      ],
    );
  }
}

/// What the user chose on the save-on-exit sheet. A `null` result (the sheet was
/// dismissed) means neither — stay on the workout.
enum _ExitAction { save, discard }

/// Bottom sheet shown when leaving a live workout with unsaved shots: a preview
/// of the workout's stats and shot map, with Save / Discard.
class _SaveWorkoutSheet extends StatelessWidget {
  final LiveWorkout workout;

  const _SaveWorkoutSheet({required this.workout});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    // Reachable only from the landscape live-workout view, so cap the height and
    // scroll — the stats + court map are taller than the short landscape sheet.
    return SafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.of(context).size.height * 0.92,
        ),
        child: SingleChildScrollView(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Save this workout?',
                  style: theme.textTheme.titleLarge
                      ?.copyWith(fontWeight: FontWeight.bold),
                ),
                const SizedBox(height: 4),
                Text(
                  '${workout.total} shot${workout.total == 1 ? '' : 's'} · '
                  '${workout.makes} made',
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: theme.colorScheme.onSurface.withValues(alpha: 0.6),
                  ),
                ),
                const SizedBox(height: 16),
                LiveWorkoutSummaryView(workout: workout),
                const SizedBox(height: 20),
                Row(
                  children: [
                    Expanded(
                      child: OutlinedButton(
                        onPressed: () =>
                            Navigator.pop(context, _ExitAction.discard),
                        child: const Text('Discard'),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: ElevatedButton.icon(
                        onPressed: () =>
                            Navigator.pop(context, _ExitAction.save),
                        icon: const Icon(Icons.save_rounded),
                        label: const Text('Save'),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _FeedbackSettingsSheet extends StatelessWidget {
  const _FeedbackSettingsSheet();

  @override
  Widget build(BuildContext context) {
    // Reachable only from the landscape live-workout view, where a modal sheet
    // is capped at 9/16 of the (short) height — scroll so the switches never
    // overflow.
    return SafeArea(
      child: SingleChildScrollView(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Spoken feedback',
                style: Theme.of(context)
                    .textTheme
                    .titleMedium
                    ?.copyWith(fontWeight: FontWeight.bold),
              ),
              const SizedBox(height: 4),
              Text(
                'Choose what gets called out after each shot.',
                style: Theme.of(context).textTheme.bodySmall,
              ),
              const SizedBox(height: 8),
              ValueListenableBuilder<Set<LiveFeedbackType>>(
                valueListenable: LiveFeedbackPrefs.enabled,
                builder: (_, enabled, __) => Column(
                  children: [
                    for (final type in LiveFeedbackType.values)
                      SwitchListTile(
                        title: Text(type.label),
                        value: enabled.contains(type),
                        onChanged: (v) => LiveFeedbackPrefs.toggle(type, v),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
