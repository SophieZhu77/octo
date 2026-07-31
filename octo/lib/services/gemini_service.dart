import 'dart:convert';
import 'dart:typed_data';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:google_generative_ai/google_generative_ai.dart';
import 'package:http/http.dart' as http;

/// Result of one turn through [GeminiService.handleCommand]: either the
/// model decided to take an action (a named function + its arguments), or
/// it's just replying directly with text - which now covers every "query"
/// case too (calendar, notes) since those are answered straight from the
/// context handleCommand injects, not a dedicated function.
class GeminiCommandResult {
  final String? functionName;
  final Map<String, dynamic> args;
  final String? text;

  GeminiCommandResult.action(this.functionName, this.args) : text = null;
  GeminiCommandResult.reply(String this.text)
      : functionName = null,
        args = const {};

  bool get isAction => functionName != null;
}

class GeminiService {
  final String apiKey;

  GeminiService({required this.apiKey});

  // Every call used to build a brand new GenerativeModel (and, under the
  // hood, a brand new http.Client) from scratch - so every single one paid
  // for a fresh TCP+TLS handshake to Google's servers before the actual
  // request even went out. Reusing one http.Client for the lifetime of
  // this service lets Dart keep the underlying connection alive between
  // calls instead of renegotiating it every time.
  final http.Client _httpClient = http.Client();

  // Two model tiers, not one - this is what actually fixed the "super slow"
  // regression after moving everything to gemini-3.6-flash:
  //
  // Gemini's thinking models (which includes the whole 3.x Flash line,
  // 3.6-flash included - it lists "Thinking: Supported" on its own model
  // card) reason internally before answering by default, spending extra
  // (billed, and time-costing) tokens even on trivial requests unless the
  // caller explicitly turns thinking down. The `google_generative_ai` Dart
  // package (0.4.7) has no thinkingConfig/thinkingLevel field on
  // GenerationConfig at all, so there was no way to dial that back for
  // 3.6-flash from this app - so anything that's really just a plain
  // yes-or-no or fill-in-the-blank task (image analysis, priority
  // classification) stays on the Lite tier, and only the one conversational/
  // command session below - where extra reasoning has a real shot at
  // making replies and action-picking better - uses the smarter model.
  GenerativeModel? _fastModel_;
  GenerativeModel _fastModel() {
    return _fastModel_ ??= GenerativeModel(
      model: _fastModelName,
      apiKey: apiKey,
      httpClient: _httpClient,
    );
  }

  // (History: gemini-2.0-flash -> shut down, limit: 0. gemini-2.5-flash /
  // 2.5-flash-lite -> "no longer available to new users", restricted to
  // accounts that had access before some cutoff. gemini-3.5-flash-lite
  // ended up being the right long-term choice anyway, not just a temporary
  // quota workaround - see the thinking-tier note above.)
  static const String _fastModelName = 'gemini-3.5-flash-lite';
  static const String _smartModelName = 'gemini-3.6-flash';

  // Single persistent, tool-enabled ChatSession that now backs EVERY
  // voice/text command AND general chat - replacing the old
  // classifyDomain() + parse*() two-call pipeline, which could only ever
  // route a request into one of six hardcoded buckets and silently
  // defaulted to "calendar" for anything it didn't recognize. Real
  // capabilities (creating a calendar event, moving the robot, setting a
  // timer, checking the weather, ...) are described to the model as
  // callable functions instead, and it decides for itself whether a
  // request needs one of them or is just something to answer directly -
  // including "queries" (what's on my calendar, read my shopping list)
  // that used to need their own dedicated parse call and now come straight
  // out of the context handleCommand() injects on every turn.
  //
  // Sharing one session between actions and small talk also means real
  // conversational memory across both: "set a timer for 5 minutes" then
  // later "actually cancel that" now has the context to know what "that"
  // refers to, which a stateless classify-then-parse call never could.
  ChatSession? _commandSession;

  // Extra persona text mixed into Octo's system instruction, set by a
  // UserProfile (teacher/chef/officer/custom) so the same command/chat
  // session adapts its tone without any other code needing to change.
  String _personaExtra = '';

  /// Gemini returns a 503 "high demand"/UNAVAILABLE error fairly often at
  /// peak times - the model being temporarily overloaded on Google's end,
  /// not anything wrong here - and it's usually gone within a couple of
  /// seconds. This retries a couple of times with a short, increasing
  /// pause before giving up, instead of failing the user's message on the
  /// first transient blip. Anything that doesn't look like an overload
  /// (bad API key, malformed response, a genuine timeout) rethrows
  /// immediately - retrying those wouldn't help and would just add delay
  /// before showing the real error.
  Future<T> _withOverloadRetry<T>(Future<T> Function() call) async {
    const maxAttempts = 3;
    for (var attempt = 1; attempt <= maxAttempts; attempt++) {
      try {
        return await call();
      } catch (e) {
        final message = e.toString().toLowerCase();
        final looksOverloaded = message.contains('503') ||
            message.contains('unavailable') ||
            message.contains('high demand');
        if (!looksOverloaded || attempt == maxAttempts) rethrow;
        await Future.delayed(Duration(milliseconds: 800 * attempt));
      }
    }
    throw StateError('unreachable');
  }

  /// Swaps in a new persona (e.g. "the user is a teacher..."). Clears the
  /// cached command session so the very next message rebuilds it with the
  /// new system instruction - otherwise the old persona would stick around
  /// for the rest of the session since a ChatSession's instruction is
  /// fixed at creation time. This does lose conversational history on a
  /// persona switch, same trade-off the old chat()-only session had.
  void updatePersona(String personaExtra) {
    _personaExtra = personaExtra;
    _commandSession = null;
  }

  // ==========================================
  // FUNCTION-CALLING TOOL DEFINITIONS
  // ==========================================
  // One declaration per real capability the app has. No "classify the
  // domain" or "query" functions exist on purpose - anything read-only
  // (what's on my calendar, read my shopping list, general chat) is meant
  // to be answered directly from the context handleCommand() injects each
  // turn, not via a function call. get_weather is the one exception to
  // "answer from context" for a read-only request, since live weather
  // isn't (and shouldn't be) fetched and injected on every single turn
  // regardless of relevance - only when actually asked about.
  static final List<FunctionDeclaration> _commandFunctions = [
    FunctionDeclaration(
      'create_calendar_event',
      'Creates a brand new calendar event. Only for a genuinely new event - '
          'if the request is about modifying or removing one of the events '
          'already listed in the current context, use update_event_reminder '
          'or delete_calendar_event instead.',
      Schema.object(properties: {
        'title': Schema.string(description: 'Short event title.'),
        'start_iso': Schema.string(
          description: 'Start date/time as YYYY-MM-DDTHH:mm:ss. If the user '
              'gives a time with no date, use today; if that time has '
              'already passed today, use tomorrow instead.',
        ),
        'end_iso': Schema.string(
          description: 'End date/time as YYYY-MM-DDTHH:mm:ss. Default to '
              'one hour after start_iso if the user didn\'t say how long.',
        ),
        'reminder_minutes': Schema.integer(
          description: 'Minutes before the event to remind - default 15 if unspecified.',
        ),
        'priority': Schema.enumString(
          enumValues: ['high', 'medium', 'low'],
          description: 'Judge from urgency wording - "urgent"/"critical"/'
              '"can\'t miss" = high, "casual"/"whenever"/"tentative" = low, '
              'otherwise medium. Don\'t invent urgency that isn\'t implied.',
        ),
      }, requiredProperties: ['title', 'start_iso']),
    ),
    FunctionDeclaration(
      'update_event_reminder',
      'Changes the reminder time on a calendar event that already exists in '
          'the current context (e.g. "remind me 10 min before my 1pm meeting").',
      Schema.object(properties: {
        'event_id': Schema.string(
          description: 'The exact id of the existing event, copied from the '
              'context above - never invent one.',
        ),
        'reminder_minutes': Schema.integer(description: 'New reminder time in minutes before the event.'),
      }, requiredProperties: ['event_id', 'reminder_minutes']),
    ),
    FunctionDeclaration(
      'delete_calendar_event',
      'Deletes a calendar event that already exists in the current context '
          '(e.g. "cancel my dentist appointment").',
      Schema.object(properties: {
        'event_id': Schema.string(
          description: 'The exact id of the existing event, copied from the '
              'context above - never invent one.',
        ),
      }, requiredProperties: ['event_id']),
    ),
    FunctionDeclaration(
      'create_note',
      'Creates a brand new note or list. Only when no note in the current '
          'context already matches what the user means - if one does, use '
          'append_note_item instead.',
      Schema.object(properties: {
        'title': Schema.string(description: 'Short title for the new note/list.'),
        'content': Schema.string(
          description: 'Initial item/line for the note - empty string if the '
              'user just wants a bare title with nothing in it yet.',
        ),
        'priority': Schema.enumString(
          enumValues: ['high', 'medium', 'low'],
          description: 'Judge from urgency wording in the request, default medium.',
        ),
      }, requiredProperties: ['title']),
    ),
    FunctionDeclaration(
      'append_note_item',
      'Adds one new item to a note/list that already exists in the current '
          'context (e.g. "add milk to my shopping list").',
      Schema.object(properties: {
        'title': Schema.string(
          description: 'The exact existing note title from the context above '
              'that this item should be added to.',
        ),
        'content': Schema.string(description: 'The item text to add.'),
        'priority': Schema.enumString(
          enumValues: ['high', 'medium', 'low'],
          description: 'Judge from urgency wording in the request, default medium.',
        ),
      }, requiredProperties: ['title', 'content']),
    ),
    FunctionDeclaration(
      'check_note_item',
      'Checks an existing item off (or explicitly back on) in a note that '
          'already exists in the current context - this is a reversible '
          '"done" marker, NOT deletion. Use for "check off X", "I\'m '
          'finished with X", "I\'m done with X", "mark X complete". If the '
          'user actually wants the item gone entirely, use '
          'delete_note_item instead.',
      Schema.object(properties: {
        'title': Schema.string(description: 'The exact existing note title from the context above.'),
        'content': Schema.string(description: 'The exact existing item text to check, from the context above.'),
        'checked': Schema.boolean(
          description: 'true to check it off, false to un-check it. Default true for a plain "check off X".',
        ),
      }, requiredProperties: ['title', 'content']),
    ),
    FunctionDeclaration(
      'delete_note_item',
      'Permanently removes one item from a note/list that already exists in '
          'the current context - not just checking it off. Use for "delete '
          'X from my list", "remove X", "get rid of X".',
      Schema.object(properties: {
        'title': Schema.string(description: 'The exact existing note title from the context above.'),
        'content': Schema.string(description: 'The exact existing item text to remove, from the context above.'),
      }, requiredProperties: ['title', 'content']),
    ),
    FunctionDeclaration(
      'delete_note',
      'Permanently deletes an entire note/list, including all of its items, '
          'that already exists in the current context. Use for "delete my '
          'shopping list", "remove the pasta note", "get rid of that list '
          'entirely" - anything targeting the WHOLE note/list, not one item '
          'in it.',
      Schema.object(properties: {
        'title': Schema.string(description: 'The exact existing note title from the context above.'),
      }, requiredProperties: ['title']),
    ),
    FunctionDeclaration(
      'move_robot',
      'Drives the robot\'s wheels. This is a pet robot with a SINGLE motor '
          'channel - it can only go straight forward or straight backward, '
          'nothing directional like turning or spinning in place. If asked '
          'to turn, spin, or go left/right, do NOT call this - just explain '
          'the robot can\'t do that.',
      Schema.object(properties: {
        'direction': Schema.enumString(enumValues: ['forward', 'backward']),
        'duration_ms': Schema.integer(
          description: 'How long to drive, in milliseconds - default 600 if unspecified, max 3000.',
        ),
      }, requiredProperties: ['direction']),
    ),
    FunctionDeclaration(
      'dance_robot',
      'Plays a scripted forward/backward wiggle for playful/trick requests like "dance", "wiggle", "good boy".',
      null,
    ),
    FunctionDeclaration(
      'stop_robot',
      'Immediately stops the robot\'s wheels - "stop", "stay", "freeze".',
      null,
    ),
    FunctionDeclaration(
      'set_timer',
      'Starts a new countdown timer.',
      Schema.object(properties: {
        'seconds': Schema.integer(description: 'Duration in whole seconds.'),
        'label': Schema.string(
          description: 'Short label for what it\'s for, e.g. "pasta" - empty string if unspecified.',
        ),
      }, requiredProperties: ['seconds']),
    ),
    FunctionDeclaration(
      'cancel_timer',
      'Cancels a countdown timer that\'s currently running ("turn the timer off", "cancel the pasta timer", "stop it").',
      Schema.object(properties: {
        'label': Schema.string(
          description: 'Label to match if the user mentioned one (e.g. "pasta") - '
              'empty string for a generic cancel, which cancels whatever is running.',
        ),
      }, requiredProperties: []),
    ),
    FunctionDeclaration(
      'take_snapshot',
      'Takes a photo with the robot\'s camera and saves it - "take a picture", "snapshot", "save a photo".',
      null,
    ),
    FunctionDeclaration(
      'answer_visual_question',
      'Looks through the robot\'s camera right now to answer a question about '
          'what it currently sees - "what do you see", "what color is this", '
          '"is anyone there", "what am I holding". Requires an actual fresh '
          'look through the camera, so always call this for these rather '
          'than guessing.',
      Schema.object(properties: {
        'question': Schema.string(description: 'The user\'s question, as asked.'),
      }, requiredProperties: ['question']),
    ),
    FunctionDeclaration(
      'get_weather',
      'Looks up real current weather conditions. Always call this for any '
          'weather question rather than guessing - you have no other way to '
          'know real-time weather.',
      Schema.object(properties: {
        'place': Schema.string(
          description: 'City/place name if the user mentioned one - empty '
              'string to use the app\'s configured default location.',
        ),
      }, requiredProperties: []),
    ),
  ];

  String _systemInstructionText() => 'You are Octo, a small friendly desktop pet robot. You have a '
      'camera, a microphone, a speaker, and wheels, and you sit on '
      "someone's table watching that you don't roll off the edge. Keep "
      'your replies short and warm - one or two sentences - since you '
      'speak them out loud through a small speaker rather than displaying '
      'text.\n\n'
      'Every message you receive starts with a block of live context '
      "(current date/time, today's calendar events, current notes) that "
      "isn't something the user actually said - use it to answer "
      'questions directly (what\'s on my calendar, read my shopping list, '
      'what time is it) without needing to call a function for those. '
      'Only call a function when the request actually needs a real action '
      'or real-time data you don\'t already have (like weather). If '
      "nothing above or in your own knowledge answers the request and no "
      "function fits either, just say so plainly rather than guessing."
      '${_personaExtra.isEmpty ? '' : '\n\n$_personaExtra'}';

  /// Single entry point for every voice/text command and general chat - see
  /// the _commandSession field comment above for why this replaced the old
  /// classifyDomain()+parse*() pipeline. [todayEventSummaries] and
  /// [existingNotes] are pre-formatted (by CommandProcessor, which owns the
  /// actual Calendar/Notes services) rather than raw model objects, so this
  /// class doesn't need to depend on their types - same convention the old
  /// parseEventCommand/parseNoteCommand used.
  Future<GeminiCommandResult> handleCommand(
    String prompt, {
    required List<String> todayEventSummaries,
    required Map<String, List<String>> existingNotes,
  }) async {
    if (apiKey.isEmpty || apiKey.startsWith('YOUR_')) {
      throw Exception("Please set a valid Gemini API key.");
    }

    _commandSession ??= GenerativeModel(
      model: _smartModelName,
      apiKey: apiKey,
      httpClient: _httpClient,
      tools: [Tool(functionDeclarations: _commandFunctions)],
      systemInstruction: Content.system(_systemInstructionText()),
    ).startChat();

    final now = DateTime.now();
    final timeStr = "${now.hour % 12 == 0 ? 12 : now.hour % 12}:${now.minute.toString().padLeft(2, '0')} "
        "${now.hour >= 12 ? 'PM' : 'AM'}";
    final eventsBlock =
        todayEventSummaries.isEmpty ? "(nothing on the calendar today)" : todayEventSummaries.map((e) => '- $e').join('\n');
    final notesBlock = existingNotes.isEmpty
        ? "(no notes yet)"
        : existingNotes.entries.map((e) {
            final items = e.value.isEmpty ? '(no items yet)' : e.value.join(', ');
            return '- ${e.key}: $items';
          }).join('\n');

    final stamped = '''
    (context - not something the user said, just live info for you to use:
    current date/time: ${now.month}/${now.day}/${now.year}, $timeStr
    today's calendar events:
    $eventsBlock
    current notes:
    $notesBlock
    )

    $prompt
    ''';

    final response = await _withOverloadRetry(
      () => _commandSession!.sendMessage(Content.text(stamped)).timeout(const Duration(seconds: 20)),
    );

    final calls = response.functionCalls.toList();
    if (calls.isNotEmpty) {
      // Only ever act on the first call - none of these capabilities are
      // designed to be chained in one turn (e.g. "set a timer and dance"
      // is vanishingly rare for this app), and handling just one keeps the
      // execution side simple and predictable.
      final call = calls.first;
      return GeminiCommandResult.action(call.name, call.args);
    }
    return GeminiCommandResult.reply(response.text?.trim() ?? "Sorry, I didn't quite catch that.");
  }

  /// Standalone priority classifier for items added directly through the
  /// Notes tab's own "Add item" field, which doesn't go through the command
  /// session at all (no voice/chat command involved) - this is what lets
  /// manually-typed items get the same AI-assigned priority as ones added
  /// by voice/chat, instead of only working for one entry path.
  Future<String> classifyPriority(String itemText) async {
    final systemPrompt = '''
    To-do item: "$itemText"

    Judge how urgent this item sounds, based only on its wording (things
    like "urgent"/"ASAP"/"important"/a near-term deadline suggest "high";
    "sometime"/"eventually"/"no rush"/"low priority" suggest "low"; anything
    without a clear urgency signal is "medium" - don't invent urgency that
    isn't implied by the wording).

    Return strictly raw JSON with NO backticks and NO markdown:
    { "priority": "high" or "medium" or "low" }
    ''';

    final data = await _generateJson(systemPrompt);
    final priority = data['priority']?.toString();
    const valid = {'high', 'medium', 'low'};
    return valid.contains(priority) ? priority! : 'medium';
  }

  /// General-purpose image analysis: sends one JPEG frame from the robot's
  /// camera to Gemini's vision model along with any instruction/question,
  /// and returns its raw text reply. Shared by the edge-safety check and
  /// visual Q&A below.
  Future<String> analyzeImage(String instructionPrompt, Uint8List jpegBytes) async {
    if (apiKey.isEmpty || apiKey.startsWith('YOUR_')) {
      throw Exception("Please set a valid Gemini API key.");
    }

    final model = _fastModel();

    // Also worth retrying on overload here specifically: checkEdgeSafety
    // calls this before every forward movement and treats a failure as
    // "unsafe, don't move" - a transient 503 shouldn't leave the robot
    // permanently refusing to drive until the user retries manually.
    final response = await _withOverloadRetry(
      () => model.generateContent([
        Content.multi([
          TextPart(instructionPrompt),
          DataPart('image/jpeg', jpegBytes),
        ]),
      ]).timeout(const Duration(seconds: 15)),
    );

    return response.text?.trim() ?? '';
  }

  /// Safety gate checked right before any motor movement: looks at the
  /// current camera frame and decides whether driving forward risks the
  /// robot going off a table edge or other drop-off. Errs toward "unsafe"
  /// if the answer is at all unclear, since the cost of a false "safe" is
  /// the robot falling off a table.
  Future<bool> checkEdgeSafety(Uint8List jpegBytes) async {
    const instruction = '''
    You are the safety check for a small desktop pet robot about to drive
    forward. Look at this camera frame, taken from the robot's own
    front-facing camera at table height.

    Is there a visible table edge, drop-off, staircase, or any other ledge
    close in front of the robot that it would fall off if it drove forward
    right now? If you are at all unsure, or the image is unclear/too dark to
    tell, answer unsafe.

    Return strictly raw JSON with NO backticks and NO markdown:
    { "safe": true or false, "reason": "short String explanation" }
    ''';

    try {
      final raw = await analyzeImage(instruction, jpegBytes);
      final cleaned = raw.replaceAll('```json', '').replaceAll('```', '').trim();
      final data = jsonDecode(cleaned.isEmpty ? '{}' : cleaned);
      return data['safe'] == true;
    } catch (e) {
      // Any parsing/network failure is treated as unsafe - fail closed.
      return false;
    }
  }

  /// Answers a free-form question about what the robot's camera currently
  /// sees (e.g. "what color is this", "what am I holding", "is anyone
  /// there"). Kept short and spoken-friendly since it's read aloud.
  Future<String> answerVisualQuestion(String question, Uint8List jpegBytes) async {
    final instruction = '''
    You are Octo, a small friendly desktop pet robot answering a question
    about what your camera currently sees. Question: "$question"

    Look at the attached camera frame and answer directly and briefly - one
    or two sentences, since this is spoken aloud through a small speaker.
    ''';

    final answer = await analyzeImage(instruction, jpegBytes);
    return answer.isEmpty ? "I can't quite tell from here." : answer;
  }

  /// OCR-style extraction for the "take a picture and add it to notes"
  /// camera-tab flow: reads whatever text is visible in the frame (a
  /// handwritten grocery list, a sign, a sticky note, a label) and splits
  /// it into individual line items suitable for a checklist, rather than
  /// just transcribing it as one paragraph. Gemini's vision model already
  /// reads text directly out of an image - no separate OCR API/library
  /// needed. [hasText] comes back false for a photo of a person, a room, an
  /// object with no writing on it, etc., so the caller can fall back to
  /// just saving the photo instead of creating a useless empty note.
  Future<Map<String, dynamic>> extractTextFromImage(Uint8List jpegBytes) async {
    const instruction = '''
    Look at this photo. Determine whether it contains any readable text -
    handwriting, printed text, a sign, a label, a list, etc.

    If it does, extract it as a list of short line items (e.g. each grocery
    item, each to-do line, each row of a list) - split by line/bullet the
    way the text is actually laid out in the photo, not by sentence. Also
    give the whole thing a short title guessing what kind of list/text it
    is (e.g. "Grocery List", "To-Do List", "Recipe") - "Scanned Note" if you
    can't tell.

    If there's no readable text at all, return hasText: false with empty
    values for the rest - don't invent text that isn't there.

    Return strictly raw JSON with NO backticks and NO markdown:
    { "hasText": true or false, "title": "String", "items": ["String", ...] }
    ''';

    try {
      final raw = await analyzeImage(instruction, jpegBytes);
      final cleaned = raw.replaceAll('```json', '').replaceAll('```', '').trim();
      final data = jsonDecode(cleaned.isEmpty ? '{}' : cleaned);
      if (data is! Map<String, dynamic>) {
        debugPrint("extractTextFromImage: response wasn't a JSON object: $raw");
        return {'hasText': false};
      }
      return data;
    } catch (e) {
      // The caller already has a plain-snapshot fallback for "couldn't
      // read text from this photo", so this doesn't rethrow - but it's
      // logged rather than silently swallowed, since a genuine parse/
      // network/timeout failure here looks IDENTICAL to the user as a
      // real "no text found" (both end up showing the same "Didn't spot
      // any text" message), which made an actual bug indistinguishable
      // from expected behavior the first time this happened.
      debugPrint("extractTextFromImage failed: $e");
      return {'hasText': false};
    }
  }

  /// Lightweight presence check for the "greet visitors" feature - just
  /// "is a person visible in this frame", nothing more. Deliberately NOT
  /// face or name recognition (too heavy for this hardware and out of
  /// scope); this only ever decides whether to say a generic "hey there!".
  Future<bool> detectPresence(Uint8List jpegBytes) async {
    const instruction = '''
    Look at this camera frame from a small desktop pet robot sitting on a
    table. Is there a person clearly visible in the frame, close enough
    that the robot should notice them (e.g. someone sitting down, walking
    up, or looking at the robot)? Do not try to identify who they are -
    just whether a person is present.

    Return strictly raw JSON with NO backticks and NO markdown:
    { "personPresent": true or false }
    ''';

    try {
      final raw = await analyzeImage(instruction, jpegBytes);
      final cleaned = raw.replaceAll('```json', '').replaceAll('```', '').trim();
      final data = jsonDecode(cleaned.isEmpty ? '{}' : cleaned);
      return data['personPresent'] == true;
    } catch (e) {
      return false;
    }
  }

  Future<Map<String, dynamic>> _generateJson(String systemPrompt) async {
    if (apiKey.isEmpty || apiKey.startsWith('YOUR_')) {
      throw Exception("Please set a valid Gemini API key.");
    }

    final model = _fastModel();

    final response = await _withOverloadRetry(
      () => model.generateContent([Content.text(systemPrompt)]).timeout(const Duration(seconds: 20)),
    );

    final rawText = response.text?.replaceAll('```json', '').replaceAll('```', '').trim() ?? '{}';
    return jsonDecode(rawText);
  }
}