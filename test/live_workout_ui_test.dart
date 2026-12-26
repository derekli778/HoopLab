import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooplab/models/live_workout.dart';
import 'package:hooplab/models/recording_mode.dart';
import 'package:hooplab/pages/live_workout_summary.dart';
import 'package:hooplab/utils/shot_type_classifier.dart';
import 'package:hooplab/widgets/center_rim_reticle.dart';

/// Renders the live workout's own surfaces.
///
/// [LiveWorkoutSummaryView] is the one piece of the live feature that is drawn
/// twice in very different boxes: full width on the history detail page, and
/// inside the save-on-exit sheet — which opens over the **landscape** live view,
/// where the usable height is a few hundred logical pixels. Stats, chips and a
/// half-court map in that much room is exactly the shape of thing that silently
/// overflows, so both sizes are rendered here.

/// [fromRim] is the release measured from the rim in rim widths, the unit the
/// tracker emits: a few widths out to the side, and only slightly off the rim's
/// own screen height. Values far below the rim describe a shot released at the
/// lens's own elevation, which carries no depth and is dropped by the
/// projection — so they would quietly produce an empty map instead of testing it.
LiveShotRecord _shot(
  bool made, {
  ShotType type = ShotType.jumpshot,
  Offset fromRim = const Offset(3.33, -0.67),
}) =>
    LiveShotRecord(
      made: made,
      shotType: type,
      spot: const Offset(0.5, 0.5),
      releaseFromRim: fromRim,
    );

LiveWorkout _workout(List<LiveShotRecord> shots) => LiveWorkout(
      id: 'w1',
      createdAt: DateTime(2026, 7, 29, 10, 30),
      mode: RecordingMode.tripod,
      shots: shots,
    );

/// A workout with a bit of everything: makes, misses, several shot types, and a
/// shot with no location — so every optional row in the summary is drawn.
final _fullWorkout = _workout([
  _shot(true, type: ShotType.jumpshot),
  _shot(false, type: ShotType.jumpshot, fromRim: const Offset(-3.0, -0.5)),
  _shot(true, type: ShotType.layup, fromRim: const Offset(0.5, -0.2)),
  _shot(true, type: ShotType.floater, fromRim: const Offset(1.2, -0.4)),
  const LiveShotRecord(made: false, shotType: ShotType.unknown),
]);

Future<void> _pump(
  WidgetTester tester,
  Widget child, {
  required Size surface,
}) async {
  tester.view.physicalSize = surface;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(MaterialApp(home: Scaffold(body: child)));
  await tester.pumpAndSettle();
}

void main() {
  group('LiveWorkoutSummaryView', () {
    // The save-on-exit sheet: landscape phone, and the sheet is capped at 92% of
    // that already-short height.
    const landscapeSheet = Size(844, 390);
    const portraitPage = Size(390, 844);

    testWidgets('renders in the landscape save sheet without overflowing',
        (tester) async {
      await _pump(
        tester,
        SingleChildScrollView(
          child: LiveWorkoutSummaryView(workout: _fullWorkout),
        ),
        surface: landscapeSheet,
      );

      expect(tester.takeException(), isNull);
      expect(find.text('Shot map'), findsOneWidget);
      expect(find.text('3/5'), findsOneWidget); // made / total
      expect(find.text('60%'), findsOneWidget); // make percentage
    });

    testWidgets('renders full width on the history detail page', (tester) async {
      await _pump(
        tester,
        LiveWorkoutSummaryPage(workout: _fullWorkout),
        surface: portraitPage,
      );

      expect(tester.takeException(), isNull);
      expect(find.text('Live Workout'), findsOneWidget);
      expect(find.text('Best streak'), findsOneWidget);
      // Four of the five shots carry a usable release, so the map is populated
      // and only the one without a location is reported as unplaced. Without
      // this the screen still "renders" perfectly while plotting nothing.
      expect(find.text('No shot locations recorded'), findsNothing);
      expect(
        find.textContaining('1 of 5 shots could not be placed'),
        findsOneWidget,
      );
    });

    testWidgets('shows a chip per shot type that occurred', (tester) async {
      await _pump(
        tester,
        SingleChildScrollView(
          child: LiveWorkoutSummaryView(workout: _fullWorkout),
        ),
        surface: portraitPage,
      );

      expect(find.text('Shot types'), findsOneWidget);
      expect(find.textContaining('· 2'), findsOneWidget); // two jump shots
      expect(tester.takeException(), isNull);
    });

    testWidgets('a workout with no located shots still renders a map',
        (tester) async {
      // Reachable from history: every attempt scored, none placeable.
      final workout = _workout([
        const LiveShotRecord(made: true),
        const LiveShotRecord(made: false),
      ]);

      await _pump(
        tester,
        SingleChildScrollView(child: LiveWorkoutSummaryView(workout: workout)),
        surface: portraitPage,
      );

      expect(tester.takeException(), isNull);
      expect(find.text('1/2'), findsOneWidget);
      expect(find.text('Shot map'), findsOneWidget);
      // No types were classified, so that section is left out entirely.
      expect(find.text('Shot types'), findsNothing);
    });

    testWidgets('an empty workout renders 0% rather than a NaN', (tester) async {
      await _pump(
        tester,
        SingleChildScrollView(child: LiveWorkoutSummaryView(workout: _workout([]))),
        surface: portraitPage,
      );

      expect(tester.takeException(), isNull);
      expect(find.text('0/0'), findsOneWidget);
      expect(find.text('0%'), findsOneWidget);
    });
  });

  group('CenterRimReticle', () {
    testWidgets('paints in both the searching and centred states',
        (tester) async {
      for (final active in [false, true]) {
        await _pump(
          tester,
          CenterRimReticle(active: active),
          surface: const Size(844, 390),
        );
        expect(tester.takeException(), isNull);
        expect(find.byType(CustomPaint), findsWidgets);
      }
    });

    testWidgets('does not intercept taps meant for the controls below it',
        (tester) async {
      // It sits over the live camera feed, so it must stay click-through.
      var tapped = false;
      await _pump(
        tester,
        Stack(
          children: [
            Positioned.fill(
              child: GestureDetector(onTap: () => tapped = true),
            ),
            const CenterRimReticle(active: true),
          ],
        ),
        surface: const Size(844, 390),
      );

      await tester.tapAt(const Offset(422, 195)); // dead centre, on the reticle
      expect(tapped, isTrue);
    });
  });
}
