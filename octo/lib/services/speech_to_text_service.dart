import 'dart:convert';
import 'package:http/http.dart' as http;

/// Transcribes raw PCM audio (captured by the ESP32's own mic) via Google
/// Cloud Speech-to-Text. Uses the same OAuth access token and `cloud-platform`
/// scope already requested for Cloud TTS in CalendarService/AudioService -
/// no separate sign-in or scope needed, just make sure the Cloud
/// Speech-to-Text API is enabled on the same Google Cloud project.
class SpeechToTextService {
  static const String _url = "https://speech.googleapis.com/v1/speech:recognize";

  // Called on every single voice command (wake word or manual mic button) -
  // reused instead of the top-level http.post() convenience function so it
  // isn't paying for a fresh TCP+TLS handshake to Google every time.
  final http.Client _client = http.Client();

  /// [pcm16Bytes] must be mono, 16-bit PCM at 16000Hz - exactly what the
  /// ESP32's /record and /recording endpoints return. Returns null if
  /// nothing recognizable was heard.
  Future<String?> transcribe(List<int> pcm16Bytes, String accessToken) async {
    final response = await _client
        .post(
          Uri.parse(_url),
          headers: {
            'Content-Type': 'application/json',
            'Authorization': 'Bearer $accessToken',
          },
          body: jsonEncode({
            'config': {
              'encoding': 'LINEAR16',
              'sampleRateHertz': 16000,
              'languageCode': 'en-US',
            },
            'audio': {'content': base64Encode(pcm16Bytes)},
          }),
        )
        .timeout(const Duration(seconds: 15));

    if (response.statusCode != 200) {
      throw Exception('Speech-to-Text failed (${response.statusCode}): ${response.body}');
    }

    final Map<String, dynamic> data = jsonDecode(response.body);
    final results = data['results'] as List<dynamic>?;
    if (results == null || results.isEmpty) return null;

    final alternatives = results.first['alternatives'] as List<dynamic>?;
    if (alternatives == null || alternatives.isEmpty) return null;

    return (alternatives.first['transcript'] as String?)?.trim();
  }
}