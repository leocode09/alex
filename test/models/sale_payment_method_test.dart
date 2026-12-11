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
      expect(sale.switchablePaymentMethods(), [kPaymentPayLater]);
      final partial = _sale(paid: 40);
      expect(partial.switchablePaymentMethods(), [kPaymentCash]);
    });

    test('a paid sale moves between paid methods, never to Pay Later', () {
      // A sale that looks paid may hold repayments an older version made
      // without a payment log entry: Pay Later would book them due again.
      expect(_sale().switchablePaymentMethods(),
          [kPaymentCash, kPaymentCard, kPaymentMobileMoney]);
      expect(_sale(cash: 40).switchablePaymentMethods(),
          isNot(contains(kPaymentPayLater)));
    });

    test('a repaid Pay Later sale may be relabelled as paid', () {
      expect(
          _sale(method: kPaymentPayLater, paid: 100).switchablePaymentMethods(),
          containsAll([kPaymentCash, kPaymentPayLater]));
    });

    test('a legacy method stays listed', () {
      expect(_sale(method: 'Other').switchablePaymentMethods(),
          contains('Other'));
    });
  });

  group('withPaymentMethod', () {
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
