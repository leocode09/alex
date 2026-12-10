import 'package:flutter/material.dart';
import 'app_tokens.dart';

/// Semantic colours the Material [ColorScheme] has no slot for. Everything
/// is opaque: pages, panels, menus and sheets never let what is behind
/// them show through.
@immutable
class AppThemeExtras extends ThemeExtension<AppThemeExtras> {
  /// Card / panel fill.
  final Color panel;

  /// Recessed or emphasized panel fill, one step away from [panel].
  final Color panelAlt;

  /// Hairline around panels, cards, bars and dividers
  /// (`ColorScheme.outlineVariant`).
  final Color border;

  /// Stronger outline for inputs and emphasized panels
  /// (`ColorScheme.outline`, at least 3:1 against [panel]).
  final Color borderStrong;
  final Color muted;
  final Color success;
  final Color warning;
  final Color danger;
  final Color accentSoft;

  const AppThemeExtras({
    required this.panel,
    required this.panelAlt,
    required this.border,
    required this.borderStrong,
    required this.muted,
    required this.success,
    required this.warning,
    required this.danger,
    required this.accentSoft,
  });

  static const AppThemeExtras light = AppThemeExtras(
    panel: AppTokens.paper,
    panelAlt: AppTokens.paperAlt,
    border: AppTokens.line,
    borderStrong: AppTokens.lineStrong,
    muted: AppTokens.mutedText,
    success: AppTokens.success,
    warning: AppTokens.warning,
    danger: AppTokens.danger,
    accentSoft: AppTokens.accentSoft,
  );

  static const AppThemeExtras dark = AppThemeExtras(
    panel: Color(0xFF181818),
    panelAlt: Color(0xFF202020),
    border: Color(0xFF343434),
    borderStrong: Color(0xFF6E6E6E),
    muted: Color(0xFFB4B4B4),
    success: Color(0xFF57B86D),
    warning: Color(0xFFFFAE4C),
    danger: Color(0xFFFF7878),
    accentSoft: Color(0xFF4A2A10),
  );

  @override
  AppThemeExtras copyWith({
    Color? panel,
    Color? panelAlt,
    Color? border,
    Color? borderStrong,
    Color? muted,
    Color? success,
    Color? warning,
    Color? danger,
    Color? accentSoft,
  }) {
    return AppThemeExtras(
      panel: panel ?? this.panel,
      panelAlt: panelAlt ?? this.panelAlt,
      border: border ?? this.border,
      borderStrong: borderStrong ?? this.borderStrong,
      muted: muted ?? this.muted,
      success: success ?? this.success,
      warning: warning ?? this.warning,
      danger: danger ?? this.danger,
      accentSoft: accentSoft ?? this.accentSoft,
    );
  }

  @override
  ThemeExtension<AppThemeExtras> lerp(
    covariant ThemeExtension<AppThemeExtras>? other,
    double t,
  ) {
    if (other is! AppThemeExtras) {
      return this;
    }
    return AppThemeExtras(
      panel: Color.lerp(panel, other.panel, t) ?? panel,
      panelAlt: Color.lerp(panelAlt, other.panelAlt, t) ?? panelAlt,
      border: Color.lerp(border, other.border, t) ?? border,
      borderStrong:
          Color.lerp(borderStrong, other.borderStrong, t) ?? borderStrong,
      muted: Color.lerp(muted, other.muted, t) ?? muted,
      success: Color.lerp(success, other.success, t) ?? success,
      warning: Color.lerp(warning, other.warning, t) ?? warning,
      danger: Color.lerp(danger, other.danger, t) ?? danger,
      accentSoft: Color.lerp(accentSoft, other.accentSoft, t) ?? accentSoft,
    );
  }
}

extension AppThemeExtrasX on BuildContext {
  AppThemeExtras get appExtras =>
      Theme.of(this).extension<AppThemeExtras>() ?? AppThemeExtras.light;
}
