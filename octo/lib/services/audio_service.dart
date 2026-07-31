import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

class AudioService {
  final String esp32Ip;

  AudioService({required this.esp32Ip});

  // Reused across calls instead of the top-level http.post() convenience
  // function, which opens a brand new connection (and for the TTS call,
  // a fresh TLS handshake) and tears it down every single time. This
  // method makes two sequential network calls per spoken response (TTS,
  // then the ESP32 POST), so a shared client at least lets the TTS leg
  // keep its connection alive across repeated calls to the same host.
  final http.Client _client = http.Client();

  /// Synthesizes text via Google Cloud TTS using OAuth2 Access Token
  /// and posts raw PCM bytes directly to the ESP32 /play_audio endpoint.
  Future<void> streamAudioToESP32(String textToSpeak, String accessToken) async {
    try {
      const String ttsUrl = "https://texttospeech.googleapis.com/v1/text:synthesize";

      final ttsResponse = await _client.post(
        Uri.parse(ttsUrl),
        headers: {
          'Content-Type': 'application/json',
          'Authorization': 'Bearer $accessToken',
        },
        body: jsonEncode({
          'input': {'text': textToSpeak},
          // Explicit WaveNet voice: same price as the unnamed "Standard"
          // fallback (4M chars free/month, then $4/million) but noticeably
          // more natural-sounding. "F" is a female US English WaveNet
          // voice - swap for any other en-US-Wavenet-* letter if you'd
          // rather have a different voice.
          'voice': {
            'languageCode': 'en-US',
            'name': 'en-US-Wavenet-F',
            'ssmlGender': 'FEMALE',
          },
          'audioConfig': {
            'audioEncoding': 'LINEAR16', // Raw 16-bit PCM format
            'sampleRateHertz': 16000,
          },
        }),
      );

      if (ttsResponse.statusCode == 200) {
        final Map<String, dynamic> data = jsonDecode(ttsResponse.body);
        final Uint8List audioBytes = base64Decode(data['audioContent']);
        // Diagnostic: the ESP32 reported playing only 7 bytes on a real
        // spoken response, which is far too small to be real audio (a
        // proper 16kHz/16-bit clip should be tens of thousands of bytes).
        // Logging the size right after decode narrows down whether TTS
        // itself returned almost nothing, or the bytes got lost somewhere
        // between here and the POST below.
        debugPrint("TTS decoded audio size: ${audioBytes.length} bytes "
            "(textToSpeak length: ${textToSpeak.length} chars)");

        final esp32AudioUrl = Uri.parse("http://$esp32Ip/play_audio");
        // Previously this call's response was never inspected - a POST
        // that merely completed without throwing (e.g. because it hit a
        // wrong/stale IP that still answered something, like a router or
        // captive portal, not necessarily the real ESP32) printed the same
        // "delivered" message as a genuine success. Checking the actual
        // status/body - and giving this an explicit timeout, since it had
        // none before and could otherwise hang far longer than the app's
        // other ESP32 calls before ever failing - makes it possible to
        // tell a real ESP32 round trip apart from a false positive.
        final playResponse = await _client
            .post(
              esp32AudioUrl,
              headers: {'Content-Type': 'application/octet-stream'},
              body: audioBytes,
            )
            .timeout(const Duration(seconds: 10));

        if (playResponse.statusCode == 200) {
          debugPrint("Audio buffer delivered to ESP32 speaker! (${playResponse.body})");
        } else {
          debugPrint(
              "ESP32 /play_audio rejected the request: ${playResponse.statusCode} ${playResponse.body}");
        }
      } else {
        debugPrint("TTS API Error (${ttsResponse.statusCode}): ${ttsResponse.body}");
      }
    } catch (e) {
      debugPrint("Failed to stream audio to ESP32: $e");
    }
  }
}