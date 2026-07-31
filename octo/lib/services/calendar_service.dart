import 'package:googleapis/calendar/v3.dart' as cal;
import 'package:extension_google_sign_in_as_googleapis_auth/extension_google_sign_in_as_googleapis_auth.dart';
import 'google_auth.dart';

class CalendarService {
  /// Retrieves OAuth2 Access Token for authenticating Google Cloud REST API calls
  Future<String?> getAccessToken() async {
    final googleUser = await googleSignIn.signIn();
    if (googleUser == null) return null;

    final auth = await googleUser.authentication;
    return auth.accessToken;
  }

  Future<cal.CalendarApi?> _getCalendarApi() async {
    final googleUser = await googleSignIn.signIn();
    if (googleUser == null) return null;

    final authClient = await googleSignIn.authenticatedClient();
    if (authClient == null) return null;

    return cal.CalendarApi(authClient);
  }

  /// [colorId] is Google Calendar's own per-event color slot (its numeric
  /// palette, "1" through "11") - used here to make AI-judged priority
  /// visible not just in this app but in Google Calendar itself, on any
  /// device. Pass null to leave the event on the calendar's default color
  /// (used for "medium"/unset priority).
  Future<void> insertEvent({
    required String title,
    required String startIso,
    required String endIso,
    required int reminderMinutes,
    String? colorId,
  }) async {
    final calendarApi = await _getCalendarApi();
    // Was previously a silent no-op `return` here - meaning if Google
    // Sign-In failed/expired at exactly this moment, nothing got written to
    // the calendar, but CommandProcessor had no way to know that and told
    // the user "Added X to your calendar" anyway. Throwing here lets that
    // failure actually surface as an error in chat instead of a false
    // success message.
    if (calendarApi == null) {
      throw Exception("Not signed in to Google - couldn't create that event.");
    }

    final startDt = DateTime.parse(startIso);
    final endDt = DateTime.parse(endIso);

    final event = cal.Event(
      summary: title,
      start: cal.EventDateTime(dateTime: startDt.toUtc()),
      end: cal.EventDateTime(dateTime: endDt.toUtc()),
      reminders: cal.EventReminders(
        useDefault: false,
        overrides: [cal.EventReminder(method: 'popup', minutes: reminderMinutes)],
      ),
      colorId: colorId,
    );

    await calendarApi.events.insert(event, "primary");
  }

  /// Updates only the reminder on an already-existing event, leaving its
  /// title/time untouched. Used when the user taps a synced event to change
  /// how many minutes before it they want to be notified.
  Future<void> updateEventReminder({
    required String eventId,
    required int reminderMinutes,
  }) async {
    final calendarApi = await _getCalendarApi();
    if (calendarApi == null) {
      throw Exception("Not signed in to Google - couldn't update that reminder.");
    }

    final patch = cal.Event(
      reminders: cal.EventReminders(
        useDefault: false,
        overrides: [cal.EventReminder(method: 'popup', minutes: reminderMinutes)],
      ),
    );

    await calendarApi.events.patch(patch, "primary", eventId);
  }

  Future<void> deleteEvent(String eventId) async {
    final calendarApi = await _getCalendarApi();
    if (calendarApi == null) {
      throw Exception("Not signed in to Google - couldn't delete that event.");
    }

    await calendarApi.events.delete("primary", eventId);
  }

  Future<List<cal.Event>> fetchTodayEvents() async {
    final calendarApi = await _getCalendarApi();
    if (calendarApi == null) return [];

    final now = DateTime.now();
    final startOfDay = DateTime(now.year, now.month, now.day, 0, 0, 0);
    final endOfDay = DateTime(now.year, now.month, now.day, 23, 59, 59);

    final cal.Events calendarEvents = await calendarApi.events.list(
      "primary",
      timeMin: startOfDay.toUtc(),
      timeMax: endOfDay.toUtc(),
      singleEvents: true,
      orderBy: 'startTime',
    );

    return calendarEvents.items ?? [];
  }
}