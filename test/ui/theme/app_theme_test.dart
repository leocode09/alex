import 'dart:math' as math;

import 'package:alex/ui/design_system/app_theme_extensions.dart';
import 'package:alex/ui/design_system/app_tokens.dart';
import 'package:alex/ui/themes/app_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// WCAG 2 contrast ratio between two opaque colours.
double _contrast(Color a, Color b) {
  final la = a.computeLuminance();
  final lb = b.computeLuminance();
  return (math.max(la, lb) + 0.05) / (math.min(la, lb) + 0.05);
}

void main() {
  final themes = {
    'light': (AppTheme.lightTheme, AppThemeExtras.light),
    'dark': (AppTheme.darkTheme, AppThemeExtras.dark),
  };

  for (final MapEntry(key: name, value: (theme, extras)) in themes.entries) {
    group('$name theme', () {
      test('keeps flat style invariants', () {
        expect(theme.shadowColor, Colors.transparent);
        expect(theme.appBarTheme.elevation, 0);
        expect(theme.cardTheme.elevation, 0);
        expect(theme.floatingActionButtonTheme.elevation, 0);
        expect(theme.navigationBarTheme.elevation, 0);
        expect(theme.dialogTheme.elevation, 0);
        expect(theme.bottomSheetTheme.elevation, 0);
        expect(theme.popupMenuTheme.elevation, 0);
        expect(theme.colorScheme.surfaceTint, Colors.transparent);
        expect(theme.extension<AppThemeExtras>(), extras);
      });

      test('every surface is opaque', () {
        final surfaces = <String, Color?>{
          'scaffold': theme.scaffoldBackgroundColor,
          // Dropdown menus (DropdownButtonFormField) paint with this.
          'canvas': theme.canvasColor,
          'app bar': theme.appBarTheme.backgroundColor,
          'card': theme.cardTheme.color,
          'dialog': theme.dialogTheme.backgroundColor,
          'popup menu': theme.popupMenuTheme.color,
          'bottom sheet': theme.bottomSheetTheme.backgroundColor,
          'modal sheet': theme.bottomSheetTheme.modalBackgroundColor,
          'navigation bar': theme.navigationBarTheme.backgroundColor,
          'navigation rail': theme.navigationRailTheme.backgroundColor,
          'input fill': theme.inputDecorationTheme.fillColor,
          'menu': theme.menuTheme.style?.backgroundColor?.resolve({}),
          'panel': extras.panel,
          'panel alt': extras.panelAlt,
        };
        for (final entry in surfaces.entries) {
          expect(entry.value, isNotNull, reason: entry.key);
          expect(entry.value!.a, 1.0, reason: '${entry.key} is translucent');
        }
      });

      test('outlines are visible', () {
        final cardShape = theme.cardTheme.shape! as RoundedRectangleBorder;
        expect(cardShape.side.color, extras.border);
        expect(theme.colorScheme.outlineVariant, extras.border);
        expect(theme.colorScheme.outline, extras.borderStrong);

        final input =
            theme.inputDecorationTheme.enabledBorder! as OutlineInputBorder;
        expect(input.borderSide.color, extras.borderStrong);
        // Input outlines need 3:1 against the field (WCAG 1.4.11).
        expect(
          _contrast(extras.borderStrong, extras.panel),
          greaterThanOrEqualTo(3.0),
        );
        // Hairlines must differ from the surfaces they separate.
        expect(extras.border, isNot(extras.panel));
        expect(extras.border, isNot(theme.scaffoldBackgroundColor));
      });

      test('primary buttons and links meet WCAG AA', () {
        final scheme = theme.colorScheme;
        expect(_contrast(scheme.primary, scheme.onPrimary),
            greaterThanOrEqualTo(4.5));
        expect(
            _contrast(scheme.primary, extras.panel), greaterThanOrEqualTo(4.5));
        expect(_contrast(scheme.primaryContainer, scheme.onPrimaryContainer),
            greaterThanOrEqualTo(4.5));
      });
    });
  }

  test('brand colours', () {
    expect(AppTheme.lightTheme.colorScheme.primary, AppTokens.accentStrong);
    expect(AppTheme.darkTheme.colorScheme.primary, AppTokens.accent);
    expect(AppTheme.darkTheme.brightness, Brightness.dark);
  });
}
