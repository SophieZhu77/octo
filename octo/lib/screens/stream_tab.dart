import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:flutter_mjpeg/flutter_mjpeg.dart';
import '../services/command_processor.dart';
import '../theme/app_colors.dart';

class StreamTab extends StatefulWidget {
  final String esp32Ip;
  final CommandProcessor commandProcessor;
  // Called after a capture actually changes something in Notes (i.e. text
  // was found and items were added), so MainTabNavigator can refresh the
  // Notes tab the same way it already does after a voice/chat note command
  // - not called for the plain-snapshot fallback, since that doesn't touch
  // anything the Notes tab shows besides the always-there "Snapshots" list,
  // which isn't worth a forced refresh on every single photo.
  final VoidCallback onNoteAdded;

  const StreamTab({
    super.key,
    required this.esp32Ip,
    required this.commandProcessor,
    required this.onNoteAdded,
  });

  @override
  State<StreamTab> createState() => _StreamTabState();
}

class _StreamTabState extends State<StreamTab> {
  bool _isCameraConnected = false;
  bool _isCapturing = false;
  late String _activeStreamUrl;

  @override
  void initState() {
    super.initState();
    _activeStreamUrl = "http://${widget.esp32Ip}:81/stream";
    _checkCameraConnection();
  }

  /// "Take a picture and add it to notes" - the camera tab's own capture
  /// button. Delegates to CommandProcessor.captureToNotes(), which handles
  /// the OCR-vs-plain-snapshot decision; this just shows the result and
  /// refreshes Notes if something was actually added there.
  Future<void> _capture() async {
    if (_isCapturing) return;
    setState(() => _isCapturing = true);

    try {
      final outcome = await widget.commandProcessor.captureToNotes();
      if (outcome.domain == 'notes') widget.onNoteAdded();
      if (mounted) await _showCaptureResult(outcome.message, outcome.imageBytes);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text("Couldn't do that: ${e.toString().replaceAll('Exception: ', '')}")),
        );
      }
    } finally {
      if (mounted) setState(() => _isCapturing = false);
    }
  }

  /// A plain SnackBar can't show a photo, and "Saved a snapshot" as bare
  /// text gives no way to actually see what got captured without digging
  /// through app storage - so this pops up the real photo (when there is
  /// one) alongside the outcome message instead.
  Future<void> _showCaptureResult(String message, Uint8List? imageBytes) {
    return showDialog(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: AppColors.surface,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (imageBytes != null) ...[
              ClipRRect(
                borderRadius: BorderRadius.circular(14),
                child: Image.memory(imageBytes, fit: BoxFit.cover),
              ),
              const SizedBox(height: 14),
            ],
            Text(
              message,
              textAlign: TextAlign.center,
              style: const TextStyle(color: AppColors.labelPrimary, fontSize: 14),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text("Got it", style: TextStyle(color: AppColors.accent)),
          ),
        ],
      ),
    );
  }

  Future<void> _checkCameraConnection() async {
    try {
      final response = await http
          .get(Uri.parse("http://${widget.esp32Ip}/"))
          .timeout(const Duration(seconds: 2));

      if (response.statusCode == 200 && mounted) {
        setState(() {
          _isCameraConnected = true;
          _activeStreamUrl = "http://${widget.esp32Ip}:81/stream";
        });
        return;
      }
    } catch (_) {}

    try {
      final response = await http
          .get(Uri.parse("http://${widget.esp32Ip}/stream"))
          .timeout(const Duration(seconds: 2));

      if (response.statusCode == 200 && mounted) {
        setState(() {
          _isCameraConnected = true;
          _activeStreamUrl = "http://${widget.esp32Ip}/stream";
        });
        return;
      }
    } catch (_) {}

    if (mounted) setState(() => _isCameraConnected = false);
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        if (!_isCameraConnected)
          Container(
            margin: const EdgeInsets.fromLTRB(20, 20, 20, 0),
            padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 16),
            decoration: BoxDecoration(
              color: AppColors.danger.withValues(alpha: 0.16),
              borderRadius: BorderRadius.circular(16),
            ),
            child: Row(
              children: [
                const Icon(Icons.videocam_off_rounded, color: AppColors.danger, size: 20),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    "Camera offline: can't reach http://${widget.esp32Ip}",
                    style: const TextStyle(color: AppColors.labelPrimary, fontSize: 13, fontWeight: FontWeight.w500),
                  ),
                ),
                IconButton(
                  icon: const Icon(Icons.refresh_rounded, color: AppColors.labelPrimary, size: 20),
                  onPressed: _checkCameraConnection,
                ),
              ],
            ),
          ),
        Expanded(
          child: Padding(
            padding: const EdgeInsets.all(20.0),
            // Camera is configured firmware-side at SVGA (800x600, a 4:3
            // frame) whenever PSRAM is present - which it needs to be
            // anyway for this board's audio buffers, so 4:3 is what's
            // actually coming across the wire in practice (falls back to
            // CIF, ~1.35:1, only if PSRAM init failed). Centering an
            // AspectRatio box matching that shape, instead of just letting
            // the Mjpeg widget fill whatever oddly-shaped space the tab
            // layout gives it, means BoxFit.contain never has extra room
            // to pad out with black bars - the stream fills its box edge
            // to edge, same as opening the raw :81/stream URL directly.
            child: Center(
              child: AspectRatio(
                aspectRatio: 4 / 3,
                child: Container(
                  decoration: BoxDecoration(
                    color: AppColors.surface,
                    borderRadius: BorderRadius.circular(24),
                  ),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(24),
                    child: Mjpeg(
                      isLive: true,
                      stream: _activeStreamUrl,
                      timeout: const Duration(seconds: 10),
                      fit: BoxFit.cover,
                      error: (context, error, stack) => const Center(
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Icon(Icons.videocam_off_rounded, color: AppColors.labelTertiary, size: 48),
                            SizedBox(height: 8),
                            Text("Failed to load stream", style: TextStyle(color: AppColors.labelTertiary)),
                          ],
                        ),
                      ),
                      loading: (context) => const Center(
                        child: CircularProgressIndicator(color: AppColors.accent),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
        Padding(
          // Bottom inset large enough to clear the "Ask Octo" FAB
          // (FloatingActionButtonLocation.centerFloat in main_navigation.dart
          // - it floats over the body, on top of whatever's directly behind
          // it, rather than reserving its own space) instead of the plain 20
          // this had before, which put this button right underneath it.
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 100),
          child: SizedBox(
            width: double.infinity,
            child: ElevatedButton.icon(
              onPressed: _isCapturing ? null : _capture,
              style: ElevatedButton.styleFrom(
                backgroundColor: AppColors.accent,
                foregroundColor: Colors.black,
                padding: const EdgeInsets.symmetric(vertical: 14),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
              ),
              icon: _isCapturing
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2, color: Colors.black),
                    )
                  : const Icon(Icons.camera_alt_rounded),
              label: Text(_isCapturing ? "Reading photo..." : "Take Picture -> Notes"),
            ),
          ),
        ),
      ],
    );
  }
}