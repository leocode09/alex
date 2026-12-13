import 'package:alex/ui/design_system/app_tokens.dart';
import 'package:alex/ui/themes/app_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('app theme uses flat style invariants', () {
    final theme = AppTheme.lightTheme;

    expect(theme.shadowColor, Colors.transparent);
    expect(theme.appBarTheme.elevation, 0);
    expect(theme.cardTheme.elevation, 0);
    expect(theme.floatingActionButtonTheme.elevation, 0);
    expect(theme.navigationBarTheme.elevation, 0);
    expect(theme.dialogTheme.elevation, 0);
    expect(theme.bottomSheetTheme.elevation, 0);
    expect(theme.colorScheme.primary, AppTokens.accent);
    expect(theme.colorScheme.surfaceTint, Colors.transparent);
    expect(theme.extensions.values.isNotEmpty, isTrue);
  });

  test('dark app theme keeps flat style invariants', () {
    final theme = AppTheme.darkTheme;

    expect(theme.brightness, Brightness.dark);
    expect(theme.shadowColor, Colors.transparent);
    expect(theme.appBarTheme.elevation, 0);
    expect(theme.cardTheme.elevation, 0);
    expect(theme.floatingActionButtonTheme.elevation, 0);
    expect(theme.navigationBarTheme.elevation, 0);
    expect(theme.dialogTheme.elevation, 0);
    expect(theme.bottomSheetTheme.elevation, 0);
    expect(theme.colorScheme.primary, AppTokens.accent);
    expect(theme.colorScheme.surfaceTint, Colors.transparent);
    expect(theme.extensions.values.isNotEmpty, isTrue);
  });

  test('bottom sheets are opaque so the page behind cannot show through', () {
    for (final theme in [AppTheme.lightTheme, AppTheme.darkTheme]) {
      final sheet = theme.bottomSheetTheme;
      expect(sheet.backgroundColor, isNotNull);
      expect(sheet.backgroundColor!.a, 1.0);
      expect(sheet.modalBackgroundColor!.a, 1.0);
    }
  });
}
