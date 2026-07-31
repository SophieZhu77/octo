import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

/// Current-weather lookup via Open-Meteo - free, keyless, no account
/// needed, which is why it was picked over something like OpenWeatherMap
/// (avoids asking the user for yet another API key just for the morning
/// briefing). Two calls: geocode the place name to coordinates, then fetch
/// current conditions for those coordinates.
class WeatherService {
  static const String _geocodeUrl = 'https://geocoding-api.open-meteo.com/v1/search';
  static const String _forecastUrl = 'https://api.open-meteo.com/v1/forecast';

  /// WMO weather codes -> short spoken description. Covers the common
  /// cases; see https://open-meteo.com/en/docs for the full table.
  static const Map<int, String> _codeDescriptions = {
    0: 'clear skies',
    1: 'mostly clear',
    2: 'partly cloudy',
    3: 'overcast',
    45: 'foggy',
    48: 'foggy',
    51: 'light drizzle',
    53: 'drizzle',
    55: 'heavy drizzle',
    56: 'freezing drizzle',
    57: 'freezing drizzle',
    61: 'light rain',
    63: 'rain',
    65: 'heavy rain',
    66: 'freezing rain',
    67: 'freezing rain',
    71: 'light snow',
    73: 'snow',
    75: 'heavy snow',
    77: 'snow grains',
    80: 'rain showers',
    81: 'rain showers',
    82: 'heavy rain showers',
    85: 'snow showers',
    86: 'heavy snow showers',
    95: 'thunderstorms',
    96: 'thunderstorms with hail',
    99: 'thunderstorms with hail',
  };

  /// Returns something like "72°F and partly cloudy", or null if the place
  /// couldn't be resolved or either request failed - callers should treat
  /// null as "skip the weather sentence" rather than an error.
  Future<String?> getCurrentConditions(String place) async {
    final trimmed = place.trim();
    if (trimmed.isEmpty) return null;

    try {
      final geoResponse = await http
          .get(Uri.parse('$_geocodeUrl?name=${Uri.encodeQueryComponent(trimmed)}&count=1'))
          .timeout(const Duration(seconds: 8));
      if (geoResponse.statusCode != 200) return null;

      final geoData = jsonDecode(geoResponse.body) as Map<String, dynamic>;
      final results = geoData['results'] as List<dynamic>?;
      if (results == null || results.isEmpty) return null;

      final lat = results.first['latitude'];
      final lon = results.first['longitude'];
      if (lat == null || lon == null) return null;

      final forecastUri = Uri.parse(
        '$_forecastUrl?latitude=$lat&longitude=$lon&current=temperature_2m,weather_code&temperature_unit=fahrenheit&timezone=auto',
      );
      final forecastResponse = await http.get(forecastUri).timeout(const Duration(seconds: 8));
      if (forecastResponse.statusCode != 200) return null;

      final forecastData = jsonDecode(forecastResponse.body) as Map<String, dynamic>;
      final current = forecastData['current'] as Map<String, dynamic>?;
      if (current == null) return null;

      final temp = current['temperature_2m'];
      final code = current['weather_code'];
      if (temp == null) return null;

      final tempStr = (temp as num).round().toString();
      final description = _codeDescriptions[(code as num?)?.toInt()] ?? 'mixed conditions';

      return "$tempStr°F and $description";
    } catch (e) {
      debugPrint('WeatherService lookup failed: $e');
      return null;
    }
  }
}