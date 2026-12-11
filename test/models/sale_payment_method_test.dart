import 'package:alex/models/sale.dart';
import 'package:alex/providers/receipt_provider.dart';
import 'package:flutter_test/flutter_test.dart';

Sale _sale({
  String method = kPaymentCash,
  double total = 100,
  double? paid,
  String? customerId = 'c1',
  double? cash,
  double? change,
}) =>
    Sale(
      id: 's1',
      items: [
        SaleItem(productId: 'p1', productName: 'P1', quantity: 1, price: total),
      ],
      total: total,
      paymentMethod: method,
      employeeId: 'till',
      customerId: customerId,
      amountPaid: paid,
      cashReceived: cash,
      change: change,
    );

void main() {
  test('checkout methods come from one list, without Other', () {
    expect(kPaymentMethods, ['Cash', 'Card', 'Mobile Money', 'Pay Later']);
    expect(kPaymentMethods, isNot(contains('Other')));
  });

  group('switchablePaymentMethods', () {
    test('locked while money is due', () {
      final sale = _sale(method: kPaymentPayLater, paid: 0);
      expect(sale.switchablePaymentMethods(hasRepayments: false),
          [kPaymentPayLater]);
      final partial = _sale(paid: 40);
      expect(partial.switchablePaymentMethods(hasRepayments: false),
          [kPaymentCash]);
    });

    test('a paid sale with a customer may move to Pay Later', () {
      expect(_sale().switchablePaymentMethods(hasRepayments: false),
          kPaymentMethods);
    });

    test('no Pay Later without a customer or after a repayment', () {
      expect(
          _sale(customerId: null)
              .switchablePaymentMethods(hasRepayments: false),
          isNot(contains(kPaymentPayLater)));
      expect(_sale().switchablePaymentMethods(hasRepayments: true),
          isNot(contains(kPaymentPayLater)));
      // The customer picked in the same dialog counts.
      expect(
          _sale(customerId: null).switchablePaymentMethods(
              hasRepayments: false, customerId: 'c2'),
          contains(kPaymentPayLater));
    });

    test('a legacy method stays listed', () {
      expect(
          _sale(method: 'Other').switchablePaymentMethods(hasRepayments: false),
          contains('Other'));
    });
  });

  group('withPaymentMethod', () {
    test('Pay Later books the whole total as due and drops cash', () {
      final moved =
          _sale(cash: 120, change: 20).withPaymentMethod(kPaymentPayLater);
      expect(moved.amountPaid, 0);
      expect(moved.amountDue, 100);
      expect(moved.cashReceived, isNull);
      expect(moved.change, isNull);
    });

    test('moving between paid methods keeps it paid', () {
      final moved = _sale(cash: 120, change: 20).withPaymentMethod(kPaymentCard);
      expect(moved.paymentMethod, kPaymentCard);
      expect(moved.isPaidInFull, isTrue);
      expect(moved.cashReceived, isNull);
    });

    test('a repaid Pay Later sale relabelled as Cash stays paid', () {
      final moved = _sale(method: kPaymentPayLater, paid: 100)
          .withPaymentMethod(kPaymentCash);
      expect(moved.isPaidInFull, isTrue);
    });
  });

  group('ReceiptSettings', () {
    test('header name defaults to blank, never the demo name', () {
      expect(ReceiptSettings().shopName, '');
      expect(ReceiptSettings.fromMap(const {}).shopName, '');
      expect(ReceiptSettings.fromMap(const {'shopName': 'Saved'}).shopName,
          'Saved');
    });

    test('headerName falls back only when the saved name is blank', () {
      expect(ReceiptSettings().headerName('Account Shop'), 'Account Shop');
      expect(ReceiptSettings(shopName: '  ').headerName('Account Shop'),
          'Account Shop');
      expect(ReceiptSettings(shopName: 'Mine').headerName('Account Shop'),
          'Mine');
      expect(ReceiptSettings().headerName(null), '');
    });
  });
}
