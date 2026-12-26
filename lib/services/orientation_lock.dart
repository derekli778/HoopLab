import 'package:flutter/services.dart';

/// Pins the device to landscape while a record screen is on top, and restores
/// free rotation when it's dismissed.
///
/// HoopLab's whole capture + analysis pipeline assumes a **landscape** frame:
/// the phone is held sideways at the half-court/sideline corner and aimed
/// across the court at the rim, giving the wide field of view the shot detector
/// is tuned for. Locking landscape on every record surface keeps the incoming
/// geometry consistent instead of leaving it to however the user happens to be
/// holding the phone.
class OrientationLock {
  const OrientationLock._();

  /// Both landscape orientations, so the preview stays upright whether the
  /// phone is turned to the left or the right.
  static const List<DeviceOrientation> landscapeOrientations =
      <DeviceOrientation>[
    DeviceOrientation.landscapeLeft,
    DeviceOrientation.landscapeRight,
  ];

  /// Force landscape. Call from a record screen's `initState`.
  static Future<void> landscape() =>
      SystemChrome.setPreferredOrientations(landscapeOrientations);

  /// Restore free rotation. Call from the record screen's `dispose`.
  static Future<void> restore() =>
      SystemChrome.setPreferredOrientations(DeviceOrientation.values);
}
