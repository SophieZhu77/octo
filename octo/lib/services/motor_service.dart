import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'remote_command_service.dart';

/// Talks to the ESP32's motor endpoints. The robot has a single L298N
/// channel (2 GPIO pins) - forward/backward/stop only, no turning or
/// spinning in place. "Pet behavior" commands (go forward, back up, dance)
/// are all built from short timed bursts of that one channel.
///
/// Each method tries the direct local HTTP call first (fast, only works
/// on the same WiFi network as the robot). If that call fails or times
/// out and a [RemoteCommandService] was provided, the command is queued
/// in Realtime Database instead, for the ESP32 to pick up next time it
/// polls - this is what lets you control Octo from outside the house, at
/// the cost of a several-second delay instead of near-instant response.
class MotorService {
  final String esp32Ip;
  final RemoteCommandService? remoteCommandService;

  MotorService({required this.esp32Ip, this.remoteCommandService});

  Future<bool> _queueRemotely(String type, {Map<String, dynamic>? payload}) async {
    if (remoteCommandService == null) return false;
    await remoteCommandService!.sendCommand(type, payload: payload);
    return true;
  }

  /// Drives forward or backward for [durationMs] (clamped server-side to
  /// 100-3000ms so a bad value can't leave the motor running unattended).
  Future<bool> move({required String direction, int durationMs = 600}) async {
    try {
      final response = await http
          .post(Uri.parse(
              'http://$esp32Ip/move?direction=$direction&duration_ms=$durationMs'))
          .timeout(const Duration(seconds: 6));
      if (response.statusCode == 200) return true;
    } catch (e) {
      debugPrint('MotorService.move failed locally: $e');
    }
    return _queueRemotely('move', payload: {'direction': direction, 'duration_ms': durationMs});
  }

  /// Little forward/back wiggle - the only "trick" a single-motor-channel
  /// robot can do. Used for "dance"/"good boy" type commands.
  Future<bool> dance() async {
    try {
      final response = await http
          .post(Uri.parse('http://$esp32Ip/dance'))
          .timeout(const Duration(seconds: 6));
      if (response.statusCode == 200) return true;
    } catch (e) {
      debugPrint('MotorService.dance failed locally: $e');
    }
    return _queueRemotely('dance');
  }

  Future<bool> stop() async {
    try {
      final response = await http
          .get(Uri.parse('http://$esp32Ip/stop'))
          .timeout(const Duration(seconds: 4));
      if (response.statusCode == 200) return true;
    } catch (e) {
      debugPrint('MotorService.stop failed locally: $e');
    }
    return _queueRemotely('stop');
  }

  /// Triggers the ESP32's onboard chime tone - used both as wake-word
  /// feedback (firmware-triggered) and on-demand from the app (e.g. a timer
  /// finishing).
  Future<bool> chime() async {
    try {
      final response = await http
          .get(Uri.parse('http://$esp32Ip/chime'))
          .timeout(const Duration(seconds: 6));
      if (response.statusCode == 200) return true;
    } catch (e) {
      debugPrint('MotorService.chime failed locally: $e');
    }
    return _queueRemotely('chime');
  }
}