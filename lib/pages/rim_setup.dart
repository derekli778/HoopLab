import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffmpeg_kit_flutter_new/ffmpeg_kit.dart';
import 'package:ffmpeg_kit_flutter_new/return_code.dart';
import 'package:flutter/material.dart';
import 'package:hooplab/models/clip.dart';
import 'package:hooplab/models/rim_plan.dart';
import 'package:hooplab/utils/rim_selection.dart';
import 'package:path/path.dart' as p;
import 'package:pro_video_editor/pro_video_editor.dart';
import 'package:ultralytics_yolo/ultralytics_yolo.dart';

/// Lets the user say which hoop to analyse, before analysis runs.
///
/// The analysis pipeline can only score one hoop at a time, and until now it
/// guessed: the rim nearest the middle of the frame. That is wrong whenever a
/// background hoop sits closer to the middle than the one being shot at, and
/// it has no answer at all for a session where the shooter moves to a
/// different basket partway through.
///
/// This screen replaces the guess with the user's own choice. The video is cut
/// into sections on the scrubber, and for each section they tap the hoop to
/// use on a still frame from that part of the video — rims the detector found
/// are outlined and snap when tapped, but any tap works, so a rim the model
/// misses can still be pointed at by hand. The result is a [RimPlan], which
/// every rim decision downstream resolves against.
class RimSetupPage extends StatefulWidget {
  final String videoPath;

  /// A plan to start from, when the user is coming back to adjust one.
  final RimPlan? initialPlan;

  const RimSetupPage({super.key, required this.videoPath, this.initialPlan});

  @override
  State<RimSetupPage> createState() => _RimSetupPageState();
}

class _RimSetupPageState extends State<RimSetupPage> {
  // Preview frames are grabbed at this long edge: enough for YOLO (which
  // letterboxes to 640) and for the user to see which hoop is which, without
  // paying 4K decode cost on every scrub.
  static const int _kPreviewLongSide = 1280;

  // How long the scrubber has to be still before a new frame is fetched.
  // Grabbing a frame costs an FFmpeg seek plus an inference pass, so dragging
  // must not queue one per pixel.
  static const Duration _kScrubDebounce = Duration(milliseconds: 260);

  // A tap this far outside a rim box (as a fraction of its width) still counts
  // as tapping that rim — the boxes are small on a phone screen.
  static const double _kTapSlackFactor = 0.35;

  RimPlan _plan = RimPlan.empty;
  double _playhead = 0;
  double _durationSeconds = 0;
  Size _videoSize = Size.zero;

  YOLO? _yolo;
  bool _detectorReady = false;
  bool _initializing = true;
  bool _busy = false;
  String? _error;

  Uint8List? _frameBytes;
  List<Detection> _rims = const [];

  // Map preview-frame pixels back to native video pixels. Preview frames are
  // downscaled for speed, but a chosen anchor has to be in the same space as
  // the detections analysis works in, or it would point at the wrong hoop.
  double _previewScaleX = 1;
  double _previewScaleY = 1;

  Directory? _workDir;
  Timer? _scrubDebounce;

  // Stale frame grabs must never overwrite a newer one: each request carries a
  // token and only the newest result is kept.
  int _grabToken = 0;

  @override
  void initState() {
    super.initState();
    _initialize();
  }

  @override
  void dispose() {
    _scrubDebounce?.cancel();
    // Release this page's native model instance (useMultiInstance).
    _yolo?.dispose();
    try {
      _workDir?.deleteSync(recursive: true);
    } catch (_) {}
    super.dispose();
  }

  Future<void> _initialize() async {
    try {
      final metadata = await ProVideoEditor.instance.getMetadata(
        EditorVideo.file(widget.videoPath),
      );
      if (!mounted) return;

      _videoSize = Size(metadata.resolution.width, metadata.resolution.height);
      _durationSeconds = metadata.duration.inMilliseconds / 1000.0;
      if (_durationSeconds <= 0 || _videoSize.isEmpty) {
        setState(() {
          _initializing = false;
          _error = 'Could not read this video.';
        });
        return;
      }

      _workDir = Directory.systemTemp.createTempSync('hooplab_rimsetup');

      // Start from whatever plan the caller had, stretched to this video, or a
      // single section anchored on the frame's middle — which is exactly the
      // rule analysis used before rims could be picked, so opening this screen
      // and confirming immediately changes nothing.
      final initial = widget.initialPlan;
      _plan = initial != null && initial.isNotEmpty
          ? initial.clampedTo(_durationSeconds)
          : RimPlan.single(
              anchor: Offset(_videoSize.width / 2, _videoSize.height / 2),
              durationSeconds: _durationSeconds,
            );

      // Open on the middle of the first section: the start of a clip is often
      // someone still walking into frame.
      final first = _plan.sections.first;
      _playhead = (first.startSeconds + first.endSeconds) / 2;

      setState(() => _initializing = false);
      unawaited(_loadDetector());
      await _grabFrame();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _initializing = false;
        _error = 'Could not read this video: $e';
      });
    }
  }

  Future<void> _loadDetector() async {
    try {
      final yolo = YOLO(
        modelPath: 'best_float16',
        task: YOLOTask.detect,
        useMultiInstance: true,
      );
      await yolo.loadModel();
      if (!mounted) {
        // The page closed while loading: dispose() already ran without it.
        await yolo.dispose();
        return;
      }
      _yolo = yolo;
      _detectorReady = true;
      // The frame on screen was grabbed before the model finished loading;
      // re-run detection over it so its rims become tappable. A grab already
      // in flight will run detection itself, so leave that one alone.
      if (_frameBytes != null && !_busy) await _detectRims(token: _grabToken);
    } catch (e) {
      debugPrint('❌ Rim setup: YOLO failed to load: $e');
      // Not fatal — the user can still tap where the hoop is.
      if (mounted) setState(() => _detectorReady = false);
    }
  }

  int get _activeIndex => _plan.indexAt(_playhead).clamp(0, _plan.length - 1);

  RimSection get _activeSection => _plan.sections[_activeIndex];

  /// Pull a single frame at the playhead and find the rims in it.
  Future<void> _grabFrame() async {
    final workDir = _workDir;
    if (workDir == null || _videoSize.isEmpty) return;

    final token = ++_grabToken;
    if (mounted) setState(() => _busy = true);

    try {
      final longSide = _videoSize.width > _videoSize.height
          ? _videoSize.width
          : _videoSize.height;
      var scaleFilter = '';
      _previewScaleX = 1;
      _previewScaleY = 1;
      if (longSide > _kPreviewLongSide) {
        final ratio = _kPreviewLongSide / longSide;
        final w = (_videoSize.width * ratio).round() & ~1;
        final h = (_videoSize.height * ratio).round() & ~1;
        scaleFilter = ' -vf scale=$w:$h:flags=bilinear';
        _previewScaleX = _videoSize.width / w;
        _previewScaleY = _videoSize.height / h;
      }

      final outPath = p.join(workDir.path, 'preview_$token.jpg');
      // `-ss` before `-i` seeks by keyframe first, which is what makes scrubbing
      // a long video feel immediate; `-frames:v 1` stops after the one frame.
      final command =
          '-y -ss ${_playhead.toStringAsFixed(3)} -i "${widget.videoPath}" '
          '-frames:v 1$scaleFilter -q:v 3 "$outPath"';
      final session = await FFmpegKit.execute(command);
      final returnCode = await session.getReturnCode();
      if (!mounted || token != _grabToken) return;

      if (!ReturnCode.isSuccess(returnCode) || !File(outPath).existsSync()) {
        debugPrint('❌ Rim setup: frame grab failed at ${_playhead}s');
        setState(() => _busy = false);
        return;
      }

      final bytes = await File(outPath).readAsBytes();
      try {
        File(outPath).deleteSync();
      } catch (_) {}
      if (!mounted || token != _grabToken) return;

      setState(() {
        _frameBytes = bytes;
        _rims = const [];
      });
      await _detectRims(token: token);
    } catch (e) {
      debugPrint('❌ Rim setup: frame grab error: $e');
      if (mounted && token == _grabToken) setState(() => _busy = false);
    }
  }

  /// Run the detector over the frame on screen and keep the rim boxes, in
  /// native video pixels so a chosen anchor means the same thing to analysis.
  Future<void> _detectRims({int? token}) async {
    final bytes = _frameBytes;
    final yolo = _yolo;
    if (bytes == null || yolo == null) {
      if (mounted) setState(() => _busy = false);
      return;
    }

    try {
      final scaleX = _previewScaleX;
      final scaleY = _previewScaleY;
      final results = await yolo.predict(bytes, confidenceThreshold: 0.25);
      if (!mounted || (token != null && token != _grabToken)) return;

      final rims = <Detection>[];
      final boxes = results['boxes'];
      if (boxes is List) {
        for (final box in boxes) {
          if (box is! Map) continue;
          final confidence = (box['confidence'] ?? 0).toDouble();
          if (confidence < 0.3) continue;
          final label =
              box['class_id']?.toString() ?? box['class']?.toString() ?? '';
          final detection = Detection(
            trackId: rims.length,
            bbox: BoundingBox(
              x1: (box['x1'] ?? 0).toDouble() * scaleX,
              y1: (box['y1'] ?? 0).toDouble() * scaleY,
              x2: (box['x2'] ?? 0).toDouble() * scaleX,
              y2: (box['y2'] ?? 0).toDouble() * scaleY,
            ),
            confidence: confidence,
            timestamp: _playhead,
            label: label,
          );
          if (detection.isRim) rims.add(detection);
        }
      }

      if (!mounted || (token != null && token != _grabToken)) return;
      setState(() {
        _rims = rims;
        _busy = false;
      });
      _autoSelectCenterMostRim();
    } catch (e) {
      debugPrint('❌ Rim setup: detection failed: $e');
      if (mounted) setState(() => _busy = false);
    }
  }

  /// A section still sitting on its default anchor (the frame's middle) snaps
  /// to the centre-most rim once one is detected.
  ///
  /// That is the same hoop analysis would have picked on its own, so nothing
  /// changes behaviourally — but it puts the choice on screen as a concrete
  /// highlighted rim the user can confirm or correct, instead of an invisible
  /// rule. A section the user has already tapped is never overwritten: its
  /// anchor is no longer the frame's middle.
  void _autoSelectCenterMostRim() {
    if (_rims.isEmpty) return;
    final center = Offset(_videoSize.width / 2, _videoSize.height / 2);
    if ((_activeSection.anchor - center).distance > 0.5) return;
    final rim = centerMostRim(_rims, center);
    if (rim == null) return;
    setState(() => _plan = _plan.withAnchor(_activeIndex, rim.center));
  }

  void _onScrub(double seconds) {
    setState(() => _playhead = seconds.clamp(0.0, _durationSeconds));
    _scrubDebounce?.cancel();
    _scrubDebounce = Timer(_kScrubDebounce, _grabFrame);
  }

  void _seekTo(double seconds) {
    _scrubDebounce?.cancel();
    setState(() => _playhead = seconds.clamp(0.0, _durationSeconds));
    _grabFrame();
  }

  /// The detected rim the active section is currently pointing at, if any.
  ///
  /// Null while the chosen hoop is not one of the rims visible in this frame —
  /// which is the state a freshly split section starts in, since it inherits
  /// the hoop from the part of the video it was cut out of.
  Detection? get _selectedRim {
    final anchor = _activeSection.anchor;
    for (final rim in _rims) {
      final rect = rim.bbox.toRect();
      if (rect.inflate(rect.width.abs() * _kTapSlackFactor).contains(anchor)) {
        return rim;
      }
    }
    return null;
  }

  void _onTapPreview(Offset nativePoint) {
    // Snap to a detected rim when the tap is on (or near) one, so the anchor
    // lands on the hoop's centre rather than wherever the finger happened to
    // touch. Taps nowhere near a rim are taken literally — that is how a hoop
    // the detector missed still gets chosen.
    Detection? hit;
    var bestDistance = double.infinity;
    for (final rim in _rims) {
      final rect = rim.bbox.toRect();
      final slack = rect.width.abs() * _kTapSlackFactor;
      if (!rect.inflate(slack).contains(nativePoint)) continue;
      final distance = (rim.center - nativePoint).distance;
      if (distance < bestDistance) {
        bestDistance = distance;
        hit = rim;
      }
    }
    setState(() {
      _plan = _plan.withAnchor(_activeIndex, hit?.center ?? nativePoint);
    });
  }

  void _splitHere() {
    final before = _plan.length;
    final next = _plan.splitAt(_playhead);
    if (next.length == before) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Too close to a section edge to split here'),
        ),
      );
      return;
    }
    setState(() => _plan = next);
  }

  void _deleteActiveSection() {
    if (_plan.length < 2) return;
    setState(() => _plan = _plan.removeSection(_activeIndex));
  }

  static String _formatTime(double seconds) {
    final total = seconds.isFinite ? seconds.round() : 0;
    final m = total ~/ 60;
    final s = total % 60;
    return '$m:${s.toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return Scaffold(
      appBar: AppBar(
        title: const Text('Choose the Rim'),
        actions: [
          TextButton.icon(
            onPressed: _initializing || _error != null
                ? null
                : () => Navigator.pop(context, _plan),
            icon: const Icon(Icons.check),
            label: const Text('Done'),
          ),
        ],
      ),
      body: _initializing
          ? const Center(child: CircularProgressIndicator())
          : _error != null
          ? Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Text(_error!, textAlign: TextAlign.center),
              ),
            )
          : Column(
              children: [
                // A portrait clip would otherwise fill the screen and leave
                // no room for the scrubber and the section list.
                Center(
                  child: ConstrainedBox(
                    constraints: BoxConstraints(
                      maxHeight: MediaQuery.of(context).size.height * 0.45,
                    ),
                    child: _buildPreview(theme),
                  ),
                ),
                _buildScrubber(theme),
                const Divider(height: 1),
                Expanded(child: _buildSectionList(theme)),
              ],
            ),
    );
  }

  Widget _buildPreview(ThemeData theme) {
    final aspect = _videoSize.height == 0
        ? 16 / 9
        : _videoSize.width / _videoSize.height;

    return ColoredBox(
      color: Colors.black,
      child: AspectRatio(
        aspectRatio: aspect,
        child: LayoutBuilder(
          builder: (context, constraints) {
            // The image is stretched to exactly fill this box, so mapping
            // between screen and native video pixels is a plain ratio.
            final scaleX = _videoSize.width / constraints.maxWidth;
            final scaleY = _videoSize.height / constraints.maxHeight;
            return GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTapDown: (details) => _onTapPreview(
                Offset(
                  details.localPosition.dx * scaleX,
                  details.localPosition.dy * scaleY,
                ),
              ),
              child: Stack(
                fit: StackFit.expand,
                children: [
                  if (_frameBytes != null)
                    Image.memory(
                      _frameBytes!,
                      fit: BoxFit.fill,
                      gaplessPlayback: true,
                    ),
                  CustomPaint(
                    painter: _RimPickerPainter(
                      rims: _rims,
                      anchor: _activeSection.anchor,
                      scaleX: scaleX,
                      scaleY: scaleY,
                    ),
                  ),
                  if (_busy)
                    const Align(
                      alignment: Alignment.topRight,
                      child: Padding(
                        padding: EdgeInsets.all(12),
                        child: SizedBox(
                          width: 20,
                          height: 20,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: Colors.white,
                          ),
                        ),
                      ),
                    ),
                  Positioned(
                    left: 8,
                    right: 8,
                    bottom: 8,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 6,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.black.withValues(alpha: 0.55),
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Text(
                        _rims.isEmpty
                            ? _detectorReady
                                  ? 'No rim detected here — tap where the hoop is'
                                  : 'Finding rims…'
                            : _selectedRim == null
                            ? 'Section ${_activeIndex + 1} points at a hoop '
                                  'that isn\'t in this frame — tap the one '
                                  'to use'
                            : 'Tap the hoop you shoot at in section '
                                  '${_activeIndex + 1}',
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                        ),
                        textAlign: TextAlign.center,
                      ),
                    ),
                  ),
                ],
              ),
            );
          },
        ),
      ),
    );
  }

  Widget _buildScrubber(ThemeData theme) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
      child: Column(
        children: [
          Row(
            children: [
              Text(_formatTime(_playhead), style: theme.textTheme.bodySmall),
              Expanded(
                child: SliderTheme(
                  data: SliderTheme.of(context).copyWith(
                    trackHeight: 3,
                    overlayShape: const RoundSliderOverlayShape(
                      overlayRadius: 14,
                    ),
                  ),
                  child: Slider(
                    value: _playhead.clamp(0.0, _durationSeconds),
                    max: _durationSeconds,
                    onChanged: _onScrub,
                    onChangeEnd: (_) {
                      _scrubDebounce?.cancel();
                      _grabFrame();
                    },
                  ),
                ),
              ),
              Text(
                _formatTime(_durationSeconds),
                style: theme.textTheme.bodySmall,
              ),
            ],
          ),
          Row(
            children: [
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: _splitHere,
                  icon: const Icon(Icons.content_cut, size: 18),
                  label: const Text('Split here'),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: _plan.length > 1 ? _deleteActiveSection : null,
                  icon: const Icon(Icons.delete_outline, size: 18),
                  label: const Text('Delete section'),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildSectionList(ThemeData theme) {
    final scheme = theme.colorScheme;
    return ListView.builder(
      padding: const EdgeInsets.symmetric(vertical: 8),
      itemCount: _plan.length,
      itemBuilder: (context, index) {
        final section = _plan.sections[index];
        final isActive = index == _activeIndex;
        final end = section.endSeconds.isFinite
            ? section.endSeconds
            : _durationSeconds;
        return ListTile(
          selected: isActive,
          selectedTileColor: scheme.primary.withValues(alpha: 0.08),
          leading: CircleAvatar(
            radius: 14,
            backgroundColor: isActive
                ? scheme.primary
                : scheme.onSurface.withValues(alpha: 0.12),
            child: Text(
              '${index + 1}',
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.bold,
                color: isActive ? Colors.white : scheme.onSurface,
              ),
            ),
          ),
          title: Text(
            '${_formatTime(section.startSeconds)} – ${_formatTime(end)}',
            style: const TextStyle(fontWeight: FontWeight.w600),
          ),
          subtitle: Text(
            'Rim at ${section.anchor.dx.round()}, '
            '${section.anchor.dy.round()}',
            style: theme.textTheme.bodySmall,
          ),
          trailing: isActive
              ? Icon(Icons.my_location, size: 18, color: scheme.primary)
              : null,
          // Jump to the middle of the section so tapping a row shows a frame
          // that is actually representative of it.
          onTap: () => _seekTo((section.startSeconds + end) / 2),
        );
      },
    );
  }
}

/// Draws the detected rims and the hoop currently chosen for this section.
class _RimPickerPainter extends CustomPainter {
  final List<Detection> rims;
  final Offset anchor;
  final double scaleX;
  final double scaleY;

  const _RimPickerPainter({
    required this.rims,
    required this.anchor,
    required this.scaleX,
    required this.scaleY,
  });

  Offset _toScreen(Offset native) =>
      Offset(native.dx / scaleX, native.dy / scaleY);

  @override
  void paint(Canvas canvas, Size size) {
    final chosen = _toScreen(anchor);

    for (final rim in rims) {
      final rect = Rect.fromPoints(
        _toScreen(Offset(rim.bbox.x1, rim.bbox.y1)),
        _toScreen(Offset(rim.bbox.x2, rim.bbox.y2)),
      );
      // The rim holding the anchor is the selected one — highlight it, and
      // show the others as the alternatives they are.
      final isSelected = rect.inflate(rect.width.abs() * 0.2).contains(chosen);
      final paint = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = isSelected ? 3 : 2
        ..color = isSelected ? Colors.orangeAccent : Colors.white70;
      canvas.drawRRect(
        RRect.fromRectAndRadius(rect, const Radius.circular(6)),
        paint,
      );
      if (isSelected) {
        canvas.drawRRect(
          RRect.fromRectAndRadius(rect, const Radius.circular(6)),
          Paint()..color = Colors.orangeAccent.withValues(alpha: 0.18),
        );
      }
    }

    // Crosshair on the chosen point, so a hand-placed anchor with no rim box
    // around it is still visible.
    final crosshair = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2
      ..color = Colors.orangeAccent;
    canvas.drawCircle(chosen, 10, crosshair);
    canvas.drawLine(
      chosen - const Offset(16, 0),
      chosen + const Offset(16, 0),
      crosshair,
    );
    canvas.drawLine(
      chosen - const Offset(0, 16),
      chosen + const Offset(0, 16),
      crosshair,
    );
  }

  @override
  bool shouldRepaint(_RimPickerPainter old) =>
      old.anchor != anchor ||
      old.rims != rims ||
      old.scaleX != scaleX ||
      old.scaleY != scaleY;
}
