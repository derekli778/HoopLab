import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooplab/services/orientation_lock.dart';

/// Captures the orientation lists passed to
/// `SystemChrome.setPreferredOrientations` via the platform channel.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final requested = <List<String>>[];

  setUp(() {
    requested.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'SystemChrome.setPreferredOrientations') {
        requested.add(List<String>.from(call.arguments as List));
      }
      return null;
    });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null);
  });

  test('landscapeOrientations is exactly the two landscape values', () {
    expect(OrientationLock.landscapeOrientations, const [
      DeviceOrientation.landscapeLeft,
      DeviceOrientation.landscapeRight,
    ]);
  });

  test('landscape() requests only the two landscape orientations', () async {
    await OrientationLock.landscape();
    expect(requested, hasLength(1));
    expect(requested.single, const [
      'DeviceOrientation.landscapeLeft',
      'DeviceOrientation.landscapeRight',
    ]);
  });

  test('restore() re-enables all four orientations', () async {
    await OrientationLock.restore();
    expect(requested, hasLength(1));
    expect(requested.single.toSet(), {
      'DeviceOrientation.portraitUp',
      'DeviceOrientation.portraitDown',
      'DeviceOrientation.landscapeLeft',
      'DeviceOrientation.landscapeRight',
    });
  });
}
