import 'package:alex/models/customer.dart';
import 'package:alex/models/sale.dart';
import 'package:alex/providers/sale_provider.dart';
import 'package:alex/ui/pages/customers/widgets/customer_repayment_dialog.dart';
import 'package:alex/ui/themes/app_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

final _customer = Customer(id: 'c1', name: 'Aline', joinDate: DateTime(2026));

Sale _sale(String id, {required double total, required double paid}) => Sale(
      id: id,
      items: [
        SaleItem(productId: 'p1', productName: 'P1', quantity: 1, price: total),
      ],
      total: total,
      paymentMethod: kPaymentPayLater,
      employeeId: 'till',
      customerId: 'c1',
      amountPaid: paid,
      createdAt: DateTime(2026, 3, 1),
    );

Future<void> _open(
  WidgetTester tester, {
  required List<Sale> sales,
  required String saleId,
  required double defaultAmount,
}) async {
  await tester.pumpWidget(
    ProviderScope(
      overrides: [salesProvider.overrideWith((ref) async => sales)],
      child: MaterialApp(
        theme: AppTheme.lightTheme,
        home: Scaffold(
          body: Consumer(
            builder: (context, ref, _) => TextButton(
              onPressed: () => showCustomerRepaymentDialog(
                context,
                ref: ref,
                customer: _customer,
                defaultAmount: defaultAmount,
                saleId: saleId,
              ),
              child: const Text('Pay'),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('Pay'));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets(
      'a receipt with nothing due on this phone is refused instead of '
      'turning the payment into store credit', (tester) async {
    // A cloud-archive copy still shows 40 due; this phone holds nothing.
    await _open(tester, sales: const [], saleId: 'cloud', defaultAmount: 40);
    expect(find.text('This receipt has nothing due on this phone.'),
        findsOneWidget);
    expect(find.text('Record'), findsNothing);
  });

  testWidgets('a single receipt shows what this phone has due on it',
      (tester) async {
    // The list was built before a repayment synced in: it still says 100.
    await _open(
      tester,
      sales: [_sale('s1', total: 100, paid: 40)],
      saleId: 's1',
      defaultAmount: 100,
    );
    expect(find.text('Outstanding: \$60.00'), findsOneWidget);
    // Exactly what is due: no store-credit option.
    expect(find.byType(CheckboxListTile), findsNothing);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
  });
}
