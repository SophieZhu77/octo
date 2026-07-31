import 'package:flutter/material.dart';

/// Shared design tokens for the whole app.
///
/// A dark, neutral-gray palette (closer to iOS system grays than the old
/// blue-tinted "slate" colors) with a single refined accent - the idea is
/// one Alexa-style dark canvas with App Store-style card hierarchy, instead
/// of every screen hand-rolling its own hex codes.
class AppColors {
  AppColors._();

  // Base surfaces - each one step lighter, like iOS's grouped background /
  // secondary background / tertiary background stack.
  static const background = Color(0xFF000000);
  static const surface = Color(0xFF1C1C1E);
  static const surfaceElevated = Color(0xFF2C2C2E);
  static const surfaceBorder = Color(0xFF3A3A3C);

  // A single accent used everywhere instead of a different blue/cyan per
  // screen. Close to Apple's system teal in dark mode.
  static const accent = Color(0xFF64D2FF);
  static const accentMuted = Color(0x3D64D2FF); // ~24% alpha, for indicators/highlights

  static const success = Color(0xFF32D74B);
  static const danger = Color(0xFFFF453A);
  // Medium-priority cue (iOS system orange) - sits between danger (high)
  // and the muted gray used for low, so all three priority levels read as
  // distinct at a glance instead of only the extremes being visible.
  static const warning = Color(0xFFFF9F0A);

  // Pre-baked ~16% alpha backgrounds for the priority chips, same idea as
  // accentMuted above - avoids computing alpha at runtime via
  // .withOpacity()/.withValues(), whichever of those is the
  // non-deprecated one on a given Flutter SDK version.
  static const dangerMuted = Color(0x28FF453A);
  static const warningMuted = Color(0x28FF9F0A);
  static const labelQuaternaryMuted = Color(0x28FFFFFF);

  // Text hierarchy, matching iOS's label / secondaryLabel / tertiaryLabel.
  static const labelPrimary = Colors.white;
  static const labelSecondary = Colors.white70;
  static const labelTertiary = Colors.white38;
  static const labelQuaternary = Colors.white24;
}