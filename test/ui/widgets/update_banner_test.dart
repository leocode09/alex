import 'package:alex/services/update_service.dart';
import 'package:alex/ui/themes/app_theme.dart';
import 'package:alex/ui/widgets/update_banner.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final ready = UpdateService.instance.ready;

  tearDown(() {
    ready.value = null;
    UpdateBanner.resetDismissed();
  });

  Future<void> pumpApp(WidgetTester tester, {ThemeData? theme}) async {
    await tester.pumpWidget(
      MediaQuery(
        data: const MediaQueryData(
          size: Size(400, 800),
          padding: EdgeInsets.only(top: 24),
          viewPadding: EdgeInsets.only(top: 24),
        ),
        child: MaterialApp(
          theme: theme ?? AppTheme.lightTheme,
          builder: (context, child) => UpdateBannerHost(child: child!),
          home: Scaffold(
            appBar: AppBar(title: const Text('Page')),
            body: const SizedBox.expand(),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('no strip until an update is staged', (tester) async {
    await pumpApp(tester);
    expect(find.byType(UpdateBanner), findsNothing);
    final appBar = tester.getRect(find.byType(AppBar));
    expect(appBar.top, 0);
    expect(appBar.height, kToolbarHeight + 24); // status-bar inset kept
  });

  for (final theme in [AppTheme.lightTheme, AppTheme.darkTheme]) {
    testWidgets('the strip pushes the page down (${theme.brightness.name})',
        (tester) async {
      await pumpApp(tester, theme: theme);
      ready.value = const ReadyUpdate(version: '1.2.0', filePath: 'x.apk');
      await tester.pumpAndSettle();

      expect(find.text('ALEX 1.2.0 is ready to install.'), findsOneWidget);
      final stripBottom = tester.getBottomLeft(find.byType(UpdateBanner)).dy;
      final appBar = tester.getRect(find.byType(AppBar));
      // Below the strip, not underneath it, and without a second
      // status-bar inset (the strip already handles it).
      expect(appBar.top, stripBottom);
      expect(appBar.height, kToolbarHeight);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('"Later" hides this version only', (tester) async {
    await pumpApp(tester);
    ready.value = const ReadyUpdate(version: '1.2.0', filePath: 'x.apk');
    await tester.pumpAndSettle();

    await tester.tap(find.text('Later'));
    await tester.pumpAndSettle();
    expect(find.byType(UpdateBanner), findsNothing);
    expect(tester.getTopLeft(find.byType(AppBar)).dy, 0);

    ready.value = const ReadyUpdate(version: '1.3.0', filePath: 'y.apk');
    await tester.pumpAndSettle();
    expect(find.text('ALEX 1.3.0 is ready to install.'), findsOneWidget);
  });
}
