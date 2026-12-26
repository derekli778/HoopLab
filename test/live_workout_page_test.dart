import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooplab/pages/live_workout.dart';
import 'package:hooplab/services/audio_feedback.dart';
import 'package:hooplab/models/live_workout.dart';
import 'package:hooplab/models/recording_mode.dart';
import 'package:hooplab/services/live_workout_storage.dart';
import 'package:hooplab/widgets/center_rim_reticle.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:ultralytics_yolo/ultralytics_yolo.dart';

/// Drives the live workout **page** itself.
///
/// The tracker tests prove the detector scores an arc; these prove the screen
/// wired to it behaves — that a scored shot reaches the counters, the flash, the
/// saved record and the exit sheet. Nothing else covers that wiring, and it is
/// where a live run would actually go wrong for a user.
///
/// The camera is the one thing that cannot be faked: [YOLOView] is a platform
/// view backed by a real capture session. The page only ever learns about the
/// world through the `onResult` callback it hands that view, so these tests
/// reach into the tree, take the callback, and feed it detections. Everything
/// downstream of the lens runs for real; the lens and the model do not, so
/// detection quality on real footage is out of scope here — that needs a phone.
///
/// The page stamps each frame with a wall-clock [Stopwatch], which the test
/// binding does not fake, so frames fed in a tight loop all land at effectively
/// the same instant. The ball tracker sizes its search gate from the gap between
/// stamps, and with no elapsed time that gate sits at its floor of one rim
/// width. Rather than burn real seconds to widen it — which lets the platform
/// view's event channel actually try to connect, and fail — the arc below is
/// sampled densely enough that no single step exceeds the floor. The tracker is
/// scale-invariant, so a dense slow-motion arc is the same shape to it.

const _frame = Size(640, 480);
const _rim = Offset(320, 240); // dead centre, so the reticle should confirm
const _rimWidth = 60.0;

YOLOResult _result(String label, Offset c, {double w = 20, double h = 20}) {
  final box = Rect.fromCenter(center: c, width: w, height: h);
  return YOLOResult(
    classIndex: 0,
    className: label,
    confidence: 0.9,
    boundingBox: box,
    // The page recovers the frame size by dividing the pixel box by this, so
    // the two must describe the same rectangle.
    normalizedBox: Rect.fromLTRB(
      box.left / _frame.width,
      box.top / _frame.height,
      box.right / _frame.width,
      box.bottom / _frame.height,
    ),
  );
}

List<YOLOResult> _frameOf(Offset? ball) => [
      _result('rim', _rim, w: _rimWidth, h: 45),
      if (ball != null) _result('ball', ball),
    ];

/// A made shot: in from out on the floor, down through the ring, and out the
/// bottom far enough to finalise the attempt on either rig.
const _makePath = <Offset?>[
  Offset(600, 380), // far from the rim → arms
  Offset(560, 350),
  Offset(520, 320),
  Offset(480, 295),
  Offset(440, 272), // inside the rim's vicinity → at-rim
  Offset(400, 255),
  Offset(360, 235), // up to the rim's own height
  Offset(320, 240), // through the middle of the ring
  Offset(310, 265), // out the bottom, descending
  Offset(300, 290),
  Offset(295, 315),
  Offset(290, 340),
  Offset(285, 365),
  Offset(280, 390),
  Offset(277, 415),
  Offset(275, 440), // clear of the zone → finalise
];

/// Ball parked out on the floor: arms the tracker on either rig. Same point the
/// arc starts from, so arming does not itself look like a jump.
const _far = Offset(600, 380);

class _TempPathProvider extends PathProviderPlatform {
  _TempPathProvider(this.path);
  final String path;

  @override
  Future<String?> getApplicationDocumentsPath() async => path;

  @override
  Future<String?> getTemporaryPath() async => path;
}

void main() {
  late Directory tempDir;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('hooplab_live_test');
    // Real files in a temp directory, so saving a workout is genuinely
    // exercised rather than stubbed to a no-op.
    PathProviderPlatform.instance = _TempPathProvider(tempDir.path);

    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    for (final name in const [
      'wakelock_plus',
      'wakelock_plus_macos',
      'flutter_tts',
    ]) {
      messenger.setMockMethodCallHandler(
        MethodChannel(name),
        (call) async => null,
      );
    }
    LiveFeedbackPrefs.audioOn.value = true;
    LiveFeedbackPrefs.enabled.value = {LiveFeedbackType.makeMiss};
  });

  tearDown(() {
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  /// Pump the page in landscape and run [body] with the camera callback the
  /// page exposes.
  ///
  /// The target platform is forced to one with no [YOLOView] implementation so
  /// the view renders a placeholder instead of a platform view — the page under
  /// test is unaffected, since it only ever talks to the callback. It is reset
  /// inside the body because the binding checks for stray debug overrides as
  /// soon as the body returns, before any tearDown runs.
  Future<void> withLivePage(
    WidgetTester tester,
    Future<void> Function(void Function(List<YOLOResult>) onResult) body,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    try {
      tester.view.physicalSize = const Size(844, 390);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(const MaterialApp(home: LiveWorkoutPage()));
      await tester.pump();

      final onResult = tester.widget<YOLOView>(find.byType(YOLOView)).onResult;
      expect(
        onResult,
        isNotNull,
        reason: 'the page must be listening to the camera',
      );
      await body(onResult!);
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  }

  Future<void> feed(
    WidgetTester tester,
    void Function(List<YOLOResult>) onResult,
    Iterable<Offset?> path,
  ) async {
    for (final p in path) {
      onResult(_frameOf(p));
      await tester.pump();
    }
  }

  /// A complete attempt: walk out with the ball, then shoot.
  Future<void> shoot(
    WidgetTester tester,
    void Function(List<YOLOResult>) onResult,
  ) async {
    await feed(tester, onResult, List.filled(4, _far));
    await feed(tester, onResult, _makePath);
  }

  group('LiveWorkoutPage', () {
    testWidgets('builds and starts at zero', (tester) async {
      await withLivePage(tester, (_) async {
        expect(find.text('Live Workout'), findsOneWidget);
        expect(find.text('Makes'), findsOneWidget);
        expect(find.text('Total'), findsOneWidget);
        expect(find.text('0%  ·  best streak 0'), findsOneWidget);
        expect(tester.takeException(), isNull);
      });
    });

    testWidgets('a made shot reaches the counters and the flash',
        (tester) async {
      await withLivePage(tester, (onResult) async {
        await shoot(tester, onResult);

        // The whole point of the screen: a shot through the rim shows up.
        expect(find.text('MAKE'), findsOneWidget);
        expect(find.text('100%  ·  best streak 1'), findsOneWidget);
        expect(tester.takeException(), isNull);
      });
    });

    testWidgets('the flash clears itself but the score stays', (tester) async {
      await withLivePage(tester, (onResult) async {
        await shoot(tester, onResult);
        expect(find.text('MAKE'), findsOneWidget);

        await tester.pump(const Duration(milliseconds: 1400));

        expect(find.text('MAKE'), findsNothing);
        expect(find.text('100%  ·  best streak 1'), findsOneWidget);
      });
    });

    testWidgets('the reticle confirms a rim centred in the frame',
        (tester) async {
      await withLivePage(tester, (onResult) async {
        expect(
          tester.widget<CenterRimReticle>(find.byType(CenterRimReticle)).active,
          isFalse,
          reason: 'nothing has been detected yet',
        );

        await feed(tester, onResult, List.filled(2, _far));

        expect(
          tester.widget<CenterRimReticle>(find.byType(CenterRimReticle)).active,
          isTrue,
          reason: 'the rim sits at the exact centre of the frame',
        );
      });
    });

    testWidgets('a rim off in the corner does not read as centred',
        (tester) async {
      await withLivePage(tester, (onResult) async {
        onResult([_result('rim', const Offset(60, 60), w: _rimWidth, h: 45)]);
        await tester.pump();

        expect(
          tester.widget<CenterRimReticle>(find.byType(CenterRimReticle)).active,
          isFalse,
        );
      });
    });

    testWidgets('reset clears the score', (tester) async {
      await withLivePage(tester, (onResult) async {
        await shoot(tester, onResult);
        expect(find.text('100%  ·  best streak 1'), findsOneWidget);

        await tester.tap(find.text('Reset'));
        await tester.pumpAndSettle();

        expect(find.text('0%  ·  best streak 0'), findsOneWidget);
        expect(find.text('MAKE'), findsNothing);
      });
    });

    testWidgets('leaving with no shots just exits, with no sheet',
        (tester) async {
      await withLivePage(tester, (_) async {
        await tester.tap(find.byIcon(Icons.arrow_back));
        await tester.pumpAndSettle();

        expect(find.text('Save this workout?'), findsNothing);
      });
    });

    testWidgets('leaving with shots offers to save them', (tester) async {
      await withLivePage(tester, (onResult) async {
        await shoot(tester, onResult);

        await tester.tap(find.byIcon(Icons.arrow_back));
        await tester.pumpAndSettle();

        expect(find.text('Save this workout?'), findsOneWidget);
        expect(find.text('1 shot · 1 made'), findsOneWidget);
        expect(find.text('Save'), findsOneWidget);
        expect(find.text('Discard'), findsOneWidget);
      });
    });

    // Whether the bytes reach disk is covered by the storage tests below; a
    // widget test cannot see that, because writing the file is real I/O and the
    // test body runs in a fake-async zone where it never completes. What the
    // page owes is the decision — take the choice and leave.
    testWidgets('choosing Save closes the workout', (tester) async {
      await withLivePage(tester, (onResult) async {
        await shoot(tester, onResult);

        await tester.tap(find.byIcon(Icons.arrow_back));
        await tester.pumpAndSettle();
        // In landscape the sheet is taller than the screen by design, so the
        // buttons start below the fold — scroll to them the way a user would.
        await tester.ensureVisible(find.text('Save'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Save'));
        await tester.pumpAndSettle();

        expect(find.text('Save this workout?'), findsNothing);
        expect(tester.takeException(), isNull);
      });
    });

    testWidgets('choosing Discard closes the workout and keeps nothing',
        (tester) async {
      await withLivePage(tester, (onResult) async {
        await shoot(tester, onResult);

        await tester.tap(find.byIcon(Icons.arrow_back));
        await tester.pumpAndSettle();
        await tester.ensureVisible(find.text('Discard'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Discard'));
        await tester.pumpAndSettle();

        expect(find.text('Save this workout?'), findsNothing);
        expect(find.byType(LiveWorkoutPage), findsNothing);
        expect(await LiveWorkoutStorage.loadAll(), isEmpty);
      });
    });

    // The wakelock call made when the page opens goes over a Pigeon channel the
    // shared setUp doesn't mock. In fake-async it just never replies, but once
    // these tests step onto the real event loop the missing handler surfaces,
    // so answer it with an empty success reply.
    void mockWakelock() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMessageHandler(
        'dev.flutter.pigeon.wakelock_plus_platform_interface.WakelockPlusApi.toggle',
        (_) async => const StandardMessageCodec().encodeMessage(<Object?>[]),
      );
    }

    // The app can be killed at any time once it is in the background, so a
    // run in progress must already be on disk by then.
    testWidgets('going to the background keeps the run as a draft',
        (tester) async {
      mockWakelock();
      await withLivePage(tester, (onResult) async {
        await shoot(tester, onResult);

        // Real file I/O never completes in the fake-async test zone, so fire
        // the lifecycle change and read storage back on the real event loop.
        Future<List<LiveWorkout>?> background() => tester.runAsync(() async {
              tester.binding
                  .handleAppLifecycleStateChanged(AppLifecycleState.paused);
              await Future<void>.delayed(const Duration(milliseconds: 200));
              return LiveWorkoutStorage.loadAll();
            });

        final saved = await background();
        expect(saved, hasLength(1));
        expect(saved!.single.total, 1);

        // Backgrounding twice must update that draft, not add a second one.
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        expect(await background(), hasLength(1));
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      });
    });

    testWidgets('dismissing the sheet stays on the workout', (tester) async {
      await withLivePage(tester, (onResult) async {
        await shoot(tester, onResult);

        await tester.tap(find.byIcon(Icons.arrow_back));
        await tester.pumpAndSettle();
        // Tapping the barrier dismisses without choosing: neither saving nor
        // discarding, so the run must survive.
        await tester.tapAt(const Offset(20, 20));
        await tester.pumpAndSettle();

        expect(find.text('Save this workout?'), findsNothing);
        expect(find.byType(LiveWorkoutPage), findsOneWidget);
        expect(find.text('100%  ·  best streak 1'), findsOneWidget);
      });
    });

    testWidgets('the positioning hint can be dismissed', (tester) async {
      await withLivePage(tester, (_) async {
        expect(
          find.text('Stand at the half-court / sideline corner'),
          findsOneWidget,
        );

        await tester.tap(find.byIcon(Icons.close));
        await tester.pumpAndSettle();

        expect(
          find.text('Stand at the half-court / sideline corner'),
          findsNothing,
        );
      });
    });

    testWidgets('the mute button toggles spoken feedback', (tester) async {
      await withLivePage(tester, (_) async {
        await tester.tap(find.byIcon(Icons.volume_up));
        await tester.pumpAndSettle();

        expect(LiveFeedbackPrefs.audioOn.value, isFalse);
        expect(find.byIcon(Icons.volume_off), findsOneWidget);
      });
    });

    testWidgets('the feedback sheet lists every callout', (tester) async {
      await withLivePage(tester, (_) async {
        await tester.tap(find.byIcon(Icons.tune));
        await tester.pumpAndSettle();

        expect(find.text('Spoken feedback'), findsOneWidget);
        for (final type in LiveFeedbackType.values) {
          expect(find.text(type.label), findsOneWidget);
        }
      });
    });
  });

  group('LiveWorkoutStorage', () {
    // Plain tests, so the real file I/O the page cannot await actually runs.
    test('a saved workout comes back with its shots', () async {
      final workout = LiveWorkout(
        id: 'w1',
        createdAt: DateTime(2026, 7, 29, 11),
        mode: RecordingMode.tripod,
        shots: const [
          LiveShotRecord(made: true, releaseFromRim: Offset(3.33, -0.67)),
          LiveShotRecord(made: false),
        ],
      );

      await LiveWorkoutStorage.save(workout);
      final all = await LiveWorkoutStorage.loadAll();

      expect(all, hasLength(1));
      expect(all.single.id, 'w1');
      expect(all.single.total, 2);
      expect(all.single.makes, 1);
      expect(all.single.shots.first.releaseFromRim, const Offset(3.33, -0.67));
    });

    test('a second workout lands on top of the first', () async {
      await LiveWorkoutStorage.save(LiveWorkout(
        id: 'older',
        createdAt: DateTime(2026, 7, 29, 10),
        mode: RecordingMode.tripod,
        shots: const [LiveShotRecord(made: true)],
      ));
      await LiveWorkoutStorage.save(LiveWorkout(
        id: 'newer',
        createdAt: DateTime(2026, 7, 29, 11),
        mode: RecordingMode.ground,
        shots: const [LiveShotRecord(made: false)],
      ));

      final all = await LiveWorkoutStorage.loadAll();
      expect([for (final w in all) w.id], ['newer', 'older']);
    });

    test('saving the same id again replaces it rather than duplicating',
        () async {
      LiveWorkout at(int shots) => LiveWorkout(
            id: 'same',
            createdAt: DateTime(2026, 7, 29, 10),
            mode: RecordingMode.tripod,
            shots: List.filled(shots, const LiveShotRecord(made: true)),
          );

      await LiveWorkoutStorage.save(at(1));
      await LiveWorkoutStorage.save(at(3));

      final all = await LiveWorkoutStorage.loadAll();
      expect(all, hasLength(1));
      expect(all.single.total, 3);
    });

    test('deleting removes just that workout', () async {
      for (final id in ['a', 'b']) {
        await LiveWorkoutStorage.save(LiveWorkout(
          id: id,
          createdAt: DateTime(2026, 7, 29, 10),
          mode: RecordingMode.tripod,
          shots: const [LiveShotRecord(made: true)],
        ));
      }

      await LiveWorkoutStorage.delete('a');

      final all = await LiveWorkoutStorage.loadAll();
      expect([for (final w in all) w.id], ['b']);
    });

    test('an empty history reads as empty rather than throwing', () async {
      expect(await LiveWorkoutStorage.loadAll(), isEmpty);
    });

  });
}
