import 'package:alex/services/pin_features.dart';
import 'package:alex/services/pin_state.dart';
import 'package:alex/ui/pages/auth/widgets/pin_preferences_editor.dart';
import 'package:alex/ui/themes/app_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  Future<Map<String, bool>> toggle(
    WidgetTester tester,
    String label,
    Map<String, bool> values,
  ) async {
    Map<String, bool>? changed;
    await tester.pumpWidget(MaterialApp(
      theme: AppTheme.lightTheme,
      home: Scaffold(
        body: SingleChildScrollView(
          child: PinPreferencesEditor(
            values: values,
            onChanged: (v) => changed = v,
          ),
        ),
      ),
    ));
    final tile = find.widgetWithText(SwitchListTile, label);
    await tester.ensureVisible(tile);
    await tester.tap(tile);
    await tester.pump();
    expect(changed, isNotNull);
    return changed!;
  }

  // Earlier releases keep a tab while any of these keys is visible.
  const legacy = {
    'Show the Sales tab': 'issueRefund',
    'Show the Inventory tab': 'scanBarcode',
    'Show the Reports tab': 'exportReports',
  };

  for (final entry in legacy.entries) {
    testWidgets('"${entry.key}" also writes the legacy ${entry.value} flag',
        (tester) async {
      // Old phones published the legacy key as visible.
      final hidden = await toggle(tester, entry.key, {
        PinState.visibleKey(entry.value): true,
        'futureKey': true,
      });
      final group =
          PinFeatures.groups.firstWhere((g) => g.hideLabel == entry.key);
      for (final k in group.keys) {
        expect(hidden[PinState.visibleKey(k)], isFalse, reason: k);
      }
      expect(hidden[PinState.visibleKey(entry.value)], isFalse);
      expect(hidden['futureKey'], isTrue);

      // Showing it again turns the legacy flag back on too.
      final shown = await toggle(tester, entry.key, hidden);
      expect(shown[PinState.visibleKey(entry.value)], isTrue);
    });
  }

  test('legacy visibility keys are not PIN features', () {
    for (final g in PinFeatures.groups) {
      for (final k in g.legacyVisibilityKeys) {
        expect(PinFeatures.byKey.containsKey(k), isFalse, reason: k);
      }
    }
  });
}
