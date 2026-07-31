import 'dart:typed_data';
import 'package:googleapis/calendar/v3.dart' as cal;
import 'calendar_service.dart';
import 'notes_service.dart';
import 'gemini_service.dart';
import 'motor_service.dart';
import 'camera_service.dart';
import 'snapshot_service.dart';
import 'weather_service.dart';

/// Result of handling one command through the app-wide "Ask Octo" bar -
/// tells the caller what happened and which tab (calendar or notes) needs
/// to refresh its list, if any. [data] carries structured extras a domain
/// needs the UI layer to act on (currently just the timer domain, which
/// hands back a set/cancel action for MainTabNavigator to actually
/// perform - a Dart Timer has to live at the widget level, not here).
/// [imageBytes] is set for anything that captured a photo (a snapshot, or
/// a captureToNotes() scan) - a text-only "Saved a snapshot" confirmation
/// gives no way to actually see what got saved without digging through app
/// storage, so the caller can show the real photo instead of just words.
class CommandOutcome {
  final String domain; // 'calendar', 'notes', 'motors', 'vision', 'timer', or 'chat'
  final String message;
  final Map<String, dynamic>? data;
  final Uint8List? imageBytes;

  CommandOutcome({required this.domain, required this.message, this.data, this.imageBytes});
}

/// Single entry point for every free-form voice/text command - calendar,
/// notes, motor/pet-behavior, camera vision, timers, weather, and general
/// chat all funnel through here.
///
/// This used to run a "classify which of six buckets this belongs to" call
/// followed by a bucket-specific "now parse the details" call - two Gemini
/// round-trips, and any request that didn't cleanly fit one of the six
/// buckets got silently forced into the nearest wrong one (or defaulted to
/// "calendar" outright). It's now built on Gemini's own function calling
/// instead: GeminiService.handleCommand() hands the model a live snapshot
/// of today's calendar and current notes plus a list of real capabilities,
/// and the model itself decides whether a request needs one of them or is
/// just something to answer directly - covering every "query" case that
/// used to need its own parse call, and every request that doesn't fit any
/// specific domain at all, which now gets a real conversational answer
/// instead of being forced somewhere it doesn't belong.
class CommandProcessor {
  final CalendarService calendarService;
  final NotesService notesService;
  final GeminiService geminiService;
  final MotorService motorService;
  final CameraService cameraService;
  final SnapshotService snapshotService;
  final WeatherService weatherService;
  // A closure rather than a plain String so a location change in Settings
  // (which doesn't rebuild CommandProcessor) is picked up on the very next
  // weather request instead of needing an app restart to take effect.
  final String Function() weatherLocationProvider;

  CommandProcessor({
    required this.calendarService,
    required this.notesService,
    required this.geminiService,
    required this.motorService,
    required this.cameraService,
    required this.snapshotService,
    required this.weatherService,
    required this.weatherLocationProvider,
  });

  Future<CommandOutcome> handleCommand(String prompt) async {
    // Fetched unconditionally now (both used to be fetched only once their
    // specific domain had already been picked) since the model needs to
    // see what already exists in order to decide anything - including
    // whether a request needs calendar/notes at all. Both are fast local/
    // API reads run in parallel, not Gemini calls, so this is a small fixed
    // cost rather than the kind of latency this app spent real effort
    // trimming elsewhere.
    final results = await Future.wait([
      calendarService.fetchTodayEvents(),
      notesService.fetchNotes(),
    ]);
    final currentEvents = results[0] as List<cal.Event>;
    final currentNotes = results[1] as List<NoteList>;

    final eventSummaries = currentEvents.map((e) => _eventSummary(e)).toList();
    final existingNotesMap = {
      for (final n in currentNotes) n.title: n.items.map((i) => i.title).toList(),
    };

    final result = await geminiService.handleCommand(
      prompt,
      todayEventSummaries: eventSummaries,
      existingNotes: existingNotesMap,
    );

    if (!result.isAction) {
      return CommandOutcome(domain: 'chat', message: result.text ?? "Sorry, I didn't quite catch that.");
    }

    switch (result.functionName) {
      case 'create_calendar_event':
        return _createCalendarEvent(result.args);
      case 'update_event_reminder':
        return _updateEventReminder(result.args, currentEvents);
      case 'delete_calendar_event':
        return _deleteCalendarEvent(result.args, currentEvents);
      case 'create_note':
        return _createNote(result.args);
      case 'append_note_item':
        return _appendNoteItem(result.args, currentNotes);
      case 'check_note_item':
        return _checkNoteItem(result.args, currentNotes);
      case 'delete_note_item':
        return _deleteNoteItem(result.args, currentNotes);
      case 'delete_note':
        return _deleteNote(result.args, currentNotes);
      case 'move_robot':
        return _moveRobot(result.args);
      case 'dance_robot':
        await motorService.dance();
        return CommandOutcome(domain: 'motors', message: "Doing a little dance!");
      case 'stop_robot':
        await motorService.stop();
        return CommandOutcome(domain: 'motors', message: "Stopped.");
      case 'set_timer':
        return _setTimer(result.args);
      case 'cancel_timer':
        return _cancelTimer(result.args);
      case 'take_snapshot':
        return _takeSnapshot();
      case 'answer_visual_question':
        return _answerVisualQuestion(result.args);
      case 'get_weather':
        return _getWeather(result.args);
      default:
        // Shouldn't happen - every declared function has a case above -
        // but a model quirk returning an unrecognized name shouldn't crash
        // the command, just fall back to a plain apology.
        return CommandOutcome(domain: 'chat', message: "Sorry, I'm not sure how to do that.");
    }
  }

  String _eventSummary(cal.Event e) {
    final start = e.start?.dateTime?.toLocal();
    final timeStr = start != null
        ? "${start.hour % 12 == 0 ? 12 : start.hour % 12}:${start.minute.toString().padLeft(2, '0')} ${start.hour >= 12 ? 'PM' : 'AM'}"
        : "all day";
    return 'id=${e.id} | title="${e.summary ?? 'Untitled'}" | time=$timeStr';
  }

  // ==========================================
  // CALENDAR
  // ==========================================

  Future<CommandOutcome> _createCalendarEvent(Map<String, dynamic> args) async {
    final title = (args['title'] ?? '').toString();
    final startIso = args['start_iso']?.toString();
    if (title.isEmpty || startIso == null) {
      throw Exception("Missing required fields for the new event.");
    }
    final endIso = (args['end_iso']?.toString().isNotEmpty ?? false) ? args['end_iso'].toString() : startIso;
    final reminderMinutes = int.tryParse(args['reminder_minutes']?.toString() ?? '') ?? 15;

    await calendarService.insertEvent(
      title: title,
      startIso: startIso,
      endIso: endIso,
      reminderMinutes: reminderMinutes,
      colorId: _priorityColorId(args['priority']?.toString()),
    );

    final startDt = DateTime.parse(startIso);
    final timeStr =
        "${startDt.hour % 12 == 0 ? 12 : startDt.hour % 12}:${startDt.minute.toString().padLeft(2, '0')} ${startDt.hour >= 12 ? 'PM' : 'AM'}";
    return CommandOutcome(domain: 'calendar', message: "Added $title for $timeStr to your calendar.");
  }

  Future<CommandOutcome> _updateEventReminder(Map<String, dynamic> args, List<cal.Event> currentEvents) async {
    final eventId = args['event_id']?.toString();
    final reminderMinutes = int.tryParse(args['reminder_minutes']?.toString() ?? '') ?? 15;
    final matched = eventId != null
        ? currentEvents.firstWhere((e) => e.id == eventId, orElse: () => cal.Event())
        : cal.Event();

    if (matched.id == null) {
      throw Exception("Couldn't find that event to update its reminder.");
    }

    await calendarService.updateEventReminder(eventId: matched.id!, reminderMinutes: reminderMinutes);
    return CommandOutcome(
      domain: 'calendar',
      message: "Reminder for ${matched.summary ?? 'that event'} set to $reminderMinutes minutes before.",
    );
  }

  Future<CommandOutcome> _deleteCalendarEvent(Map<String, dynamic> args, List<cal.Event> currentEvents) async {
    final eventId = args['event_id']?.toString();
    final matched = eventId != null
        ? currentEvents.firstWhere((e) => e.id == eventId, orElse: () => cal.Event())
        : cal.Event();

    if (matched.id == null) {
      throw Exception("Couldn't find that event to delete.");
    }

    final title = matched.summary ?? 'that event';
    await calendarService.deleteEvent(matched.id!);
    return CommandOutcome(domain: 'calendar', message: "Deleted $title from your calendar.");
  }

  /// Google Calendar's own numeric color palette (stable IDs 1-11, same
  /// ones the Calendar web/mobile UI's color picker uses) - "11"/Tomato for
  /// high priority, "8"/Graphite for low, and null (the calendar's own
  /// default color) for medium/unset, so an unremarkable event doesn't get
  /// a color override it doesn't need.
  String? _priorityColorId(String? priority) {
    switch (priority) {
      case 'high':
        return '11'; // Tomato (red)
      case 'low':
        return '8'; // Graphite (gray)
      default:
        return null;
    }
  }

  // ==========================================
  // NOTES
  // ==========================================

  Future<CommandOutcome> _createNote(Map<String, dynamic> args) async {
    final title = (args['title'] ?? 'Note').toString();
    final content = (args['content'] ?? '').toString();
    final priority = NotePriorityTag.fromString(args['priority']?.toString());

    await notesService.createNote(title, firstItem: content, priority: priority, firstItemPriority: priority);
    return CommandOutcome(
      domain: 'notes',
      message: content.isEmpty ? 'Created note "$title".' : 'Created "$title" with "$content".',
    );
  }

  Future<CommandOutcome> _appendNoteItem(Map<String, dynamic> args, List<NoteList> currentNotes) async {
    final title = (args['title'] ?? 'Note').toString();
    final content = (args['content'] ?? '').toString();
    final priority = NotePriorityTag.fromString(args['priority']?.toString());
    final match = _findNoteList(currentNotes, title);

    if (match != null) {
      await notesService.addItem(
        noteId: match.id,
        itemTitle: content.isEmpty ? title : content,
        priority: priority,
      );
      return CommandOutcome(domain: 'notes', message: 'Added "$content" to $title.');
    }
    // The model said "append" but no matching note actually exists yet -
    // create it instead of failing the request outright.
    await notesService.createNote(title, firstItem: content, priority: priority, firstItemPriority: priority);
    return CommandOutcome(domain: 'notes', message: 'Created "$title" with "$content".');
  }

  Future<CommandOutcome> _checkNoteItem(Map<String, dynamic> args, List<NoteList> currentNotes) async {
    final title = (args['title'] ?? '').toString();
    final content = (args['content'] ?? '').toString();
    final match = _findNoteList(currentNotes, title);

    if (match == null) {
      return CommandOutcome(domain: 'notes', message: "I couldn't find a note called $title.");
    }
    final item = _findItem(match, content);
    if (item == null) {
      return CommandOutcome(domain: 'notes', message: 'I couldn\'t find "$content" in $title.');
    }
    // The model omits "checked" for a plain "check off X" request - treat
    // that as checking it ON rather than leaving it ambiguous.
    final checked = args['checked'] != false;
    await notesService.setItemChecked(itemId: item.id, checked: checked);
    return CommandOutcome(
      domain: 'notes',
      message: checked ? 'Checked off "$content" in $title.' : 'Un-checked "$content" in $title.',
    );
  }

  /// Removes one item entirely - distinct from check_note_item, which just
  /// marks it done and leaves it on the list.
  Future<CommandOutcome> _deleteNoteItem(Map<String, dynamic> args, List<NoteList> currentNotes) async {
    final title = (args['title'] ?? '').toString();
    final content = (args['content'] ?? '').toString();
    final match = _findNoteList(currentNotes, title);

    if (match == null) {
      return CommandOutcome(domain: 'notes', message: "I couldn't find a note called $title.");
    }
    final item = _findItem(match, content);
    if (item == null) {
      return CommandOutcome(domain: 'notes', message: 'I couldn\'t find "$content" in $title.');
    }
    await notesService.deleteItem(item.id);
    return CommandOutcome(domain: 'notes', message: 'Removed "$content" from $title.');
  }

  /// Deletes an entire note/list, items and all.
  Future<CommandOutcome> _deleteNote(Map<String, dynamic> args, List<NoteList> currentNotes) async {
    final title = (args['title'] ?? '').toString();
    final match = _findNoteList(currentNotes, title);

    if (match == null) {
      return CommandOutcome(domain: 'notes', message: "I couldn't find a note called $title.");
    }
    await notesService.deleteNote(match.id);
    return CommandOutcome(domain: 'notes', message: 'Deleted "$title".');
  }

  NoteList? _findNoteList(List<NoteList> lists, String title) {
    final lower = title.toLowerCase();
    for (final l in lists) {
      if (l.title.toLowerCase() == lower) return l;
    }
    return null;
  }

  NoteItem? _findItem(NoteList list, String itemTitle) {
    final lower = itemTitle.toLowerCase();
    for (final item in list.items) {
      if (item.title.toLowerCase() == lower) return item;
    }
    return null;
  }

  // ==========================================
  // MOTORS
  // ==========================================

  /// Before driving FORWARD, takes a fresh camera frame and asks Gemini
  /// vision whether it's safe - a table-edge/cliff check, since the robot
  /// has no other way to know it's near a drop-off. Backward movement isn't
  /// gated: the camera faces forward, so it can't see anything behind the
  /// robot to check in the first place.
  Future<CommandOutcome> _moveRobot(Map<String, dynamic> args) async {
    final direction = (args['direction'] ?? 'forward').toString();
    final durationMs = int.tryParse(args['duration_ms']?.toString() ?? '') ?? 600;

    if (direction == 'forward') {
      final frame = await cameraService.captureFrame();
      if (frame == null) {
        return CommandOutcome(
          domain: 'motors',
          message: "I can't see anything right now, so I'll stay put to be safe.",
        );
      }
      final safe = await geminiService.checkEdgeSafety(frame);
      if (!safe) {
        return CommandOutcome(
          domain: 'motors',
          message: "I see a drop-off ahead, so I'm not going to drive forward.",
        );
      }
    }

    await motorService.move(direction: direction, durationMs: durationMs);
    return CommandOutcome(
      domain: 'motors',
      message: direction == 'backward' ? "Backing up." : "On my way!",
    );
  }

  // ==========================================
  // TIMERS
  // ==========================================
  // MainTabNavigator owns the actual Dart Timer(s), since they need to
  // survive independent of any one command's call stack, and it's the only
  // place that actually knows which ones are live - these just pass intent
  // through via CommandOutcome.data, same shape as before this rework.

  Future<CommandOutcome> _setTimer(Map<String, dynamic> args) async {
    final seconds = int.tryParse(args['seconds']?.toString() ?? '') ?? 0;
    final label = (args['label'] ?? '').toString();

    if (seconds <= 0) {
      return CommandOutcome(
        domain: 'timer',
        message: "I didn't catch how long to set the timer for.",
      );
    }

    final minutes = seconds ~/ 60;
    final remSeconds = seconds % 60;
    final durationStr = minutes > 0
        ? "$minutes minute${minutes == 1 ? '' : 's'}${remSeconds > 0 ? ' $remSeconds seconds' : ''}"
        : "$remSeconds seconds";

    return CommandOutcome(
      domain: 'timer',
      message: label.isEmpty ? "Timer set for $durationStr." : "Timer set for $durationStr for $label.",
      data: {'action': 'set', 'seconds': seconds, 'label': label},
    );
  }

  Future<CommandOutcome> _cancelTimer(Map<String, dynamic> args) async {
    final label = (args['label'] ?? '').toString();
    return CommandOutcome(
      domain: 'timer',
      message: 'Canceling the timer.',
      data: {'action': 'cancel', 'label': label},
    );
  }

  // ==========================================
  // VISION
  // ==========================================

  Future<CommandOutcome> _takeSnapshot() async {
    final frame = await cameraService.captureFrame();
    if (frame == null) {
      return CommandOutcome(domain: 'vision', message: "I can't reach my camera right now.");
    }
    final fileName = await snapshotService.saveSnapshot(frame);
    await _logSnapshot(fileName);
    return CommandOutcome(domain: 'vision', message: "Saved a snapshot.", imageBytes: frame);
  }

  Future<CommandOutcome> _answerVisualQuestion(Map<String, dynamic> args) async {
    final question = (args['question'] ?? '').toString();
    final frame = await cameraService.captureFrame();
    if (frame == null) {
      return CommandOutcome(domain: 'vision', message: "I can't reach my camera right now.");
    }
    final answer = await geminiService.answerVisualQuestion(question, frame);
    return CommandOutcome(domain: 'vision', message: answer);
  }

  /// Logs a saved snapshot into a "Snapshots" note/list so there's a record
  /// of it somewhere the user will actually see, rather than a file quietly
  /// sitting in app storage with no reference to it anywhere in the app.
  Future<void> _logSnapshot(String fileName) async {
    final now = DateTime.now();
    final timeStr =
        "${now.hour % 12 == 0 ? 12 : now.hour % 12}:${now.minute.toString().padLeft(2, '0')} ${now.hour >= 12 ? 'PM' : 'AM'}";
    final itemText = 'Snapshot at $timeStr ($fileName)';

    final currentNotes = await notesService.fetchNotes();
    final match = _findNoteList(currentNotes, 'Snapshots');

    if (match != null) {
      await notesService.addItem(noteId: match.id, itemTitle: itemText);
    } else {
      await notesService.createNote('Snapshots', firstItem: itemText);
    }
  }

  /// Manual "take a picture and add it to notes" flow, triggered by the
  /// Camera tab's own capture button rather than a voice/text command - no
  /// routing through Gemini needed since there's no ambiguity about intent
  /// here. Runs Gemini's OCR-style extraction on the photo: if it finds
  /// readable text (a grocery list, a sticky note, a sign), each line
  /// becomes its own checkable item in a note titled from what Gemini
  /// judged the text to be about - appended to an existing note of that
  /// name if one already exists, same matching used elsewhere in this
  /// class for voice-driven note commands. If there's no readable text, it
  /// still saves and logs a plain snapshot (the existing voice "take a
  /// picture" behavior) so tapping the button on an ordinary photo isn't a
  /// dead end.
  Future<CommandOutcome> captureToNotes() async {
    final frame = await cameraService.captureFrame();
    if (frame == null) {
      return CommandOutcome(domain: 'vision', message: "I can't reach my camera right now.");
    }

    final fileName = await snapshotService.saveSnapshot(frame);
    final extracted = await geminiService.extractTextFromImage(frame);

    final hasText = extracted['hasText'] == true;
    final items = (extracted['items'] as List?)
            ?.whereType<String>()
            .map((s) => s.trim())
            .where((s) => s.isNotEmpty)
            .toList() ??
        [];

    if (!hasText || items.isEmpty) {
      await _logSnapshot(fileName);
      return CommandOutcome(
        domain: 'vision',
        message: "Didn't spot any text in that photo, so I just saved it as a snapshot.",
        imageBytes: frame,
      );
    }

    final rawTitle = (extracted['title'] as String?)?.trim() ?? '';
    final noteTitle = rawTitle.isEmpty ? 'Scanned Note' : rawTitle;

    final currentNotes = await notesService.fetchNotes();
    final match = _findNoteList(currentNotes, noteTitle);

    if (match != null) {
      for (final item in items) {
        await notesService.addItem(noteId: match.id, itemTitle: item);
      }
    } else {
      // createNote only takes one initial item, so the rest need the new
      // note's id - which it doesn't hand back - hence the re-fetch below
      // to look it up by the title we just created it with.
      await notesService.createNote(noteTitle, firstItem: items.first);
      if (items.length > 1) {
        final refreshed = await notesService.fetchNotes();
        final created = _findNoteList(refreshed, noteTitle);
        if (created != null) {
          for (final item in items.skip(1)) {
            await notesService.addItem(noteId: created.id, itemTitle: item);
          }
        }
      }
    }

    return CommandOutcome(
      domain: 'notes',
      message: 'Added ${items.length} item${items.length == 1 ? '' : 's'} to "$noteTitle" from that photo.',
      imageBytes: frame,
    );
  }

  // ==========================================
  // WEATHER
  // ==========================================

  Future<CommandOutcome> _getWeather(Map<String, dynamic> args) async {
    final requestedPlace = (args['place'] ?? '').toString().trim();
    final place = requestedPlace.isNotEmpty ? requestedPlace : weatherLocationProvider().trim();

    if (place.isEmpty) {
      return CommandOutcome(
        domain: 'chat',
        message: "I don't know where you are - set a location in Settings, or ask me about a specific city.",
      );
    }

    final conditions = await weatherService.getCurrentConditions(place);
    if (conditions == null) {
      return CommandOutcome(domain: 'chat', message: "I couldn't check the weather right now.");
    }
    return CommandOutcome(domain: 'chat', message: "It's $conditions in $place right now.");
  }
}