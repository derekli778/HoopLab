import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:camera/camera.dart';
import 'package:hooplab/pages/viewer.dart';
import 'package:hooplab/services/orientation_lock.dart';
import 'package:hooplab/widgets/center_rim_reticle.dart';
import 'package:hooplab/widgets/recording_angle_guide.dart';

class CameraPage extends StatefulWidget {
  const CameraPage({super.key});

  @override
  State<CameraPage> createState() => _CameraPageState();
}

class _CameraPageState extends State<CameraPage> {
  CameraController? _controller;
  List<CameraDescription>? _cameras;
  bool _isRecording = false;
  bool _isInitialized = false;
  // Why the camera could not start (permission denied, no camera, ...). When
  // set, the page shows it instead of an endless spinner.
  String? _cameraError;

  @override
  void initState() {
    super.initState();
    // HoopLab records in landscape — pin the screen sideways for the whole
    // capture flow so the preview matches the framing the user is set up for.
    OrientationLock.landscape();
    _initializeCamera();
  }

  Future<void> _initializeCamera() async {
    if (mounted) setState(() => _cameraError = null);
    try {
      _cameras = await availableCameras();
      if (_cameras == null || _cameras!.isEmpty) {
        if (mounted) {
          setState(() => _cameraError = 'No camera was found on this device.');
        }
        return;
      }
      // Default to the rear lens: the phone is normally propped up facing the
      // hoop. The front lens is one tap away for filming yourself.
      final back = _cameras!.firstWhere(
        (c) => c.lensDirection == CameraLensDirection.back,
        orElse: () => _cameras!.first,
      );
      await _setCamera(back);
    } on CameraException catch (e) {
      debugPrint('Error initializing camera: $e');
      if (!mounted) return;
      final denied = e.code.contains('AccessDenied') ||
          e.code.contains('AccessRestricted');
      // Recording also captures audio, so a refused microphone blocks the
      // camera too; name whichever permission was actually refused.
      final what = e.code.startsWith('Audio') ? 'Microphone' : 'Camera';
      setState(() {
        _cameraError = denied
            ? 'HoopLab needs ${what.toLowerCase()} access to record shots. '
                'Turn it on in Settings › HoopLab › $what, then try again.'
            : 'The camera could not start (${e.description ?? e.code}).';
      });
    } catch (e) {
      debugPrint('Error initializing camera: $e');
      if (mounted) setState(() => _cameraError = 'The camera could not start.');
    }
  }

  Future<void> _setCamera(CameraDescription description) async {
    final previous = _controller;
    final controller = CameraController(
      description,
      ResolutionPreset.high,
      enableAudio: true,
    );
    await controller.initialize();
    await previous?.dispose();
    if (!mounted) {
      await controller.dispose();
      return;
    }
    setState(() {
      _controller = controller;
      _isInitialized = true;
    });
  }

  /// Whether a lens other than the current one exists to switch to.
  bool get _canSwitchCamera {
    final cameras = _cameras;
    final current = _controller?.description;
    if (cameras == null || current == null) return false;
    return cameras.any((c) => c.lensDirection != current.lensDirection);
  }

  Future<void> _switchCamera() async {
    if (_isRecording || !_canSwitchCamera) return;
    final cameras = _cameras!;
    final current = _controller!.description;
    final next = cameras.firstWhere(
      (c) => c.lensDirection != current.lensDirection,
    );
    setState(() => _isInitialized = false);
    try {
      await _setCamera(next);
    } catch (e) {
      debugPrint('Error switching camera: $e');
      if (mounted) setState(() => _isInitialized = _controller != null);
    }
  }

  @override
  void dispose() {
    _controller?.dispose();
    // Hand rotation back to the rest of the app (portrait-friendly screens).
    OrientationLock.restore();
    super.dispose();
  }

  Future<void> _startRecording() async {
    if (_controller == null || !_controller!.value.isInitialized) {
      return;
    }

    try {
      // Pin the encoded video to the landscape the user is currently holding,
      // so the saved file is always landscape (and never upside down) whichever
      // way the phone was turned. Fall back to landscapeRight if the tracked
      // orientation hasn't settled into a landscape value yet.
      final tracked = _controller!.value.deviceOrientation;
      final captureOrientation =
          OrientationLock.landscapeOrientations.contains(tracked)
              ? tracked
              : DeviceOrientation.landscapeRight;
      await _controller!.lockCaptureOrientation(captureOrientation);
      await _controller!.startVideoRecording();
      setState(() {
        _isRecording = true;
      });
    } catch (e) {
      debugPrint('Error starting recording: $e');
    }
  }

  Future<void> _stopRecording() async {
    if (_controller == null || !_controller!.value.isRecordingVideo) {
      return;
    }

    try {
      final XFile videoFile = await _controller!.stopVideoRecording();
      setState(() {
        _isRecording = false;
      });

      if (mounted) {
        Navigator.push(
          context,
          MaterialPageRoute(
            builder: (context) => ViewerPage(videoPath: videoFile.path),
          ),
        );
      }
    } catch (e) {
      debugPrint('Error stopping recording: $e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final error = _cameraError;
    if (error != null) {
      return Scaffold(
        appBar: AppBar(title: const Text('Camera')),
        body: Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(Icons.no_photography_outlined, size: 48),
                const SizedBox(height: 16),
                Text(error, textAlign: TextAlign.center),
                const SizedBox(height: 24),
                FilledButton(
                  onPressed: _initializeCamera,
                  child: const Text('Try again'),
                ),
              ],
            ),
          ),
        ),
      );
    }
    if (!_isInitialized || _controller == null) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }

    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(
        children: [
          Center(child: CameraPreview(_controller!)),

          // Center framing target. Analysis only ever scores the rim nearest
          // the middle of the frame, so this guides the user to put their hoop
          // in the box — the same reticle the live workout shows.
          const CenterRimReticle(),

          // Positioning guide — the single supported recording angle. Shown
          // before recording, hidden once the user is rolling so it doesn't
          // block the framing.
          if (!_isRecording)
            Positioned(
              top: 0,
              left: 0,
              right: 0,
              child: SafeArea(
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Container(
                    padding: const EdgeInsets.all(14),
                    decoration: BoxDecoration(
                      color: Colors.black.withValues(alpha: 0.6),
                      borderRadius: BorderRadius.circular(16),
                      border: Border.all(color: Colors.white24),
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: const [
                        Text(
                          'Set up your shot',
                          style: TextStyle(
                            color: Colors.white,
                            fontWeight: FontWeight.w700,
                            fontSize: 15,
                          ),
                        ),
                        SizedBox(height: 6),
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(Icons.center_focus_strong,
                                color: Colors.orangeAccent, size: 15),
                            SizedBox(width: 6),
                            Flexible(
                              child: Text(
                                'Aim so the rim sits in the center box — only '
                                'the centered hoop is scored',
                                style: TextStyle(
                                  color: Colors.white70,
                                  fontSize: 12,
                                  fontWeight: FontWeight.w600,
                                  height: 1.3,
                                ),
                              ),
                            ),
                          ],
                        ),
                        SizedBox(height: 8),
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(Icons.screen_rotation,
                                color: Colors.orangeAccent, size: 15),
                            SizedBox(width: 6),
                            Text(
                              'Hold your phone sideways (landscape)',
                              style: TextStyle(
                                color: Colors.white70,
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ],
                        ),
                        SizedBox(height: 10),
                        SizedBox(
                          width: 200,
                          child: RecordingAngleGuide(onDark: true),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),

          Positioned(
            bottom: 30,
            left: 0,
            right: 0,
            child: Center(
              child: FloatingActionButton(
                onPressed: _isRecording ? _stopRecording : _startRecording,
                backgroundColor: _isRecording ? Colors.red : Colors.white,
                child: Icon(
                  _isRecording ? Icons.stop : Icons.videocam,
                  color: _isRecording ? Colors.white : Colors.red,
                  size: 32,
                ),
              ),
            ),
          ),

          // Lens flip — hidden mid-recording, where swapping the source would
          // break the clip.
          if (_canSwitchCamera && !_isRecording)
            Positioned(
              bottom: 40,
              right: 24,
              child: SafeArea(
                child: IconButton.filled(
                  onPressed: _switchCamera,
                  icon: Icon(
                    _controller!.description.lensDirection ==
                            CameraLensDirection.front
                        ? Icons.camera_front
                        : Icons.camera_rear,
                  ),
                  tooltip: 'Switch camera',
                  style: IconButton.styleFrom(
                    backgroundColor: Colors.black54,
                    foregroundColor: Colors.white,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}
