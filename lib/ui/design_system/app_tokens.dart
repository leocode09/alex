import 'package:flutter/material.dart';

class AppTokens {
  const AppTokens._();

  // Type families. Sans for UI text, mono for numeric / tabular data.
  static const String fontSans = 'SpaceGrotesk';
  static const String fontMono = 'IBMPlexMono';

  static const Color ink = Color(0xFF0D0D0D);
  static const Color paper = Color(0xFFFFFFFF);
  static const Color paperAlt = Color(0xFFF3F3F3);
  static const Color line = Color(0xFFD2D2D2);
  static const Color lineStrong = Color(0xFF969696);
  static const Color mutedText = Color(0xFF4F4F4F);

  /// Brand orange. Used as the primary colour in dark mode and for
  /// non-text accents (indicators, focus rings) in light mode.
  static const Color accent = Color(0xFFFF6A00);

  /// Darker brand orange: the light-mode primary. White text on it and it
  /// as text on white both meet WCAG AA (about 4.8:1); [accent] does not
  /// (about 2.9:1).
  static const Color accentStrong = Color(0xFFC24E00);

  static const Color accentSoft = Color(0xFFFFE9D6);

  /// Text / icons on [accentSoft] (about 7.9:1).
  static const Color onAccentSoft = Color(0xFF7A3000);

  static const Color success = Color(0xFF1B8A3B);
  static const Color warning = Color(0xFFB76500);
  static const Color danger = Color(0xFFC62828);

  static const double radiusS = 8;
  static const double radiusM = 14;
  static const double radiusL = 20;
  static const double radiusXL = 26;

  static const double space1 = 6;
  static const double space2 = 10;
  static const double space3 = 14;
  static const double space4 = 20;
  static const double space5 = 28;

  static const double border = 1.0;
  static const double borderStrong = 1.5;
}
