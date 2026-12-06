import 'package:alex/models/account_state.dart';
import 'package:alex/providers/account_provider.dart';
import 'package:alex/ui/pages/settings/settings_page.dart';
import 'package:alex/ui/themes/app_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  Future<void> openSecurity(WidgetTester tester, AccountRole role) async {
    await tester.binding.setSurfaceSize(const Size(500, 3000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          currentAccountStateProvider.overrideWithValue(
            // No shopId: the owner's pending-staff badge would need Firebase.
            AccountState(stage: AccountStage.approved, role: role),
          ),
        ],
        child: MaterialApp(
          theme: AppTheme.lightTheme,
          home: const SettingsPage(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Security'));
    await tester.pumpAndSettle();
  }

  testWidgets('staff can open Security (used to do nothing)', (tester) async {
    await openSecurity(tester, AccountRole.staff);
    expect(find.text('Shop PIN and team'), findsOneWidget);
    expect(find.text('Change PIN'), findsNothing);
  });

  testWidgets('owner sees the PIN options', (tester) async {
    await openSecurity(tester, AccountRole.owner);
    expect(find.text('PIN Preferences'), findsOneWidget);
    expect(find.text('Change PIN'), findsOneWidget);
  });
}
