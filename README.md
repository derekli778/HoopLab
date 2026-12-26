# HoopLab

On-device basketball shot analysis. Record or import a video and HoopLab
automatically detects each shot, tracks the ball through its arc, decides
**MAKE** or **MISS**, and scores your shooting form — all on the phone, with
no server or network required.

## How it works

Everything runs locally on the device:

1. **Trim** the clip (gallery imports pass through a trimmer first).
2. **Extract frames** with FFmpeg at the video's native frame rate.
3. **Detect** the ball, rim, players, and shot events on every frame with an
   on-device YOLO model (`assets/best_float16.tflite`).
4. **Detect shooting motion** by fusing two signals: Google ML Kit pose
   detection on the shooter and the model's own `shoot` class.
5. **Segment shots**, pick the target hoop, and score each shot from the
   `made` label / rim-crossing geometry plus a shooting-form evaluation.
6. **Review**: a trajectory overlay is drawn over playback, and sessions can be
   saved to a local history with make/miss stats.

See [`docs/hooplab_overview.md`](docs/hooplab_overview.md) for the full
pipeline and algorithm details. (`docs/hooplab_technical_overview.md` describes
an earlier version.)

## Running it

No backend, no configuration. You need Flutter (stable, Dart ^3.9) and, for
iOS, Xcode with CocoaPods; the app targets iOS 15.6+. From the project root:

```bash
flutter pub get
flutter run            # pick your phone when asked
```

On iPhone, set your own signing team once in Xcode
(`ios/Runner.xcworkspace` → Runner → Signing & Capabilities) and turn on
Developer Mode on the phone. ML features need a real device; the simulator
can't run the camera or the detection model.

Then choose a mode:

- **Live Workout** — point the camera at the hoop and every shot is scored in
  real time (makes / misses / streak / total) with optional spoken feedback you
  can toggle (make-or-miss call, shots-in-a-row, total).
- **Camera** / **Gallery** — record or import a clip, trim it, and tap
  **Analyze Shot** for the full frame-by-frame breakdown.

Make/miss is decided from several independent signals (the model's `made`
label, the ball's centre passing through the rim opening, a net-occlusion
"swish", and rim-crossing geometry) so clean makes register even from the
diagonal corner angle where a single geometric test fails.

### Where to record from

HoopLab expects **one** camera position: stand where the **half-court line
meets a sideline**, hold the phone **sideways (landscape)**, and aim it across
the court at the rim. The camera, live-workout, and method screens all show a
court diagram marking the spot. In Settings, pick how the phone is mounted
there — **Tripod** (upright, around chest height) or **On the ground** (low,
tilted up) — so arc and release-angle scoring can correct for the tilt. The in-app camera and live-workout screens lock to
landscape automatically, and recorded clips are encoded landscape.

### Recording tips (for best accuracy)

- Record in **landscape** — hold the phone sideways.
- Use at least ~4 seconds of footage covering release → peak → rim.
- Keep the rim fully in frame the whole time.
- Good, even lighting with no heavy shadows on the ball.

## Project layout

```
lib/
├── main.dart                       # App entry point + Material theme
├── models/
│   ├── clip.dart                   # Clip, FrameData, Detection, BoundingBox, Shot + label helpers
│   ├── session.dart                # Saved sessions and shots (persisted to JSON)
│   ├── live_workout.dart           # A saved live-workout run and its shots
│   ├── recording_mode.dart         # Camera rig: tripod vs on-the-ground
│   └── rim_plan.dart               # Which rim to score in each part of a video
├── pages/
│   ├── method_selector.dart        # Landing screen, gallery import + trimmer
│   ├── camera.dart                 # In-app recording
│   ├── live_workout.dart           # Real-time live workout mode (YOLOView + audio)
│   ├── live_workout_summary.dart   # A saved live workout's stats + shot map
│   ├── rim_setup.dart              # Pick the target rim(s) for a video
│   ├── viewer.dart                 # Analysis pipeline + results UI
│   ├── session_history.dart        # Saved sessions + aggregate stats
│   ├── shot_log.dart               # Per-shot breakdown for a session
│   └── settings.dart               # Theme selection
├── services/
│   ├── json_list_file.dart         # Atomic, corruption-safe JSON list file
│   ├── session_storage.dart        # Session persistence (documents dir)
│   ├── live_workout_storage.dart   # Live-workout persistence
│   ├── recording_mode_storage.dart # Camera-rig setting
│   ├── theme_storage.dart          # Theme-mode persistence
│   ├── orientation_lock.dart       # Landscape lock while recording
│   └── audio_feedback.dart         # TTS + spoken-feedback preferences
├── utils/
│   ├── analysis_planner.dart       # Coarse pass → where to analyze densely
│   ├── shot_detector.dart          # Robust ball-approach shot segmentation
│   ├── make_detector.dart          # Multi-method make/miss (shared live + offline)
│   ├── live_shot_tracker.dart      # Streaming shot/make detector (live mode)
│   ├── ball_tracker.dart           # Single-ball tracking for live mode
│   ├── release_detector.dart       # Release moment / release spot
│   ├── rim_selection.dart          # Which rim is the target
│   ├── shot_type_classifier.dart   # Layup / jump shot / floater
│   ├── court_map.dart              # Half-court geometry + shot-map placement
│   ├── trajectory_prediction.dart  # Rim-crossing, made detection, arc prediction
│   ├── shot_quality_evaluator.dart # Ball-flight scoring (arc, release angle)
│   ├── shooting_form_analyzer.dart # Body mechanics from pose (elbow, knee)
│   └── shooting_pose_detector.dart # ML Kit pose → shooting-motion confidence
└── widgets/
    ├── clean_video_player.dart     # Video player wrapper (Chewie)
    ├── trajectory_overlay.dart     # Trajectory + pose-skeleton painters
    ├── half_court.dart             # Half-court painter for shot maps
    ├── shot_heat_map.dart          # Shot map / heat map
    ├── recording_angle_guide.dart  # "Stand here" court diagram
    └── center_rim_reticle.dart     # Centre-the-rim target
```

`python/` holds the model's training/export artifacts; `python/legacy/` holds
early server experiments that the app does not use.

## Model

YOLO11n, 640×640, classes `0=ball, 1=made, 2=person, 3=rim, 4=shoot`.
Android loads `assets/best_float16.tflite` (FP16); iOS loads the Core ML export
`ios/Runner/best_float16.mlmodel`.

## Tests

```bash
flutter test
```

Covers the scoring math (rim crossing, made detection, left/right symmetry),
shot segmentation, the live tracker, shot-form and pose scoring, label
matching, and crash-safe persistence.

## Credits and licenses

Built on open-source work — thank you:

- [Ultralytics YOLO11](https://github.com/ultralytics/ultralytics) and the
  [`ultralytics_yolo`](https://pub.dev/packages/ultralytics_yolo) Flutter
  plugin — **AGPL-3.0**. The detector in this app is a YOLO11n model trained
  with Ultralytics, so its terms apply to this project.
- [Google ML Kit pose detection](https://developers.google.com/ml-kit/vision/pose-detection)
  via [`google_mlkit_pose_detection`](https://pub.dev/packages/google_mlkit_pose_detection) — MIT (plugin); ML Kit terms apply to the SDK.
- [FFmpegKit](https://pub.dev/packages/ffmpeg_kit_flutter_new) — LGPL-3.0.
- [Chewie](https://github.com/fluttercommunity/chewie), via the
  [gevork fork](https://github.com/gevork/chewie) — MIT.
- `camera`, `video_player`, `image_picker`, `path_provider` — the Flutter team, BSD-3-Clause.
