import 'dart:async';
import 'dart:math';
import 'dart:typed_data';
import 'package:firebase_database/firebase_database.dart';
import 'package:flutter/material.dart';
import 'package:googleapis/calendar/v3.dart' as cal;
import 'package:shared_preferences/shared_preferences.dart';
import 'stream_tab.dart';
import 'secretary_tab.dart';
import 'notes_tab.dart';
import '../services/calendar_service.dart';
import '../services/notes_service.dart';
import '../services/gemini_service.dart';
import '../services/audio_service.dart';
import '../services/command_processor.dart';
import '../services/wake_word_service.dart';
import '../services/speech_to_text_service.dart';
import '../services/motor_service.dart';
import '../services/camera_service.dart';
import '../services/snapshot_service.dart';
import '../services/weather_service.dart';
import '../services/notification_service.dart';
import '../services/remote_command_service.dart';
import '../theme/app_colors.dart';

/// One turn in the Octo chat transcript. Kept private to this file - it's
/// purely a UI concern, not a domain model anything else needs.
class _ChatMessage {
  final String text;
  final bool isUser;
  final bool isError;
  // Set when this message came from a CommandOutcome that captured a
  // photo (a snapshot, or a captureToNotes() scan) - lets the bubble show
  // the actual picture instead of just a "Saved a snapshot" caption.
  final Uint8List? imageBytes;

  _ChatMessage(this.text, {required this.isUser, this.isError = false, this.imageBytes});
}

/// Pairs a running countdown Timer with the label it was set with (empty
/// string if none), so a later "turn the timer off"/"cancel the pasta
/// timer" can find and stop the right one(s) - a plain Timer has no way to
/// answer "which one are you and what were you for" on its own.
class _CountdownTimer {
  final Timer timer;
  final String label;
  _CountdownTimer(this.timer, this.label);
}

class MainTabNavigator extends StatefulWidget {
  const MainTabNavigator({super.key});

  @override
  State<MainTabNavigator> createState() => _MainTabNavigatorState();
}

class _MainTabNavigatorState extends State<MainTabNavigator> {
  int _currentIndex = 0;
  // Reflects real ESP32 reachability, updated every /status poll below -
  // starts false rather than assuming a connection that hasn't been
  // confirmed yet.
  bool isConnected = false;

  // Editable from Settings > Connection now (persisted via
  // SharedPreferences) instead of being fixed at build time - this is the
  // fallback default used until any saved value is loaded.
  static const String _prefsIpKey = 'octo_esp32_ip';
  static const String _prefsWeatherLocationKey = 'octo_weather_location';
  String esp32Ip = "192.168.1.124";
  // Same Gemini key used throughout the app for command parsing.
  final String _geminiApiKey = '';

  // City/place name for the morning briefing's weather sentence - blank
  // means "skip weather", since there's no reasonable default. Persisted
  // the same way as the robot IP, since re-typing it every launch would be
  // annoying.
  String _weatherLocation = '';
  final WeatherService _weatherService = WeatherService();

  // Lets this widget reach into whichever tab needs to refresh after the
  // global "Ask Octo" chat makes a change, without a shared state package.
  final GlobalKey<SecretaryTabState> _secretaryKey = GlobalKey<SecretaryTabState>();
  final GlobalKey<NotesTabState> _notesKey = GlobalKey<NotesTabState>();

  late final CalendarService _calendarService;
  late AudioService _audioService;
  late CommandProcessor _commandProcessor;
  late WakeWordService _wakeWordService;
  late GeminiService _geminiService;
  late MotorService _motorService;
  late CameraService _cameraService;
  final SpeechToTextService _speechToTextService = SpeechToTextService();
  final SnapshotService _snapshotService = SnapshotService();

  // Backend pair added for push notifications + away-from-home control:
  // RemoteCommandService is handed into MotorService as a fallback path
  // (queues to Realtime Database when the direct local call fails), and
  // NotificationService registers this device for the pushes the
  // scheduled Cloud Function sends (morning briefing, mainly - see
  // octo_backend/functions/index.js).
  final RemoteCommandService _remoteCommandService = RemoteCommandService();
  final NotificationService _notificationService = NotificationService();

  // Everything - wake-word detections and manual mic taps alike - is
  // captured through the ESP32's own mic now, transcribed via Google Cloud
  // Speech-to-Text, and routed through the same pipeline as typed text.
  Timer? _wakeWordTimer;
  bool _isHandlingVoiceCommand = false;

  // Standalone countdown timers scheduled by voice/text ("set a timer for
  // 5 minutes"). Tracked (with their label) so they can be cancelled if the
  // app is disposed mid-countdown, rather than firing a callback on a dead
  // widget - and so a later "turn the timer off"/"cancel the pasta timer"
  // can actually find and stop the right one(s), which plain Dart Timers
  // have no way to do on their own once started.
  final List<_CountdownTimer> _activeCountdownTimers = [];

  // Morning briefing: foreground-only, since it's driven by a Dart Timer
  // rather than a real OS-level scheduled notification (that would need
  // flutter_local_notifications/workmanager + platform setup). Off by
  // default; the user opts in and picks a time from the settings sheet.
  bool _briefingEnabled = false;
  TimeOfDay _briefingTime = const TimeOfDay(hour: 8, minute: 0);
  DateTime? _lastBriefingDate;
  Timer? _briefingCheckTimer;

  // Presence-greeting: lightweight "is someone there" check via the camera,
  // NOT face/name recognition (deliberately out of scope - too heavy for
  // this hardware). Off by default; cooldown keeps it from greeting the
  // same person on every poll.
  bool _greetEnabled = false;
  DateTime? _lastGreetTime;
  // Separate from _lastGreetTime on purpose: that one only updates after a
  // successful greet, so with nobody in frame (the common case) it never
  // gates anything and _checkPresenceGreet() was calling Gemini's vision
  // API on every single 12s poll, all day - easily 5 calls/minute doing
  // nothing but draining the free-tier quota before any real chat request
  // got a turn. This tracks the last *attempt*, greet or not.
  DateTime? _lastPresenceCheckTime;
  Timer? _presenceTimer;

  // Morning health check-in: same foreground-only, once-a-day, DND-gated
  // pattern as the morning briefing above, but asks how you're doing
  // rather than reading off the calendar - its own enabled flag/time/last-
  // fired date so it can run independently (different time, or only one of
  // the two features at all). Not synced to cloud settings, same as
  // greet-visitors above - nothing server-side needs it yet.
  bool _healthCheckupEnabled = false;
  TimeOfDay _healthCheckupTime = const TimeOfDay(hour: 8, minute: 30);
  DateTime? _lastHealthCheckupDate;
  Timer? _healthCheckupTimer;

  // Do Not Disturb: suppresses the two unprompted/proactive behaviors above
  // (morning briefing, greet-visitors) during a chosen window - deliberate
  // wake-word commands still work as normal, since DND is about Octo not
  // speaking up on its own, not about ignoring you. Supports an overnight
  // window (e.g. 10pm-7am) by wrapping past midnight.
  bool _dndEnabled = false;
  TimeOfDay _dndStart = const TimeOfDay(hour: 22, minute: 0);
  TimeOfDay _dndEnd = const TimeOfDay(hour: 7, minute: 0);

  // Freeform chat-tone override mixed into Octo's system prompt (e.g. "keep
  // replies brief and professional"). Blank means the default tone. This
  // and the quick actions below used to be bundled into named "profiles"
  // (Teacher/Chef/Officer); flattened into two plain settings instead,
  // since a handful of knobs didn't really justify a preset-picker on top.
  static const String _prefsPersonaKey = 'octo_persona';
  static const String _prefsQuickActionsKey = 'octo_quick_actions';
  String _persona = '';

  // Tap-to-send shortcut chips shown in the Ask Octo sheet. Fully
  // user-edited (add/remove below in Settings) rather than tied to a
  // preset - every quick action is still just natural language routed
  // through the same CommandProcessor as anything typed by hand.
  List<String> _quickActions = [
    "What's on my calendar today?",
    "Set a timer for 10 minutes",
    "What do you see?",
  ];

  // Lives at this level (not inside the sheet) so the conversation survives
  // closing/reopening the sheet, and so a wake-word reply that arrives while
  // the sheet is closed still shows up next time it's opened. The version
  // counter lets the sheet's transcript re-render live no matter which path
  // (wake word or the sheet's own mic/text) appended the message.
  final List<_ChatMessage> _chatHistory = [];
  final ValueNotifier<int> _chatVersion = ValueNotifier<int>(0);
  final ScrollController _chatScrollController = ScrollController();

  late List<Widget> _pages;

  @override
  void initState() {
    super.initState();
    _calendarService = CalendarService();
    _rebuildConnectionDependentServices();
    _notificationService.initialize();

    _startWakeWordListener();

    // Both checkers run continuously but no-op (skip the network call
    // entirely) while their feature is toggled off in settings, same
    // pattern as the wake-word poll above.
    _briefingCheckTimer = Timer.periodic(const Duration(seconds: 30), (_) => _checkMorningBriefing());
    _presenceTimer = Timer.periodic(const Duration(seconds: 12), (_) => _checkPresenceGreet());
    _healthCheckupTimer = Timer.periodic(const Duration(seconds: 30), (_) => _checkHealthCheckup());

    // Fire-and-forget: if a saved IP or weather location exists from a
    // previous session, swap them in once loaded. Until then the app runs
    // on the defaults above, same as before these settings existed.
    _loadSavedSettings();
  }

  /// (Re)builds every service that's constructed with esp32Ip or the Gemini
  /// API key baked in. Called once at startup, and again any time Settings
  /// > Connection saves a new IP or key, so a change takes effect
  /// immediately instead of requiring an app restart.
  void _rebuildConnectionDependentServices() {
    _audioService = AudioService(esp32Ip: esp32Ip);
    _wakeWordService = WakeWordService(esp32Ip: esp32Ip);
    _motorService = MotorService(esp32Ip: esp32Ip, remoteCommandService: _remoteCommandService);
    _cameraService = CameraService(esp32Ip: esp32Ip);
    _geminiService = GeminiService(apiKey: _geminiApiKey);
    _geminiService.updatePersona(_persona);
    _commandProcessor = CommandProcessor(
      calendarService: _calendarService,
      notesService: NotesService(),
      geminiService: _geminiService,
      motorService: _motorService,
      cameraService: _cameraService,
      snapshotService: _snapshotService,
      weatherService: _weatherService,
      // A closure, not the current value of _weatherLocation - this method
      // only re-runs when Connection settings change, not when Weather
      // settings do, so a plain string here would go stale the moment the
      // user edited their location without also touching the IP/API key.
      weatherLocationProvider: () => _weatherLocation,
    );

    // A fresh ValueKey forces StreamTab to fully re-init (and re-check
    // connectivity) against the new IP rather than just patching the old
    // widget in place. Secretary/Notes keep their existing GlobalKeys so
    // the cross-tab refresh() calls elsewhere still find them.
    _pages = [
      StreamTab(
        key: ValueKey('stream-$esp32Ip'),
        esp32Ip: esp32Ip,
        commandProcessor: _commandProcessor,
        onNoteAdded: () => _notesKey.currentState?.refresh(),
      ),
      SecretaryTab(key: _secretaryKey, esp32Ip: esp32Ip),
      NotesTab(key: _notesKey, geminiService: _geminiService),
    ];
  }

  Future<void> _loadSavedSettings() async {
    final prefs = await SharedPreferences.getInstance();
    final savedIp = prefs.getString(_prefsIpKey);
    final savedWeatherLocation = prefs.getString(_prefsWeatherLocationKey);
    final savedPersona = prefs.getString(_prefsPersonaKey);
    final savedQuickActions = prefs.getStringList(_prefsQuickActionsKey);
    if (!mounted) return;
    if (savedIp == null &&
        savedWeatherLocation == null &&
        savedPersona == null &&
        savedQuickActions == null) {
      return;
    }

    setState(() {
      if (savedIp != null && savedIp.isNotEmpty) esp32Ip = savedIp;
      if (savedWeatherLocation != null) _weatherLocation = savedWeatherLocation;
      if (savedPersona != null) _persona = savedPersona;
      if (savedQuickActions != null) _quickActions = savedQuickActions;
      _rebuildConnectionDependentServices();
    });

    // Briefing/DND aren't persisted locally (see the comment on
    // _briefingEnabled above - they reset to defaults each launch today),
    // but sync whatever the current values are anyway so the Cloud
    // Function's copy doesn't go stale relative to a previous session's
    // settings that got left enabled server-side.
    _syncSettingsToCloud();
  }

  /// Persists the new IP, updates state, and rebuilds the dependent
  /// services so the change is live right away.
  Future<void> _saveConnectionSettings({required String newIp}) async {
    final trimmed = newIp.trim();
    if (trimmed.isEmpty) return;

    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefsIpKey, trimmed);
    if (!mounted) return;

    setState(() {
      esp32Ip = trimmed;
      _rebuildConnectionDependentServices();
    });
  }

  /// Persists the weather location used by the morning briefing. An empty
  /// string is a valid save - it means "stop including weather".
  Future<void> _saveWeatherLocation(String newLocation) async {
    final trimmed = newLocation.trim();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefsWeatherLocationKey, trimmed);
    if (!mounted) return;
    setState(() => _weatherLocation = trimmed);
    _syncSettingsToCloud();
  }

  /// Mirrors the settings the scheduled Cloud Function needs into Realtime
  /// Database, so `checkBriefing` (see octo_backend/functions/index.js) can
  /// replicate the same time + Do-Not-Disturb check server-side and still
  /// send the morning briefing as a push even when this app is closed.
  /// Only the fields that function actually reads get synced - persona,
  /// quick actions, greet-visitors etc. stay local-only since nothing on
  /// the server side needs them right now.
  ///
  /// Times are written as "HH:mm" strings (zero-padded) to match what
  /// index.js parses. This is a best-effort push, not a queued/retried
  /// write - if it fails (e.g. no internet), the next settings change or
  /// app launch will just sync the current values again.
  Future<void> _syncSettingsToCloud() async {
    String fmt(TimeOfDay t) =>
        '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';

    try {
      await FirebaseDatabase.instance.ref('octo_settings/config').set({
        'briefingEnabled': _briefingEnabled,
        'briefingTime': fmt(_briefingTime),
        'dndEnabled': _dndEnabled,
        'dndStart': fmt(_dndStart),
        'dndEnd': fmt(_dndEnd),
        'weatherLocation': _weatherLocation,
      });
    } catch (e) {
      debugPrint("Settings cloud sync failed: $e");
    }
  }

  /// Persists the new persona text and applies it to the live GeminiService
  /// right away (rather than waiting for the next full service rebuild) so
  /// the very next chat message already uses it. An empty string is a
  /// valid save - it means "back to the default tone".
  Future<void> _savePersona(String newPersona) async {
    final trimmed = newPersona.trim();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefsPersonaKey, trimmed);
    if (!mounted) return;
    setState(() => _persona = trimmed);
    _geminiService.updatePersona(_persona);
  }

  Future<void> _addQuickAction(String action) async {
    if (_quickActions.contains(action)) return;
    await _saveQuickActions([..._quickActions, action]);
  }

  Future<void> _removeQuickAction(String action) async {
    await _saveQuickActions(_quickActions.where((a) => a != action).toList());
  }

  Future<void> _saveQuickActions(List<String> updated) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(_prefsQuickActionsKey, updated);
    if (!mounted) return;
    setState(() => _quickActions = updated);
  }

  @override
  void dispose() {
    _wakeWordTimer?.cancel();
    _briefingCheckTimer?.cancel();
    _presenceTimer?.cancel();
    _healthCheckupTimer?.cancel();
    for (final t in _activeCountdownTimers) {
      t.timer.cancel();
    }
    _chatVersion.dispose();
    _chatScrollController.dispose();
    super.dispose();
  }

  /// Speaks + logs a message through the same path used everywhere else,
  /// without needing a fresh access token fetch at every call site.
  Future<void> _speakAndLog(String message) async {
    _appendChatMessage(_ChatMessage(message, isUser: false));
    try {
      final accessToken = await _calendarService.getAccessToken();
      if (accessToken != null) {
        await _audioService.streamAudioToESP32(message, accessToken);
      }
    } catch (e) {
      debugPrint("Speaking message failed: $e");
    }
  }

  /// Starts the countdown for a "set a timer for..." command. Runs entirely
  /// in-app (foreground only) via a plain Dart Timer - closing the app
  /// cancels it, same limitation as the morning briefing below.
  void _scheduleCountdownTimer(Map<String, dynamic> data) {
    final seconds = data['seconds'] as int? ?? 0;
    final label = (data['label'] as String? ?? '').trim();
    if (seconds <= 0) return;

    late final Timer timer;
    timer = Timer(Duration(seconds: seconds), () async {
      _activeCountdownTimers.removeWhere((t) => t.timer == timer);
      if (!mounted) return;
      final message = label.isEmpty ? "Time's up!" : "Time's up for $label!";
      await _motorService.chime();
      await _speakAndLog(message);
    });
    _activeCountdownTimers.add(_CountdownTimer(timer, label));
  }

  /// Cancels running countdown timer(s) for a "turn the timer off"/"cancel
  /// the pasta timer" command. With no label (the common case - "turn the
  /// timer off" when exactly one is running), cancels everything active;
  /// with a label, only cancels timers whose label loosely matches it.
  /// Returns how many were actually cancelled, so the caller can report
  /// what really happened instead of a blind "OK" whether or not anything
  /// was running.
  int _cancelCountdownTimers(String? label) {
    final matches = (label == null || label.isEmpty)
        ? List<_CountdownTimer>.from(_activeCountdownTimers)
        : _activeCountdownTimers
            .where((t) => t.label.toLowerCase().contains(label.toLowerCase()))
            .toList();

    for (final m in matches) {
      m.timer.cancel();
      _activeCountdownTimers.remove(m);
    }
    return matches.length;
  }

  /// Timer commands need a bit more than the generic "show + speak
  /// outcome.message" every other domain gets: setting one has a real side
  /// effect (starting a Dart Timer) only this widget can perform, since it
  /// owns _activeCountdownTimers - and CommandProcessor can't truthfully
  /// report whether a "cancel" request actually found anything to cancel,
  /// since it has no visibility into which timers are actually live. This
  /// performs whichever side effect is needed and returns the message that
  /// should actually be shown/spoken, in place of outcome.message.
  String _applyTimerOutcome(CommandOutcome outcome) {
    final action = outcome.data?['action'] as String? ?? 'set';
    if (action == 'cancel') {
      final label = (outcome.data?['label'] as String? ?? '').trim();
      final canceled = _cancelCountdownTimers(label.isEmpty ? null : label);
      if (canceled == 0) return "There's no timer running to cancel.";
      return canceled == 1 ? "Timer canceled." : "Canceled $canceled timers.";
    }
    if (outcome.data != null) _scheduleCountdownTimer(outcome.data!);
    return outcome.message;
  }

  /// Checked every 30s; only actually does anything once a day, at (or just
  /// after) the user's chosen time, only while enabled in settings, and not
  /// during a Do Not Disturb window (this is exactly the kind of unprompted
  /// proactive chatter DND exists to suppress).
  Future<void> _checkMorningBriefing() async {
    if (!_briefingEnabled || _isQuietHours()) return;
    final now = DateTime.now();

    final alreadyFiredToday = _lastBriefingDate != null &&
        _lastBriefingDate!.year == now.year &&
        _lastBriefingDate!.month == now.month &&
        _lastBriefingDate!.day == now.day;
    if (alreadyFiredToday) return;

    final targetMinutes = _briefingTime.hour * 60 + _briefingTime.minute;
    final nowMinutes = now.hour * 60 + now.minute;
    if (nowMinutes < targetMinutes) return;

    _lastBriefingDate = now;
    try {
      final events = await _calendarService.fetchTodayEvents();
      await _speakAndLog(await _buildBriefingMessage(events));
    } catch (e) {
      debugPrint("Morning briefing failed: $e");
    }
  }

  /// If a weather location is set, fetches current conditions and leads
  /// with them; otherwise (or if the lookup fails) just covers the
  /// calendar, same as before this setting existed.
  Future<String> _buildBriefingMessage(List<cal.Event> events) async {
    String weatherSentence = '';
    if (_weatherLocation.isNotEmpty) {
      final conditions = await _weatherService.getCurrentConditions(_weatherLocation);
      if (conditions != null) weatherSentence = "It's $conditions. ";
    }

    if (events.isEmpty) {
      return "Good morning! ${weatherSentence}Nothing on your calendar today.";
    }
    final lines = events.map((e) {
      final start = e.start?.dateTime?.toLocal();
      final timeStr = start != null
          ? "${start.hour % 12 == 0 ? 12 : start.hour % 12}:${start.minute.toString().padLeft(2, '0')} ${start.hour >= 12 ? 'PM' : 'AM'}"
          : "all day";
      return "${e.summary ?? 'Untitled'} at $timeStr";
    }).join(', ');
    final count = events.length;
    final base =
        "Good morning! ${weatherSentence}You have $count thing${count == 1 ? '' : 's'} on your calendar today: $lines.";
    final stressNote = _stressNoteFor(count);
    return stressNote == null ? base : "$base $stressNote";
  }

  /// A day busier than this many calendar events gets an empathetic add-on
  /// from the sentences below - arbitrary threshold, easy to retune later,
  /// but "more than five things today" reads as genuinely packed rather
  /// than just a normal day.
  static const int _busyDayEventThreshold = 5;

  /// Used by both the morning briefing (which already has today's event
  /// count on hand) and the health check-in (which fetches it specifically
  /// for this) so the same "hey, today looks heavy" acknowledgment shows up
  /// wherever it's relevant, not hardcoded into just one message. Returns
  /// null on a normal day - most days shouldn't get commentary at all.
  String? _stressNoteFor(int eventCount) {
    if (eventCount <= _busyDayEventThreshold) return null;
    const notes = [
      "That's a packed day - make sure to keep stress-free!",
      "Busy one today - remember to take a breather when you can.",
      "Lots on your plate today - don't forget to pace yourself.",
    ];
    return notes[Random().nextInt(notes.length)];
  }

  /// Checked every 30s; same once-a-day/enabled/DND-gated pattern as
  /// _checkMorningBriefing above, just tracked separately so the two
  /// proactive messages don't interfere with each other (different times,
  /// or only one of the two turned on at all).
  Future<void> _checkHealthCheckup() async {
    if (!_healthCheckupEnabled || _isQuietHours()) return;
    final now = DateTime.now();

    final alreadyFiredToday = _lastHealthCheckupDate != null &&
        _lastHealthCheckupDate!.year == now.year &&
        _lastHealthCheckupDate!.month == now.month &&
        _lastHealthCheckupDate!.day == now.day;
    if (alreadyFiredToday) return;

    final targetMinutes = _healthCheckupTime.hour * 60 + _healthCheckupTime.minute;
    final nowMinutes = now.hour * 60 + now.minute;
    if (nowMinutes < targetMinutes) return;

    _lastHealthCheckupDate = now;
    await _speakAndLog(await _buildHealthCheckupMessage());
  }

  /// A handful of phrasings, picked at random rather than cycled in order
  /// (no state worth persisting just to track "which one's next"), so
  /// every morning doesn't sound identical. Answering out loud or in chat
  /// afterward works exactly like any other message - Octo's normal
  /// conversational chat handles the reply, no special parsing needed for
  /// this one, and nothing is logged/stored beyond the chat transcript.
  ///
  /// Also checks today's calendar so a packed day gets the same
  /// stress-aware add-on the morning briefing gets - a busy schedule is
  /// exactly the kind of thing worth surfacing on a "how are you feeling"
  /// check-in. Best-effort: if the calendar lookup fails for any reason,
  /// this still returns the plain question rather than failing the whole
  /// check-in over it.
  Future<String> _buildHealthCheckupMessage() async {
    const prompts = [
      "Morning! How are you feeling today?",
      "Good morning! How'd you sleep, and how are you feeling?",
      "Hey, quick check-in - how are you doing this morning?",
      "Morning! Anything hurting or bothering you today?",
      "Good morning! On a scale of 1 to 10, how are you feeling?",
    ];
    final base = prompts[Random().nextInt(prompts.length)];

    try {
      final events = await _calendarService.fetchTodayEvents();
      final stressNote = _stressNoteFor(events.length);
      if (stressNote != null) return "$base $stressNote";
    } catch (e) {
      debugPrint("Health check-in calendar lookup failed: $e");
    }
    return base;
  }

  /// True while a Do Not Disturb window is active. Handles the overnight
  /// case (e.g. 10pm-7am) by wrapping past midnight; a start/end set to the
  /// exact same time is treated as "never active" rather than "always
  /// active", since a zero-length window has no sensible other meaning.
  bool _isQuietHours() {
    if (!_dndEnabled) return false;
    final now = TimeOfDay.now();
    final nowMinutes = now.hour * 60 + now.minute;
    final startMinutes = _dndStart.hour * 60 + _dndStart.minute;
    final endMinutes = _dndEnd.hour * 60 + _dndEnd.minute;
    if (startMinutes == endMinutes) return false;

    if (startMinutes < endMinutes) {
      return nowMinutes >= startMinutes && nowMinutes < endMinutes;
    }
    return nowMinutes >= startMinutes || nowMinutes < endMinutes;
  }

  /// Checked every 12s; only actually captures a frame while "greet
  /// visitors" is enabled, not during Do Not Disturb, and skips entirely
  /// during a cooldown so the same person sitting there doesn't get
  /// re-greeted on every poll. This is presence detection only - not face
  /// or name recognition.
  Future<void> _checkPresenceGreet() async {
    if (!_greetEnabled || _isHandlingVoiceCommand || _isQuietHours()) return;

    final now = DateTime.now();
    if (_lastGreetTime != null && now.difference(_lastGreetTime!) < const Duration(minutes: 5)) {
      return;
    }
    // Gates the Gemini call itself, not just the greet - without this,
    // "nobody's there" (the common outcome) never updates _lastGreetTime,
    // so this ran unrateLimited on every 12s timer tick, all day.
    if (_lastPresenceCheckTime != null && now.difference(_lastPresenceCheckTime!) < const Duration(seconds: 45)) {
      return;
    }
    _lastPresenceCheckTime = now;

    try {
      final frame = await _cameraService.captureFrame();
      if (frame == null) return;

      final present = await _geminiService.detectPresence(frame);
      if (!present) return;

      _lastGreetTime = now;
      await _motorService.chime();
      await _speakAndLog("Hey there!");
    } catch (e) {
      debugPrint("Presence greet check failed: $e");
    }
  }

  /// Generic "edit one text value" dialog, reused by every settings row
  /// below - returns the new text, or null if cancelled.
  Future<String?> _showEditFieldDialog({
    required BuildContext context,
    required String title,
    required String initialValue,
    String? hintText,
    int maxLines = 1,
  }) {
    final controller = TextEditingController(text: initialValue);
    return showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: AppColors.surface,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: Text(title, style: const TextStyle(color: AppColors.labelPrimary)),
        content: TextField(
          controller: controller,
          autofocus: true,
          maxLines: maxLines,
          style: const TextStyle(color: AppColors.labelPrimary),
          decoration: InputDecoration(
            hintText: hintText,
            hintStyle: const TextStyle(color: AppColors.labelTertiary),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(null),
            child: const Text("Cancel", style: TextStyle(color: AppColors.labelTertiary)),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(controller.text),
            child: const Text("Save", style: TextStyle(color: AppColors.accent)),
          ),
        ],
      ),
    );
  }

  /// A tappable label/value row used for both connection settings - keeps
  /// the IP and API key entries visually consistent without duplicating
  /// the Row/Icon/Text boilerplate twice.
  Widget _buildSettingsRow({
    required IconData icon,
    required String label,
    required String value,
    required VoidCallback onTap,
  }) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(12),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Row(
          children: [
            Icon(icon, size: 18, color: AppColors.labelTertiary),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(label, style: const TextStyle(color: AppColors.labelPrimary, fontSize: 14)),
                  const SizedBox(height: 2),
                  Text(value, style: const TextStyle(color: AppColors.labelTertiary, fontSize: 12)),
                ],
              ),
            ),
            const Icon(Icons.chevron_right_rounded, color: AppColors.labelQuaternary, size: 20),
          ],
        ),
      ),
    );
  }

  /// Settings sheet: connection settings, persona + quick actions, plus the
  /// three foreground-only proactive features (morning briefing, camera
  /// presence greeting, and Do Not Disturb which suppresses both).
  void _showSettingsSheet() {
    showModalBottomSheet(
      context: context,
      backgroundColor: AppColors.surface,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (sheetContext) {
        return StatefulBuilder(
          builder: (sheetContext, setSheetState) {
            // isScrollControlled + a capped height + SingleChildScrollView
            // together let this sheet grow with its content (it's gained a
            // lot of settings) without ever overflowing on smaller screens -
            // it just scrolls instead.
            return ConstrainedBox(
              constraints: BoxConstraints(
                maxHeight: MediaQuery.of(sheetContext).size.height * 0.85,
              ),
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(20, 20, 20, 32),
                child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    "Octo Settings",
                    style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700, color: AppColors.labelPrimary),
                  ),
                  const SizedBox(height: 16),
                  const Text(
                    "Connection",
                    style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: AppColors.labelSecondary),
                  ),
                  _buildSettingsRow(
                    icon: Icons.wifi_rounded,
                    label: "Robot IP address",
                    value: esp32Ip,
                    onTap: () async {
                      final newIp = await _showEditFieldDialog(
                        context: sheetContext,
                        title: "Robot IP address",
                        initialValue: esp32Ip,
                        hintText: "192.168.1.124",
                      );
                      if (newIp != null && newIp.trim().isNotEmpty && newIp.trim() != esp32Ip) {
                        await _saveConnectionSettings(newIp: newIp);
                        setSheetState(() {});
                      }
                    },
                  ),
                  const Divider(color: AppColors.surfaceBorder, height: 24),
                  const Text(
                    "Persona",
                    style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: AppColors.labelSecondary),
                  ),
                  _buildSettingsRow(
                    icon: Icons.chat_bubble_outline_rounded,
                    label: "Chat tone",
                    value: _persona.isEmpty ? "Default - no custom tone set" : _persona,
                    onTap: () async {
                      final newPersona = await _showEditFieldDialog(
                        context: sheetContext,
                        title: "Persona",
                        initialValue: _persona,
                        hintText: "e.g. Keep replies brief and professional, no jokes.",
                        maxLines: 4,
                      );
                      if (newPersona != null && newPersona.trim() != _persona) {
                        await _savePersona(newPersona);
                        setSheetState(() {});
                      }
                    },
                  ),
                  const Divider(color: AppColors.surfaceBorder, height: 24),
                  const Text(
                    "Quick actions",
                    style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: AppColors.labelSecondary),
                  ),
                  const SizedBox(height: 4),
                  const Text(
                    "Shown as tap-to-send shortcuts in the Ask Octo sheet.",
                    style: TextStyle(color: AppColors.labelTertiary, fontSize: 12),
                  ),
                  const SizedBox(height: 10),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      for (final action in _quickActions)
                        InputChip(
                          label: Text(
                            action,
                            style: const TextStyle(fontSize: 12, color: AppColors.labelPrimary),
                          ),
                          backgroundColor: AppColors.surfaceElevated,
                          deleteIconColor: AppColors.labelTertiary,
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(20),
                            side: BorderSide.none,
                          ),
                          onDeleted: () async {
                            await _removeQuickAction(action);
                            setSheetState(() {});
                          },
                        ),
                      ActionChip(
                        avatar: const Icon(Icons.add_rounded, size: 16, color: AppColors.accent),
                        label: const Text("Add", style: TextStyle(fontSize: 12, color: AppColors.accent)),
                        backgroundColor: AppColors.surfaceElevated,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(20),
                          side: BorderSide.none,
                        ),
                        onPressed: () async {
                          final newAction = await _showEditFieldDialog(
                            context: sheetContext,
                            title: "New quick action",
                            initialValue: "",
                            hintText: "e.g. Set a timer for 5 minutes",
                          );
                          if (newAction != null && newAction.trim().isNotEmpty) {
                            await _addQuickAction(newAction.trim());
                            setSheetState(() {});
                          }
                        },
                      ),
                    ],
                  ),
                  const Divider(color: AppColors.surfaceBorder, height: 24),
                  const Text(
                    "All of these only run while the app is open in the foreground.",
                    style: TextStyle(color: AppColors.labelTertiary, fontSize: 12),
                  ),
                  const SizedBox(height: 16),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    activeThumbColor: AppColors.accent,
                    title: const Text("Morning briefing", style: TextStyle(color: AppColors.labelPrimary)),
                    subtitle: Text(
                      "Speaks today's schedule at ${_briefingTime.format(sheetContext)}",
                      style: const TextStyle(color: AppColors.labelTertiary, fontSize: 12),
                    ),
                    value: _briefingEnabled,
                    onChanged: (val) {
                      setSheetState(() => _briefingEnabled = val);
                      setState(() {});
                      _syncSettingsToCloud();
                    },
                  ),
                  if (_briefingEnabled) ...[
                    Align(
                      alignment: Alignment.centerLeft,
                      child: TextButton(
                        onPressed: () async {
                          final picked = await showTimePicker(
                            context: sheetContext,
                            initialTime: _briefingTime,
                          );
                          if (picked != null) {
                            setSheetState(() => _briefingTime = picked);
                            setState(() => _lastBriefingDate = null);
                            _syncSettingsToCloud();
                          }
                        },
                        child: const Text("Change time", style: TextStyle(color: AppColors.accent)),
                      ),
                    ),
                    _buildSettingsRow(
                      icon: Icons.wb_sunny_outlined,
                      label: "Weather location",
                      value: _weatherLocation.isEmpty ? "Not set - weather skipped" : _weatherLocation,
                      onTap: () async {
                        final newLocation = await _showEditFieldDialog(
                          context: sheetContext,
                          title: "Weather location",
                          initialValue: _weatherLocation,
                          hintText: "e.g. San Francisco",
                        );
                        if (newLocation != null && newLocation.trim() != _weatherLocation) {
                          await _saveWeatherLocation(newLocation);
                          setSheetState(() {});
                        }
                      },
                    ),
                  ],
                  const Divider(color: AppColors.surfaceBorder, height: 24),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    activeThumbColor: AppColors.accent,
                    title: const Text("Morning health check-in", style: TextStyle(color: AppColors.labelPrimary)),
                    subtitle: Text(
                      "Asks how you're feeling at ${_healthCheckupTime.format(sheetContext)}",
                      style: const TextStyle(color: AppColors.labelTertiary, fontSize: 12),
                    ),
                    value: _healthCheckupEnabled,
                    onChanged: (val) {
                      setSheetState(() => _healthCheckupEnabled = val);
                      setState(() {});
                    },
                  ),
                  if (_healthCheckupEnabled)
                    Align(
                      alignment: Alignment.centerLeft,
                      child: TextButton(
                        onPressed: () async {
                          final picked = await showTimePicker(
                            context: sheetContext,
                            initialTime: _healthCheckupTime,
                          );
                          if (picked != null) {
                            setSheetState(() => _healthCheckupTime = picked);
                            setState(() => _lastHealthCheckupDate = null);
                          }
                        },
                        child: const Text("Change time", style: TextStyle(color: AppColors.accent)),
                      ),
                    ),
                  const Divider(color: AppColors.surfaceBorder, height: 24),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    activeThumbColor: AppColors.accent,
                    title: const Text("Greet visitors", style: TextStyle(color: AppColors.labelPrimary)),
                    subtitle: const Text(
                      "Says hi when someone shows up on camera (not face recognition, just presence).",
                      style: TextStyle(color: AppColors.labelTertiary, fontSize: 12),
                    ),
                    value: _greetEnabled,
                    onChanged: (val) {
                      setSheetState(() => _greetEnabled = val);
                      setState(() {});
                    },
                  ),
                  const Divider(color: AppColors.surfaceBorder, height: 24),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    activeThumbColor: AppColors.accent,
                    title: const Text("Do Not Disturb", style: TextStyle(color: AppColors.labelPrimary)),
                    subtitle: Text(
                      _dndEnabled
                          ? "Quiet from ${_dndStart.format(sheetContext)} to ${_dndEnd.format(sheetContext)} - wake word still works, just no unprompted briefing/check-ins/greetings."
                          : "Silences the briefing, health check-in, and greetings during a chosen window.",
                      style: const TextStyle(color: AppColors.labelTertiary, fontSize: 12),
                    ),
                    value: _dndEnabled,
                    onChanged: (val) {
                      setSheetState(() => _dndEnabled = val);
                      setState(() {});
                      _syncSettingsToCloud();
                    },
                  ),
                  if (_dndEnabled)
                    Row(
                      children: [
                        TextButton(
                          onPressed: () async {
                            final picked = await showTimePicker(context: sheetContext, initialTime: _dndStart);
                            if (picked != null) {
                              setSheetState(() => _dndStart = picked);
                              setState(() {});
                              _syncSettingsToCloud();
                            }
                          },
                          child: Text("From: ${_dndStart.format(sheetContext)}", style: const TextStyle(color: AppColors.accent)),
                        ),
                        TextButton(
                          onPressed: () async {
                            final picked = await showTimePicker(context: sheetContext, initialTime: _dndEnd);
                            if (picked != null) {
                              setSheetState(() => _dndEnd = picked);
                              setState(() {});
                              _syncSettingsToCloud();
                            }
                          },
                          child: Text("To: ${_dndEnd.format(sheetContext)}", style: const TextStyle(color: AppColors.accent)),
                        ),
                      ],
                    ),
                ],
                ),
              ),
            );
          },
        );
      },
    );
  }

  void _appendChatMessage(_ChatMessage message) {
    if (!mounted) return;
    _chatHistory.add(message);
    _chatVersion.value++;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_chatScrollController.hasClients) return;
      _chatScrollController.animateTo(
        _chatScrollController.position.maxScrollExtent,
        duration: const Duration(milliseconds: 250),
        curve: Curves.easeOut,
      );
    });
  }

  /// Polls the ESP32's /status every 1.5s. This single request drives two
  /// things: the "Connected"/"Offline" badge in the app bar (reachable or
  /// not), and the "hello octo" wake word - which, when heard, means the
  /// ESP32 has already auto-recorded a command waiting at /recording.
  void _startWakeWordListener() {
    _wakeWordTimer = Timer.periodic(const Duration(milliseconds: 1500), (_) async {
      final status = await _wakeWordService.checkStatus();

      if (mounted && status.reachable != isConnected) {
        setState(() => isConnected = status.reachable);
      }

      if (_isHandlingVoiceCommand || !status.wakeWordHeard) return;

      final audio = await _wakeWordService.fetchRecording();
      if (audio != null) {
        _handleVoiceCommand(audio);
      }
    });
  }

  /// Single path for turning raw mic audio into a spoken reply, whether it
  /// came from the wake word or the chat sheet's mic button: transcribe via
  /// Cloud Speech-to-Text, route the text through CommandProcessor exactly
  /// like typed input, refresh whichever tab changed, log both turns to the
  /// chat transcript, and speak the reply back through the ESP32 speaker.
  Future<void> _handleVoiceCommand(Uint8List audioBytes) async {
    if (_isHandlingVoiceCommand) return;
    _isHandlingVoiceCommand = true;

    try {
      final accessToken = await _calendarService.getAccessToken();
      if (accessToken == null) {
        throw Exception("Not signed in to Google.");
      }

      final transcript = await _speechToTextService.transcribe(audioBytes, accessToken);

      if (transcript == null || transcript.trim().isEmpty) {
        const reply = "Sorry, I didn't catch that - try again?";
        _appendChatMessage(_ChatMessage(reply, isUser: false));
        await _audioService.streamAudioToESP32(reply, accessToken);
        return;
      }

      _appendChatMessage(_ChatMessage(transcript, isUser: true));

      final outcome = await _commandProcessor.handleCommand(transcript);

      String spokenMessage = outcome.message;
      if (outcome.domain == 'calendar') {
        _secretaryKey.currentState?.refresh();
      } else if (outcome.domain == 'notes') {
        _notesKey.currentState?.refresh();
      } else if (outcome.domain == 'timer') {
        spokenMessage = _applyTimerOutcome(outcome);
      }

      _appendChatMessage(_ChatMessage(spokenMessage, isUser: false, imageBytes: outcome.imageBytes));
      await _audioService.streamAudioToESP32(spokenMessage, accessToken);
    } catch (e) {
      debugPrint("Voice command failed: $e");
      _appendChatMessage(
        _ChatMessage(
          "Couldn't do that: ${e.toString().replaceAll('Exception: ', '')}",
          isUser: false,
          isError: true,
        ),
      );
    } finally {
      _isHandlingVoiceCommand = false;
    }
  }

  /// The single, app-wide entry point to Octo - a real chat, reachable from
  /// any tab. Typed text and the mic button (which now records through the
  /// ESP32, not the phone) both end up going through the same pipeline as
  /// the wake word above.
  void _showAskOctoSheet() {
    final rootContext = context;
    final TextEditingController controller = TextEditingController();
    bool isProcessing = false;

    showModalBottomSheet(
      context: rootContext,
      backgroundColor: AppColors.surface,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (context) {
        return StatefulBuilder(
          builder: (context, setSheetState) {
            Future<void> submitText(String text) async {
              final trimmed = text.trim();
              if (trimmed.isEmpty || isProcessing) return;

              controller.clear();
              _appendChatMessage(_ChatMessage(trimmed, isUser: true));
              setSheetState(() => isProcessing = true);

              try {
                final outcome = await _commandProcessor.handleCommand(trimmed);

                String spokenMessage = outcome.message;
                if (outcome.domain == 'calendar') {
                  _secretaryKey.currentState?.refresh();
                } else if (outcome.domain == 'notes') {
                  _notesKey.currentState?.refresh();
                } else if (outcome.domain == 'timer') {
                  spokenMessage = _applyTimerOutcome(outcome);
                }

                _appendChatMessage(_ChatMessage(spokenMessage, isUser: false, imageBytes: outcome.imageBytes));

                final accessToken = await _calendarService.getAccessToken();
                if (accessToken != null) {
                  await _audioService.streamAudioToESP32(spokenMessage, accessToken);
                }
              } catch (e) {
                _appendChatMessage(
                  _ChatMessage(
                    "Couldn't do that: ${e.toString().replaceAll('Exception: ', '')}",
                    isUser: false,
                    isError: true,
                  ),
                );
              } finally {
                if (context.mounted) setSheetState(() => isProcessing = false);
              }
            }

            Future<void> recordAndSubmit() async {
              setSheetState(() => isProcessing = true);
              final audio = await _wakeWordService.recordNow();
              if (context.mounted) setSheetState(() => isProcessing = false);

              if (audio == null) {
                _appendChatMessage(
                  _ChatMessage("Couldn't reach Octo's mic.", isUser: false, isError: true),
                );
                return;
              }
              await _handleVoiceCommand(audio);
            }

            return SizedBox(
              height: MediaQuery.of(context).size.height * 0.75,
              child: Padding(
                padding: EdgeInsets.only(
                  left: 20,
                  right: 20,
                  top: 16,
                  bottom: 16 + MediaQuery.of(context).viewInsets.bottom,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Center(
                      child: Container(
                        width: 36,
                        height: 4,
                        decoration: BoxDecoration(
                          color: AppColors.surfaceBorder,
                          borderRadius: BorderRadius.circular(2),
                        ),
                      ),
                    ),
                    const SizedBox(height: 14),
                    const Row(
                      children: [
                        Text('🐙', style: TextStyle(fontSize: 20)),
                        SizedBox(width: 8),
                        Text(
                          "Chat with Octo",
                          style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700, color: AppColors.labelPrimary),
                        ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    const Text(
                      "The mic button records through Octo's own ears, not your phone's.",
                      style: TextStyle(color: AppColors.labelTertiary, fontSize: 12),
                    ),
                    const SizedBox(height: 12),
                    Expanded(
                      child: ValueListenableBuilder<int>(
                        valueListenable: _chatVersion,
                        builder: (context, _, _) {
                          if (_chatHistory.isEmpty) {
                            return const Center(
                              child: Text(
                                "Ask Octo to do something,\nor just say hello.",
                                textAlign: TextAlign.center,
                                style: TextStyle(color: AppColors.labelTertiary, fontSize: 13),
                              ),
                            );
                          }
                          return ListView.builder(
                            controller: _chatScrollController,
                            itemCount: _chatHistory.length,
                            itemBuilder: (context, index) {
                              final msg = _chatHistory[index];
                              return Align(
                                alignment: msg.isUser ? Alignment.centerRight : Alignment.centerLeft,
                                child: Container(
                                  margin: const EdgeInsets.only(bottom: 10),
                                  constraints: BoxConstraints(
                                    maxWidth: MediaQuery.of(context).size.width * 0.75,
                                  ),
                                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                                  decoration: BoxDecoration(
                                    color: msg.isUser
                                        ? AppColors.accent
                                        : (msg.isError
                                            ? AppColors.danger.withValues(alpha: 0.18)
                                            : AppColors.surfaceElevated),
                                    borderRadius: BorderRadius.circular(16),
                                  ),
                                  child: Column(
                                    crossAxisAlignment:
                                        msg.isUser ? CrossAxisAlignment.end : CrossAxisAlignment.start,
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      if (msg.imageBytes != null) ...[
                                        ClipRRect(
                                          borderRadius: BorderRadius.circular(10),
                                          child: Image.memory(
                                            msg.imageBytes!,
                                            width: 180,
                                            fit: BoxFit.cover,
                                          ),
                                        ),
                                        const SizedBox(height: 8),
                                      ],
                                      Text(
                                        msg.text,
                                        style: TextStyle(
                                          color: msg.isUser ? Colors.black : AppColors.labelPrimary,
                                          fontSize: 14,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              );
                            },
                          );
                        },
                      ),
                    ),
                    if (_quickActions.isNotEmpty) ...[
                      const SizedBox(height: 10),
                      SizedBox(
                        height: 34,
                        child: ListView.separated(
                          scrollDirection: Axis.horizontal,
                          itemCount: _quickActions.length,
                          separatorBuilder: (_, _) => const SizedBox(width: 8),
                          itemBuilder: (context, index) {
                            final action = _quickActions[index];
                            return ActionChip(
                              label: Text(
                                action,
                                style: const TextStyle(fontSize: 12, color: AppColors.labelPrimary),
                              ),
                              backgroundColor: AppColors.surfaceElevated,
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(20),
                                side: BorderSide.none,
                              ),
                              onPressed: isProcessing ? null : () => submitText(action),
                            );
                          },
                        ),
                      ),
                    ],
                    const SizedBox(height: 12),
                    TextField(
                      controller: controller,
                      enabled: !isProcessing,
                      onSubmitted: submitText,
                      style: const TextStyle(color: AppColors.labelPrimary),
                      decoration: InputDecoration(
                        hintText: 'Message Octo...',
                        hintStyle: const TextStyle(color: AppColors.labelTertiary, fontSize: 13),
                        filled: true,
                        fillColor: AppColors.surfaceElevated,
                        contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(16),
                          borderSide: BorderSide.none,
                        ),
                        prefixIcon: IconButton(
                          icon: Icon(
                            Icons.mic_none_rounded,
                            color: isProcessing ? AppColors.labelTertiary : AppColors.accent,
                          ),
                          onPressed: isProcessing ? null : recordAndSubmit,
                        ),
                        suffixIcon: isProcessing
                            ? const Padding(
                                padding: EdgeInsets.all(12),
                                child: SizedBox(
                                  width: 20,
                                  height: 20,
                                  child: CircularProgressIndicator(strokeWidth: 2, color: AppColors.accent),
                                ),
                              )
                            : IconButton(
                                icon: const Icon(Icons.arrow_upward_rounded, color: AppColors.accent),
                                onPressed: () => submitText(controller.text),
                              ),
                      ),
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Row(
          children: [
            Text('🐙', style: TextStyle(fontSize: 22)),
            SizedBox(width: 10),
            Text('OCTO'),
          ],
        ),
        actions: [
          Row(
            children: [
              Container(
                width: 8,
                height: 8,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: isConnected ? AppColors.success : AppColors.danger,
                ),
              ),
              const SizedBox(width: 6),
              Text(
                isConnected ? "Connected" : "Offline",
                style: const TextStyle(fontSize: 12, color: AppColors.labelSecondary),
              ),
            ],
          ),
          IconButton(
            icon: const Icon(Icons.tune_rounded, color: AppColors.labelSecondary),
            onPressed: _showSettingsSheet,
          ),
          const SizedBox(width: 8),
        ],
      ),
      body: IndexedStack(
        index: _currentIndex,
        children: _pages,
      ),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: _showAskOctoSheet,
        backgroundColor: AppColors.accent,
        foregroundColor: Colors.black,
        icon: const Icon(Icons.mic_rounded),
        label: const Text("Ask Octo", style: TextStyle(fontWeight: FontWeight.w600)),
      ),
      floatingActionButtonLocation: FloatingActionButtonLocation.centerFloat,
      bottomNavigationBar: NavigationBar(
        selectedIndex: _currentIndex,
        onDestinationSelected: (index) => setState(() => _currentIndex = index),
        destinations: const [
          NavigationDestination(
            icon: Icon(Icons.videocam_outlined),
            selectedIcon: Icon(Icons.videocam_rounded),
            label: 'Camera',
          ),
          NavigationDestination(
            icon: Icon(Icons.calendar_month_outlined),
            selectedIcon: Icon(Icons.calendar_month_rounded),
            label: 'Schedule',
          ),
          NavigationDestination(
            icon: Icon(Icons.note_alt_outlined),
            selectedIcon: Icon(Icons.note_alt_rounded),
            label: 'Notes',
          ),
        ],
      ),
    );
  }
} 