# HoopLab — What It Is and What It Does

*Written against the working tree as of 2026-08-17 (v1.0.2+3). Reflects the
current code, including the uncommitted live-workout work.*

---

## 1. In one paragraph

HoopLab is a Flutter app for iOS and Android that turns a phone into a
basketball shooting coach. Point it at a hoop and it watches the ball: it finds
each shot attempt, decides whether the ball went in, works out what kind of shot
it was, grades the shooter's mechanics, and places the attempt on a half-court
shot map. It does all of this **on the device** — an embedded YOLO11n model plus
Google ML Kit pose estimation, no server, no network, no account. It works two
ways: **live**, scoring shots in real time out of the camera feed with spoken
callouts, and **offline**, running a much richer frame-by-frame analysis over a
recorded or imported video.

---

## 2. The problem it solves

Anyone can count their own makes. What's hard to do alone is:

- keep an accurate count while you're actually shooting,
- know *where on the floor* you're good and where you aren't,
- see what your mechanics are doing at the set point and at release, and
- get any of that without a second person, a tripod rig costing money, or
  uploading video of yourself to somebody's cloud.

HoopLab's answer is to fix one variable — **the camera position** — and use that
constraint to make single-camera computer vision tractable.

---

## 3. The one constraint: where you film from

HoopLab prescribes exactly **one** camera position rather than offering camera
modes to choose between:

> Stand where the **half-court line meets a sideline**, hold the phone
> **sideways (landscape)**, and aim it across the court at the rim.

Every capture surface (method picker, in-app camera, live workout) draws a
top-down court diagram marking the spot (`widgets/recording_angle_guide.dart`),
locks the screen to landscape (`services/orientation_lock.dart`), and shows a
centre reticle (`widgets/center_rim_reticle.dart`) telling you to put the rim in
the middle of the frame. The in-app camera also pins the encoded video's capture
orientation, so saved clips are landscape regardless of auto-rotate.

This constraint buys three things:

1. **One tuned detector configuration** instead of guessing between setups.
2. **"The rim in the middle is the rim we score"** — a simple, reliable answer to
   the multi-hoop problem in a gym.
3. **A known camera location on the floor**, which is the entire basis of the
   shot map (§8).

Within that position there are **two rigs**, chosen in Settings
(`models/recording_mode.dart`):

| Rig | Setup | Why it matters |
|---|---|---|
| **Tripod** (default) | Phone upright on a tripod at waist–chest height, aimed level at the rim | Arcs and rim geometry project close to true; cleanest signal |
| **Ground** | Phone resting low, tilted up at the rim | Upward tilt foreshortens the vertical axis — arcs read flatter, the rim opening reads as a thin ellipse, the ball lingers near the rim |

Segmentation thresholds, arc/release-angle scoring bands, and the shot map's
assumed camera height are all tuned per rig. **Make/miss detection is
deliberately *not*** — a make is a make regardless of how you filmed it.

---

## 4. The two modes

### 4.1 Live Workout (`pages/live_workout.dart`)

Real-time scoring straight off the camera feed via `YOLOView`. No video is
recorded or kept.

- Live counters: **makes, misses, current streak, total**, plus a big
  MAKE/MISS flash after each attempt and the shot type.
- Optional **spoken feedback** (`services/audio_feedback.dart`, flutter_tts):
  independently toggleable make/miss call, "N in a row", and running total.
  Mute button and a preferences sheet; preferences persist, including
  "everything off".
- Front/rear camera toggle (for shooting alone with the phone in front of you).
- Screen stays awake; locked landscape.
- The reticle turns green when a rim is centred, so you know you're framed.
- On exit: a save/discard sheet showing the workout summary and shot map.
- Every scored shot also reports **which rule decided the verdict**, so a wrong
  call can be traced without trawling video.

### 4.2 Video Analysis (`pages/viewer.dart`)

Record in-app or import from the gallery, trim, optionally tell it which hoop to
use, then run the full pipeline. This mode does everything live mode does **plus
pose-based body-mechanics analysis**, because it can afford ML Kit pose on a
crop of the shooter.

Output is a per-shot breakdown with playback: a trajectory overlay drawn over
the video, MAKE/MISS, a form score, specific coaching cues, shot type, and a
shot map. Sessions can be named and saved.

---

## 5. Stack and model

| Layer | Technology |
|---|---|
| Framework | Flutter 3 / Dart (SDK ^3.9.0) |
| Object detection | YOLO11n, on-device, via `ultralytics_yolo 0.1.36` (TFLite on Android, Core ML on iOS) |
| Pose | Google ML Kit Pose Detection (`google_mlkit_pose_detection ^0.13.0`) |
| Video processing | FFmpeg (`ffmpeg_kit_flutter_new ^3.2.0`) + FFprobe |
| Trimming / metadata | `pro_video_editor ^0.3.0` |
| Playback | `video_player` + a custom Chewie fork |
| Capture | `camera ^0.11.3`, `image_picker ^1.2.0` |
| Speech | `flutter_tts ^4.2.0` |
| Persistence | JSON files in the app documents directory |

**Model**: YOLO11n, 640×640 input. Android loads `assets/best_float16.tflite`
(FP16); iOS loads the Core ML export `ios/Runner/best_float16.mlmodel`, which is
bundled into the Xcode project. The two were exported separately (Sept 6 vs
Sept 14, 2025), so check they come from the same `best.pt` before quoting one
accuracy figure for both.

Classes: `0=ball`, `1=made`, `2=person`, `3=rim`, `4=shoot`.

Label matching goes through a `DetectionLabel` extension that accepts either the
string class name or the numeric id, plus legacy `hoop`/`basket` aliases, so the
app is robust to whichever form the plugin returns.

There is a `python/` directory with the training/export artifacts (`best.pt`,
ONNX, CoreML, a saved model). Two early HTTP servers and a TFLite smoke test
live in `python/legacy/` — historical, not used at runtime.

---

## 6. The offline analysis pipeline

```
video → probe → [coarse plan] → extract frames → YOLO + pose per frame
      → rim plan resolution → shot segmentation → per-shot scoring → UI
```

### 6.1 Probe

FFprobe + ProVideoEditor give native FPS, resolution and duration, once per run.

### 6.2 Two-stage analysis (the speed lever)

For videos **≥ 45 s**, HoopLab does not analyse everything. It runs a cheap
**coarse pass** — 4 fps, 640 px long side, JPEG q6, **no pose** — and hands the
result to `AnalysisPlanner`, which returns the spans worth looking at closely.

A coarse frame is a candidate if *any* of: the `shoot` class fired, the `made`
class fired, or the ball is within **4 rim widths** of the tracked rim. Each
candidate grows into a span of **−4 s / +2 s**; overlapping spans merge.

Guardrails that keep this from costing accuracy:

- Every planner threshold is **looser** than the real detector's. A wrongly
  included span costs a little time; a wrongly excluded one costs a shot.
- The lead window comfortably exceeds `maxShotSeconds + leadSeconds`, so the
  **release** that starts a shot always lands inside the dense span.
- If the planner finds no rim, no candidates, or spans covering **>65%** of the
  video, it returns empty — which the caller must read as *"analyse
  everything"*, never as *"there are no shots"*.
- Spans are cut at rim-plan boundaries so no span is ever measured against two
  different hoops.

Short clips (<45 s) skip planning entirely and get pose everywhere — they're the
ones users scrub frame by frame.

### 6.3 Dense pass

FFmpeg extracts frames at native rate, capped at **1280 px** long side, JPEG q3.
Downscaling is invisible downstream: the exact scale factors are recorded and
every YOLO box and ML Kit landmark is mapped back into native video pixels, so
all pixel thresholds keep the meaning they were tuned for. Frames are deleted
after analysis.

Per frame: YOLO inference, then ML Kit pose on a padded crop around the
**locked shooter** (the player who first held the ball, tracked across frames by
bbox IoU so pose stays on the same person after the ball leaves their hands).

**Two-signal shooting detection**: a frame is marked as shooting motion when
*either* the ML Kit pose heuristic fires (wrist above shoulder, elbow above
shoulder height, elbow angle 90°–160°) *or* the model's own `shoot` class fires
with enough confidence. `shootingConfidence` is the max of the two. Fusion is
strictly additive — it can only add shooting frames, never remove them.

### 6.4 Which hoop? — the Rim Plan (`models/rim_plan.dart`, `pages/rim_setup.dart`)

The default rule is "the rim nearest the middle of the frame", which the
recording guidance makes reliable. It breaks in two ordinary cases: a gym where a
background hoop sits closer to the middle, and a session where the shooter moves
to a different basket partway through.

The **rim setup screen** replaces the guess with the user's answer. The video is
cut into sections on a scrubber; for each section the user taps the hoop to use
on a still frame. Detected rims are outlined and snap when tapped, but *any* tap
works, so a rim the model misses can still be pointed at by hand. The result is a
`RimPlan`, which every rim decision downstream resolves against. An empty plan
means "use the frame centre" — exactly the old behaviour.

The plan supports splitting, deleting (with time handed to a neighbour so the
timeline stays contiguous), re-anchoring, and clamping to a re-probed duration so
a few frames of disagreement never strands the tail of a video.

### 6.5 Shot segmentation (`utils/shot_detector.dart`)

The primary signal is **release-gated**: a shot begins when the ball **leaves
the shooter's hand travelling up during a shooting motion**
(`utils/release_detector.dart`), and must then reach the centred rim within
`maxShotSeconds` (2.5 s).

This is the gate that separates a shot from everything else. A dribble fails it
three ways — the ball is down by the floor rather than at the hand, it moves
*down* out of the hand, and there is no shooting motion. Passes and rebounds
through the rim never begin at the shooter's hand going up either.

Layered fallbacks, so the detector never silently returns nothing:

1. **No shooter visible anywhere** → fall back to ball-approach-to-rim: a
   contiguous run where the ball's rim distance stays under `approachFactor ×
   rim width`, qualified by having travelled in from at least `farFactor × rim
   width` away (so a ball loitering under the rim is rejected).
2. **Nothing from geometry but clear shooting motion**, or **no rim ever
   detected** → motion windows. These are surfaced but left unscored.

Rims are clustered across frames with a running average so a spurious box
doesn't derail things; rims seen in only a couple of frames are dropped. Windows
are merged when they overlap or fall inside a 0.7 s refractory period (one shot
rattling the rim ≠ two shots). Minimum shot: 8 frames, 3 ball detections —
deliberately permissive, letting downstream scoring sort it out.

Per-rig tuning: tripod `approachFactor` 2.2 / trail 0.6 s / gap tolerance 8
frames; ground 2.7 / 0.9 s / 12 frames.

---

## 7. The shared decision core

Three components are used **identically by both the live and offline pipelines**,
so a shot scored live and the same shot re-analysed from video get the same
answer.

### 7.1 Make or miss (`utils/make_detector.dart`)

A binary verdict — there is deliberately **no accuracy percentage**. A shot
either went in or it didn't. A make is defined as **the ball falling directly
through the rim**, which concretely means all of:

1. The ball's path **crosses the ring plane** (the rim centre's height) at an X
   inside the rim's **true opening** — with *no* tolerance slack, because a ball
   clipping the edge of a tolerance band is a front-rim clank as often as a make.
2. It is **descending** there at a real rate (≥ 2.0 rim radii per second,
   frame-rate independent) — so a ball stalling on the ring, or held at rim
   height, cannot qualify.
3. It **continues out the bottom** — seen below the rim, still in the hoop's
   column, without drifting more than one radius sideways from where it crossed.
4. It **never climbs back up** above the rim afterwards.

Rule 4 is a **hard veto applied ahead of every other signal**: a ball that comes
back out the top did not go in, whatever else the data says. That returns a
`rim-out` miss.

Two special cases:

- **Net swish** — the one case where rule 3 can't be observed, because the net
  swallows the ball and the tracker never sees it again. Admitted only when the
  ball's last sighting is **at or past the ring plane, inside the opening,
  descending**, followed by a genuine multi-frame loss (≥3 frames). Deliberately
  *not* enough: being merely "lined up above the rim" (in live mode an attempt is
  finalised *when the ball goes missing*, so that rule scored every dropped
  brick), or being at the rim's top edge (the net hangs *below* the ring —
  nothing can hide a ball up there; a ball last seen at the top edge is about to
  clank off the front iron).
- **The model's `made` class** — used only as *corroboration* of rules 1+2, never
  on its own. It must persist ≥2 frames near *this* rim, and the ball path must
  actually be seen passing through that spot.

Verdict methods surfaced in the UI/logs: makes are `through the rim` / `net
swish` / `made label`; misses are `no rim entry` / `rim-out` / `unconfirmed` /
`insufficient`.

**Known residual risk, accepted knowingly**: one camera has no depth, so a ball
dropping straight down tight in front of the rim satisfies 1–4. The column and
drift bounds are the best mitigation available from a single angle.

### 7.2 Shot type (`utils/shot_type_classifier.dart`)

Layup / jump shot / floater, from the ball's arc relative to the rim. Purely
geometric and **pose-free** — which is what lets live mode (which never sees
pose) and offline mode agree. Everything is normalised by rim width and measured
at the **apex** of the arc, because the low dribble/drive lead-up never reaches
it and so can't contaminate the range estimate.

- **Layup** — peaks *at* the rim and *low* (range <1.5 rim widths, apex <1.6).
- **Jump shot** — apex far out horizontally (range ≥3.0).
- **Floater** — mid range with a *tall, steep* arc (apex ≥2.0 rim widths or
  steepness ≥1.3).

The code is explicit that these thresholds are a **starting point, not
calibrated truth** — the corner angle foreshortens horizontal distance
non-linearly. Raw features are attached to every result precisely so real clips
can be logged and the bucket boundaries read off.

### 7.3 Release point (`releaseSpotOf`)

The launch is the arc up to its apex; the release is the point on that upswing
*furthest from the rim* — the ball at the shooter's hands before it travels in.
Shared by both pipelines so a shot lands on the same map spot either way.

---

## 8. The shot map (`utils/court_map.dart`, `widgets/half_court.dart`)

This is the most interesting geometric idea in the app. It turns a release point
on screen into **a spot on the floor**.

**Why it's possible at all**: the prescribed camera position fixes the camera's
place on the court. A release point in the frame is therefore a ray out of a
*known* spot, and the only unknown left is how far along that ray the shooter
stood.

**Why no calibration is needed**: both inputs are measured relative to the rim,
**in rim widths**. The rim is a 1.5 ft circle at a known distance, so its
on-screen width *is* the lens calibration. No focal length, resolution, aspect
ratio or zoom needs to be known or stored.

- **Horizontally**, the offset is an angle off the camera→rim line — a
  well-conditioned bearing, and the strongest signal on the map.
- **Vertically**, the offset is the perspective drop between the rim (10 ft) and
  the ball at release (~8 ft, varying by shot type: layup 9.0, floater 8.4, jump
  shot 8.0). That drop shrinks with distance, which is what pins the shot down
  along the ray.

Court model: a full-size half court in feet — 50 × 47, rim at (0, 5.25), 16 ft
lane, free-throw line 19 ft out with a 6 ft circle, 4 ft restricted arc, three
point line as a 23.75 ft arc meeting straight corner segments at x=±22, y=14.
The painter draws all of it. Camera height is 4.5 ft (tripod) or 0.4 ft
(ground).

**Honest about its accuracy**, per the code's own doc: good enough to read
*where a player shoots from* — clusters, sides, in/out of the paint, roughly
inside or outside the arc. **Not** good enough to measure a shot's distance. The
depth solve leans on assumptions that vary shot to shot, and it degrades further
out. Shots whose geometry lands off the court are reported as **unlocated**
rather than dragged onto the nearest line — the map shows the count so attempts
are never silently dropped.

One known ambiguity: nothing in a recording says which of the two corners the
phone was on. The map assumes the left one; a session filmed from the other
corner reads as a mirror image of itself.

---

## 9. Form and quality scoring

Two independent scorers, blended 50/50 when both are available. Both are
independent of whether the shot went in.

### 9.1 Body mechanics (`utils/shooting_form_analyzer.dart`) — offline only

Measures the shooter's joints from the ML Kit pose track and emits **specific,
coach-style cues**.

Crucially it computes angles in **3D**, using ML Kit's depth channel. The reason
is stated in the code: the same real joint angle projects to a *different* 2D
angle depending on where the shooter stands relative to the camera — a textbook
90° set point can read anywhere from ~60° to ~110° in raw pixels purely because
the player moved. Where depth is untrustworthy for a joint it falls back to 2D,
and every keyframe angle is a median over a small window so single-frame jitter
doesn't drive feedback.

| Measurement | Keyframe | Ideal | Weight |
|---|---|---|---|
| Knee bend (deepest flexion) | min knee angle | 110°–130° | 30% |
| Set-point elbow ("the pocket") | most-flexed elbow before release | 82°–98° | 40% |
| Release extension | highest wrist frame | ≥142° | 30% |

Cues are ordered most-impactful first and are concrete, e.g. *"Bend your knees
more — you only dipped to ~150°. Load down to about 115–125° so your legs, not
your arms, power the shot."* When everything measurable looks clean it says so.

### 9.2 Ball flight (`utils/shot_quality_evaluator.dart`)

100 points from the trajectory alone:

| Component | Points | Measures |
|---|---|---|
| Arc quality | 30 | Peak height ratio and where the peak sits in the arc |
| Release angle | 25 | 45°–55° ideal (tripod) |
| Distance to target | 25 | Closest approach to hoop centre |
| Trajectory consistency | 20 | Smoothness — average direction change per step |

Bands are shifted for the **ground** rig (ideal release 30°–48°, arc ratio
0.7–1.3), because the upward tilt makes every arc read flatter on screen —
otherwise a perfectly good shot filmed from the ground would always be marked
too flat.

---

## 10. Live mode internals (`utils/live_shot_tracker.dart`)

Live mode has no video to re-scan, so it's a streaming state machine fed one
frame of detections at a time, returning an event exactly on the frame a shot is
finalised.

**It follows exactly one hoop and exactly one ball, and both stay locked.**

- `RimLock` / `centerMostRim` (`utils/rim_selection.dart`) — locks onto the rim
  nearest the frame centre and holds it across frames. A single dropped
  detection must not let a neighbouring hoop become "the" rim, which would lurch
  every distance the tracker measures.
- `BallTracker` (`utils/ball_tracker.dart`) — predicts where the ball should be
  from its last position and velocity and accepts only a detection inside a gate
  around that prediction (2.5 rim widths per 1/30 s). When nothing matches it
  **coasts** for 0.4 s rather than snapping to another ball, and only after that
  re-seeds from the most confident ball in view. Picking the top-confidence ball
  per frame — as it used to — made the "ball" teleport between a rack on the
  sideline and another player's ball, which by itself fabricated
  approach-then-leave transitions and therefore phantom shots.

Only the tracked ball, the shooter's `person`/`shoot` boxes, and `made` labels
next to the tracked rim are buffered, so nothing from another court reaches the
scorer.

**Attempt state machine**: *armed* (ball clearly away from the rim) → *at-rim*
(ball enters the rim's vicinity) → *finalised* (ball leaves the rim region, or is
lost in the net for 0.7 s). Timeouts abort attempts where the ball loiters at the
rim for >2.5 s.

**Anti-false-positive gates** — being near the rim is emphatically not enough.
Standing under the basket holding the ball, dribbling in the paint, or another
player's ball drifting past all put a ball in the rim's pixel vicinity. A
finalised attempt is only *counted* if:

1. ≥4 tracked ball sightings,
2. peak speed ≥4.5 rim widths/s (a real shot runs 9–11; carrying runs ~3),
   measured only across sample gaps <0.25 s so a coasted-and-re-seeded track
   can't fabricate speed,
3. the ball reached at least rim-centre height,
4. ≤3 vertical direction reversals — a shot turns over once, a dribble turns over
   on every bounce. Set to 3 rather than 1 so a shot that *rattles* still counts,
5. and, whenever a `person` is visible, a **shooting-motion gate**: either the
   `shoot` class fired near *that* shooter over ≥2 frames, or a geometric release
   was captured (ball up at the head, then leaving the hands upward). This is
   what rejects dribbles and rebounds/passes through the rim that the kinematic
   tests alone let through.

Every finalised attempt is logged with the deciding rule and the full ball path
in rim-relative units, which is what turns "it called my brick a make" into a
specific rule and a specific path.

---

## 11. Persistence and history

Two separate JSON files in the app documents directory, deliberately kept apart
so the two histories never interfere:

- `sessions.json` — analysed video sessions (`Session` / `SavedShot`: times,
  verdict, form score, feedback, full ball trajectory, hoop position, **rim
  width**, shot type).
- `live_workouts.json` — live workouts (`LiveWorkout` / `LiveShotRecord`: make,
  shot type, normalised frame spot, rim-relative release offset, and the rig it
  was filmed on).

Rim width is stored because it's the scale reference the shot map needs; sessions
analysed before it was recorded can't be placed on the map. Live workouts saved
before the rim-relative release existed fall back to a coarse estimate recovered
from the frame position.

Everything a workout displays — makes, total, make %, longest streak, the map —
is **derived** from the persisted shot list, so it is the single source of truth.

**Session History** (`pages/session_history.dart`) lists both kinds side by side
(live ones badged `LIVE`) and shows combined aggregate stats across both for
**All Time / Past Year / Past Month / Past Week**.

**Shot Log** (`pages/shot_log.dart`) gives the per-shot breakdown for one
session, with the shot map, per-shot form score and cues, and the ability to
remove a bad shot and re-save.

Other persisted settings: theme mode, recording rig, live-feedback preferences.

---

## 12. Review UI

- **Trajectory overlay** (`widgets/trajectory_overlay.dart`) — a `CustomPainter`
  over the video that repaints on every position change: orange ball trajectory
  up to the current time, yellow ball bbox, blue position dot, a red ring on the
  target hoop, a green dashed predicted/corrected arc, and the feedback text.
  Raw detections are cleaned first (confidence ≥0.5, outliers rejected by a speed
  check) without smoothing the legitimate arc. An optional pose-skeleton overlay
  can be toggled on.
- **Shot heat map** (`widgets/shot_heat_map.dart`) — every located attempt drawn
  on the real half court, green for a make, red for a miss, with a legend and an
  explicit count of unlocated attempts.
- **Result cards** — MAKE/MISS verdict, form score, and the ` • `-joined cues
  rendered as a readable bulleted list.

---

## 13. Repo state

- **~14,750 lines** of Dart across 40 files in `lib/`.
- **~4,350 lines** of tests across 23 files — **236 tests, all passing**
  (verified by running `flutter test`).
  Coverage includes the make detector, shot detector, release detector, ball
  tracker, live shot tracker, rim plan, rim selection, court map, shot-type
  classifier, form analyzer, analysis planner, shot quality, session
  persistence, and several live-workout widget/e2e tests that drive the real
  page through the camera callback.
- 104 commits; the current live-workout work is largely uncommitted in the
  working tree.
- Development history is logged in `docs/timeline.csv` (mirrored to a Google
  Sheet via `scripts/timeline.py`).

**Documentation drift, worth knowing**: `README.md` and
`docs/hooplab_technical_overview.md` are both partly stale. They document a
`shot_predictor.dart` / "at release: GOING IN" feature and an *accuracy
percentage* model of make/miss that no longer exist — make/miss is now a binary
verdict from `MakeDetector`. They also predate live workout mode, the rim plan,
the two recording rigs, the analysis planner, the court map, shot typing, and
the 3D form analyzer.

---

## 14. Limitations

Stated plainly, most of them acknowledged in the code itself:

- **No depth.** A single camera cannot distinguish a ball dropping tight in front
  of the rim from one dropping through it. The column and drift bounds are the
  best available mitigation.
- **Shot map is directional, not metric.** Good for *where* you shoot from; not
  a distance measurement. Accuracy degrades with range.
- **Camera side is assumed.** Filming from the right-hand corner mirrors the map.
- **Shot-type thresholds are uncalibrated** starting values, not validated
  against labelled footage.
- **Ball tracking gaps** — YOLO loses the ball at peak arc height or behind a
  player. The pipeline is built to tolerate this (coasting, gap tolerance,
  direction-of-travel logic), but very sparse trajectories degrade.
- **Pose accuracy varies** with occlusion and non-standard mechanics; body
  mechanics are offline-only, since live mode has no pose.
- **The prescribed angle is mandatory.** Film from somewhere else and the tuning
  — and the entire shot map — no longer holds.
