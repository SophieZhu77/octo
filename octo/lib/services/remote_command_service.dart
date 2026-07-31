import 'package:firebase_database/firebase_database.dart';
import 'package:flutter/foundation.dart';

/// Fallback path for controlling Octo when you're not on the same WiFi
/// network as the robot. MotorService tries the direct local HTTP call
/// first - fast, only works at home - and if that fails or times out,
/// hands the command off here instead, which drops it in a Realtime
/// Database queue. The ESP32 firmware polls that queue whenever it has
/// internet access and isn't mid-command, executes whatever's pending,
/// and deletes it once done.
///
/// Realtime Database instead of Firestore on purpose: the ESP32 side has
/// to do this over a bare HTTPClient with no Firestore SDK, and RTDB's
/// flat REST API (GET the whole node as JSON, PATCH/DELETE by key) is far
/// simpler to parse on a microcontroller than Firestore's structured
/// query format. The Flutter side is equally happy with either, so this
/// picks whichever is easier for the weakest link in the chain.
///
/// This is a queue, not a live channel - there's a poll interval on the
/// firmware side (a few seconds), so remote commands have noticeably more
/// latency than local ones. Fine for "chime" or "come here" from across
/// town, not meant for real-time joystick-style driving.
class RemoteCommandService {
  static const String _commandsPath = 'octo_commands';
  static const String _statusPath = 'octo_device/status';

  Future<void> sendCommand(String type, {Map<String, dynamic>? payload}) async {
    try {
      final ref = FirebaseDatabase.instance.ref(_commandsPath).push();
      await ref.set({
        'type': type,
        'payload': payload ?? {},
        'status': 'pending',
        'createdAt': ServerValue.timestamp,
      });
      debugPrint("Queued remote command: $type");
    } catch (e) {
      debugPrint("Failed to queue remote command: $e");
    }
  }

  /// The ESP32 firmware writes a fresh `lastSeen` timestamp to this path
  /// on every poll cycle - this treats "updated in the last 2 minutes" as
  /// online. Not a hard guarantee the queue will be drained instantly,
  /// just a rough signal for the UI (e.g. graying out remote controls if
  /// Octo hasn't checked in recently).
  Stream<bool> watchOnlineStatus() {
    return FirebaseDatabase.instance.ref(_statusPath).onValue.map((event) {
      final data = event.snapshot.value;
      if (data is! Map) return false;
      final lastSeen = data['lastSeen'];
      if (lastSeen is! int) return false;
      final lastSeenTime = DateTime.fromMillisecondsSinceEpoch(lastSeen);
      return DateTime.now().difference(lastSeenTime) < const Duration(minutes: 2);
    });
  }
}