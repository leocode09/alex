import 'package:alex/config/phone_countries.dart';
import 'package:alex/ui/design_system/widgets/phone_number_field.dart';
import 'package:alex/ui/themes/app_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('shows the full number for the picked country', (tester) async {
    final controller = TextEditingController();
    var country = PhoneCountries.rwanda;
    await tester.pumpWidget(MaterialApp(
      theme: AppTheme.lightTheme,
      home: Scaffold(
        body: StatefulBuilder(
          builder: (context, setState) => PhoneNumberField(
            controller: controller,
            country: country,
            previewLabel: 'Signs in as',
            onCountryChanged: (c) => setState(() => country = c),
          ),
        ),
      ),
    ));

    await tester.enterText(find.byType(TextFormField), '0784712870');
    await tester.pump();
    expect(find.text('Signs in as: +250 784 712 870'), findsOneWidget);

    await tester.tap(find.text('+250'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Zimbabwe  +263'));
    await tester.pumpAndSettle();
    expect(find.text('Signs in as: +263 784 712 870'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
