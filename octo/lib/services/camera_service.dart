import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

/// Grabs single still frames from the ESP32's existing /capture endpoint
/// (already used for the MJPEG stream tab's connectivity check). Used for
/// anything that needs one JPEG rather than a live stream: edge-safety
/// checks before driving, visual Q&A, and presence-greeting snapshots.
class CameraService {
  final String esp32Ip;

  CameraService({required this.esp32Ip});

  Future<Uint8List?> captureFrame() async {
    try {
      final response = await http
          .get(Uri.parse('http://$esp32Ip/capture'))
          .timeout(const Duration(seconds: 6));

      if (response.statusCode != 200 || response.bodyBytes.isEmpty) return null;
      return response.bodyBytes;
    } catch (e) {
      debugPrint('CameraService.captureFrame failed: $e');
      return null;
    }
  }
}