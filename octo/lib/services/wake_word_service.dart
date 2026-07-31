import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

/// Result of one /status poll: whether the ESP32 answered at all, and
/// whether it just heard "hello octo". Both come from the same request so
/// the app doesn't need a separate ping just to show a connection badge.
class WakeWordStatus {
  final bool reachable;
  final bool wakeWordHeard;

  WakeWordStatus({required this.reachable, required this.wakeWordHeard});
}

/// Talks to the ESP32's mic-related endpoints: the wake-word status flag,
/// and now the actual full-command audio it captures - so the app never
/// needs the phone's own microphone for anything.
class WakeWordService {
  final String esp32Ip;

  WakeWordService({required this.esp32Ip});

  static const String wakeWordLabel = 'hello_octo';

  // checkStatus() polls the ESP32 on a tight timer while the app is open,
  // so this is the biggest beneficiary of connection reuse in the app -
  // the top-level http.get()/http.post() functions open and close a new
  // TCP connection to the ESP32 on every single poll instead of keeping
  // one alive between them.
  final http.Client _client = http.Client();

  /// Polls /status once, reporting both whether the ESP32 is reachable and
  /// whether it just heard "hello octo". `reachable` is false on any
  /// network error or timeout (e.g. the board is off or off the network).
  Future<WakeWordStatus> checkStatus() async {
    try {
      final response = await _client
          .get(Uri.parse('http://$esp32Ip/status'))
          .timeout(const Duration(seconds: 2));

      if (response.statusCode != 200) {
        return WakeWordStatus(reachable: false, wakeWordHeard: false);
      }

      final Map<String, dynamic> data = jsonDecode(response.body);
      final bool triggered = data['triggered'] == true;
      final String word = (data['word'] ?? '').toString();

      return WakeWordStatus(reachable: true, wakeWordHeard: triggered && word == wakeWordLabel);
    } catch (e) {
      debugPrint('ESP32 status check failed: $e');
      return WakeWordStatus(reachable: false, wakeWordHeard: false);
    }
  }

  /// Fetches the audio the ESP32 auto-recorded right after it just heard
  /// "hello octo". Call this once [checkStatus] reports `wakeWordHeard`. Returns
  /// null if nothing is ready (e.g. called too early, or a network hiccup).
  Future<Uint8List?> fetchRecording() async {
    try {
      final response = await _client
          .get(Uri.parse('http://$esp32Ip/recording'))
          .timeout(const Duration(seconds: 10));

      if (response.statusCode != 200 || response.bodyBytes.isEmpty) return null;
      return response.bodyBytes;
    } catch (e) {
      debugPrint('Fetching wake-word recording failed: $e');
      return null;
    }
  }

  /// On-demand recording for the app's manual mic button (not tied to the
  /// wake word). This blocks server-side for the ESP32's fixed recording
  /// window (~5s) and returns the captured audio directly.
  Future<Uint8List?> recordNow() async {
    try {
      final response = await _client
          .post(Uri.parse('http://$esp32Ip/record'))
          .timeout(const Duration(seconds: 15));

      if (response.statusCode != 200 || response.bodyBytes.isEmpty) return null;
      return response.bodyBytes;
    } catch (e) {
      debugPrint('ESP32 recordNow failed: $e');
      return null;
    }
  }
}