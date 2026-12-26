import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooplab/utils/court_map.dart';
import 'package:hooplab/widgets/shot_heat_map.dart';

Future<void> pumpMap(WidgetTester tester, CourtShotMap map) => tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: ShotHeatMap(map: map),
          ),
        ),
      ),
    );

void main() {
  testWidgets('draws the court and every located shot', (tester) async {
    await pumpMap(
      tester,
      const CourtShotMap(
        shots: [
          CourtShot(made: true, spot: Offset(0, 19)),
          CourtShot(made: false, spot: Offset(-14, 12)),
          CourtShot(made: true, spot: Offset(0, 6)),
        ],
        unlocated: 0,
      ),
    );
    expect(tester.takeException(), isNull);
    expect(find.text('No shot locations recorded'), findsNothing);
    // Nothing to disclose when every shot found a spot.
    expect(find.textContaining('could not be placed'), findsNothing);
  });

  testWidgets('says so when nothing could be placed', (tester) async {
    await pumpMap(tester, CourtShotMap.empty);
    expect(find.text('No shot locations recorded'), findsOneWidget);
  });

  testWidgets('accounts for the shots it could not place', (tester) async {
    await pumpMap(
      tester,
      const CourtShotMap(
        shots: [CourtShot(made: true, spot: Offset(0, 19))],
        unlocated: 2,
      ),
    );
    expect(find.text('2 of 3 shots could not be placed'), findsOneWidget);
  });

  testWidgets('keeps the court to its real proportions', (tester) async {
    await pumpMap(tester, CourtShotMap.empty);
    final ratio = tester.widget<AspectRatio>(find.byType(AspectRatio)).aspectRatio;
    expect(ratio, closeTo(HalfCourt.width / HalfCourt.length, 0.001));
  });
}
