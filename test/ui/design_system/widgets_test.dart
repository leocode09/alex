import 'package:alex/ui/design_system/widgets/app_badge.dart';
import 'package:alex/ui/design_system/widgets/app_empty_state.dart';
import 'package:alex/ui/design_system/widgets/app_panel.dart';
import 'package:alex/ui/design_system/widgets/app_search_field.dart';
import 'package:alex/ui/design_system/widgets/app_stat_tile.dart';
import 'package:alex/ui/themes/app_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  Widget host(Widget child, {ThemeData? theme}) => MaterialApp(
        theme: theme ?? AppTheme.lightTheme,
        home: Scaffold(body: child),
      );

  for (final theme in [AppTheme.lightTheme, AppTheme.darkTheme]) {
    testWidgets('core design system widgets render (${theme.brightness.name})',
        (tester) async {
      await tester.pumpWidget(
        host(
          ListView(
            children: const [
              AppPanel(child: Text('Panel')),
              AppBadge(label: 'Status', tone: AppBadgeTone.accent),
              AppSearchField(hintText: 'Search products...'),
              AppStatTile(
                  label: 'Revenue',
                  value: '\$500',
                  icon: Icons.attach_money_outlined),
              AppEmptyState(icon: Icons.inbox_outlined, title: 'No data'),
            ],
          ),
          theme: theme,
        ),
      );

      expect(find.text('Panel'), findsOneWidget);
      expect(find.text('Status'), findsOneWidget);
      expect(find.text('No data'), findsOneWidget);
      expect(find.byType(TextField), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  group('AppPanel', () {
    testWidgets('is an opaque Material, so a ListTile inside is valid',
        (tester) async {
      var taps = 0;
      await tester.pumpWidget(host(
        AppPanel(
            child: ListTile(title: const Text('Row'), onTap: () => taps++)),
      ));
      await tester.tap(find.text('Row'));
      await tester.pump();
      // ListTile asserts in debug when an opaque box hides its ink.
      expect(tester.takeException(), isNull);
      expect(taps, 1);
      final material = tester.widget<Material>(find
          .descendant(
              of: find.byType(AppPanel), matching: find.byType(Material))
          .first);
      expect(material.color!.a, 1.0);
    });

    testWidgets('a button inside a tappable panel gets its own tap',
        (tester) async {
      var panelTaps = 0;
      var buttonTaps = 0;
      await tester.pumpWidget(host(
        AppPanel(
          onTap: () => panelTaps++,
          child: Row(
            children: [
              const Expanded(child: Text('Body')),
              TextButton(
                onPressed: () => buttonTaps++,
                child: const Text('Action'),
              ),
            ],
          ),
        ),
      ));
      await tester.tap(find.text('Action'));
      await tester.pump();
      expect(buttonTaps, 1);
      expect(panelTaps, 0);

      await tester.tap(find.text('Body'));
      await tester.pump();
      expect(panelTaps, 1);
    });
  });

  group('AppSearchField', () {
    testWidgets('debounces typing and clears immediately', (tester) async {
      final calls = <String>[];
      await tester.pumpWidget(host(AppSearchField(onChanged: calls.add)));

      await tester.enterText(find.byType(TextField), 'so');
      await tester.pump(const Duration(milliseconds: 100));
      await tester.enterText(find.byType(TextField), 'soap');
      await tester.pump(const Duration(milliseconds: 100));
      expect(calls, isEmpty);

      await tester.pump(AppSearchField.defaultDebounce);
      expect(calls, ['soap']);

      await tester.tap(find.byTooltip('Clear search'));
      await tester.pump();
      expect(calls, ['soap', '']);
      expect(find.byTooltip('Clear search'), findsNothing);
    });

    testWidgets('a pending search is dropped on dispose', (tester) async {
      final calls = <String>[];
      await tester.pumpWidget(host(AppSearchField(onChanged: calls.add)));
      await tester.enterText(find.byType(TextField), 'rice');
      await tester.pumpWidget(host(const SizedBox.shrink()));
      await tester.pump(AppSearchField.defaultDebounce * 2);
      expect(calls, isEmpty);
    });
  });
}
