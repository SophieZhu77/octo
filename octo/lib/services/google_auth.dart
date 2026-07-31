import 'package:google_sign_in/google_sign_in.dart';

/// Single shared Google Sign-In instance for the whole app.
///
/// CalendarService and NotesService both authenticate through this one
/// instance so the user only goes through the Google consent screen once
/// and gets Calendar + Tasks + Cloud TTS access together, instead of each
/// service spinning up its own GoogleSignIn with its own scopes.
final GoogleSignIn googleSignIn = GoogleSignIn(
  clientId: '470353471803-bcp9eldh32768al5j5hoqcu7vhbv6t72.apps.googleusercontent.com',
  scopes: [
    'https://www.googleapis.com/auth/calendar',
    'https://www.googleapis.com/auth/tasks', // Notes, backed by Google Tasks
    'https://www.googleapis.com/auth/cloud-platform', // Scope required for Cloud TTS
  ],
);