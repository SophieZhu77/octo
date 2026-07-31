import 'package:firebase_database/firebase_database.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';

/// Wires up push notifications so the morning briefing, presence greet, and
/// any away-from-home alerts still reach you when the app is backgrounded
/// or fully closed - the on-device Timer.periodic checks in
/// main_navigation.dart only run while the app is alive, so the actual
/// "should I send this?" decision has moved server-side, into a scheduled
/// Cloud Function. This class's only jobs are: ask for permission, register
/// this device's token so that function knows where to send pushes, and
/// handle the notification if it arrives while the app happens to be open.
///
/// Single-user app, so there's no per-user token collection - just one
/// well-known Realtime Database path the Cloud Function reads from.
class NotificationService {
  static const String _tokenPath = 'octo_device/push_token';

  final FirebaseMessaging _messaging = FirebaseMessaging.instance;

  /// Call once on startup, after Firebase.initializeApp(). Requests
  /// permission (iOS prompts the user; Android <13 is granted by default,
  /// 13+ also prompts), registers the current token, and subscribes to
  /// future token refreshes so a rotated token doesn't silently break
  /// pushes.
  Future<void> initialize() async {
    try {
      final settings = await _messaging.requestPermission(
        alert: true,
        badge: true,
        sound: true,
      );
      debugPrint("Notification permission: ${settings.authorizationStatus}");

      await _registerCurrentToken();
      _messaging.onTokenRefresh.listen((_) => _registerCurrentToken());

      FirebaseMessaging.onMessage.listen(_handleForegroundMessage);
    } catch (e) {
      debugPrint("NotificationService init failed: $e");
    }
  }

  Future<void> _registerCurrentToken() async {
    try {
      final token = await _messaging.getToken();
      if (token == null) return;

      await FirebaseDatabase.instance.ref(_tokenPath).set({
        'token': token,
        'updatedAt': ServerValue.timestamp,
      });
      debugPrint("FCM token registered.");
    } catch (e) {
      debugPrint("Failed to register FCM token: $e");
    }
  }

  /// FCM only auto-shows a system notification for background/terminated
  /// messages. While the app is in the foreground you have to do something
  /// with it yourself - this just logs it for now. Pass a callback in if
  /// you want an in-app banner/SnackBar shown when a push lands while
  /// you're already looking at the app.
  void Function(RemoteMessage message)? onForegroundMessage;

  void _handleForegroundMessage(RemoteMessage message) {
    debugPrint("Foreground FCM message: ${message.notification?.title} - ${message.notification?.body}");
    onForegroundMessage?.call(message);
  }
}