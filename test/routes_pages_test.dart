import 'package:alex/providers/time_tamper_provider.dart';
import 'package:alex/ui/pages/security/time_lock_page.dart';
import 'package:alex/ui/pages/auth/splash_page.dart';
import 'package:alex/ui/themes/app_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  Widget host(Widget page, {List<Override> overrides = const []}) {
    return ProviderScope(
      overrides: overrides,
      child: MaterialApp(theme: AppTheme.lightTheme, home: page),
    );
  }

  testWidgets('splash offers "Log out" only after the delay', (tester) async {
    await tester.pumpWidget(host(const SplashPage()));
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expect(find.text('Log out'), findsNothing);

    await tester.pump(SplashPage.logoutDelay - const Duration(seconds: 1));
    expect(find.text('Log out'), findsNothing);

    await tester.pump(const Duration(seconds: 2));
    expect(find.text('Log out'), findsOneWidget);
  });

  testWidgets('clock check page explains the lock without a PIN',
      (tester) async {
    await tester.pumpWidget(host(
      const TimeLockPage(),
      overrides: [
        timeTamperProvider.overrideWith(
          (ref) => TimeTamperStatus(
            reason: 'Clock drifted by 5m 0s',
            detectedAt: DateTime(2026),
          ),
        ),
      ],
    ));
    await tester.pump();
    expect(find.text('Check the date and time'), findsOneWidget);
    expect(find.text('Clock drifted by 5m 0s'), findsOneWidget);
    expect(find.text('Date and time are correct'), findsOneWidget);
    expect(find.text('Open date & time settings'), findsOneWidget);
  });
}
