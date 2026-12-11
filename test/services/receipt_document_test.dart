import 'package:alex/models/customer.dart';
import 'package:alex/models/sale.dart';
import 'package:alex/providers/receipt_provider.dart';
import 'package:alex/services/receipt_document.dart';
import 'package:alex/utils/money_format.dart';
import 'package:flutter_test/flutter_test.dart';

Sale _sale({
  String id = 'abcdef123456',
  List<SaleItem>? items,
  double total = 30,
  String method = kPaymentCash,
  double? paid,
  double credit = 0,
  double? cash,
  double? change,
  String? customerId,
  String? snapshot,
  String employee = 'Aline',
  double bonus = 0,
  double balanceAfter = 0,
  double spentAfter = 0,
}) =>
    Sale(
      id: id,
      items: items ??
          [
            SaleItem(
                productId: 'p1', productName: 'Rice', quantity: 2, price: 10),
            SaleItem(
                productId: 'p2', productName: 'Soap', quantity: 1, price: 10),
          ],
      total: total,
      paymentMethod: method,
      employeeId: employee,
      amountPaid: paid,
      creditApplied: credit,
      cashReceived: cash,
      change: change,
      customerId: customerId,
      customerNameSnapshot: snapshot,
      bonusEarned: bonus,
      customerCreditBalanceAfter: balanceAfter,
      customerTotalSpentAfter: spentAfter,
      createdAt: DateTime(2026, 12, 1, 9, 30),
    );

List<String> _pairs(ReceiptDocument doc) => [
      for (final l in doc.lines)
        if (l is ReceiptPair) '${l.label}=${l.value}',
    ];

void main() {
  setUp(() => MoneyFormat.current = MoneyFormat.defaults);

  group('header', () {
    test('a blank header name falls back to the account shop name', () {
      final doc = ReceiptDocument.build(_sale(), ReceiptSettings(),
          fallbackShopName: 'Kigali Mart');
      expect((doc.header.first as ReceiptTitle).text, 'KIGALI MART');
    });

    test('a saved header name wins over the account name', () {
      final doc = ReceiptDocument.build(
          _sale(), ReceiptSettings(shopName: 'Corner Shop'),
          fallbackShopName: 'Kigali Mart');
      expect((doc.header.first as ReceiptTitle).text, 'CORNER SHOP');
    });

    test('no name at all prints no title and never the demo name', () {
      final doc = ReceiptDocument.build(_sale(), ReceiptSettings());
      expect(doc.header.whereType<ReceiptTitle>(), isEmpty);
      expect(doc.toPlainText(), isNot(contains('ALEX SHOP')));
    });

    test('meta row, reprint label and parties', () {
      final doc = ReceiptDocument.build(_sale(), ReceiptSettings(),
          printNumber: 3);
      final meta = doc.header.whereType<ReceiptMeta>().single;
      expect(meta.date, '1 Dec 2026 09:30');
      expect(meta.reference, '#ABCDEF');
      expect(
          doc.header
              .whereType<ReceiptCentered>()
              .map((c) => c.text),
          contains('REPRINT #3'));
      expect(doc.header.whereType<ReceiptText>().first.text, 'Seller: Aline');
    });

    test('saved customer shows name and contact details', () {
      final doc = ReceiptDocument.build(
        _sale(customerId: 'c1', snapshot: 'Old name'),
        ReceiptSettings(),
        customer: Customer(
          id: 'c1',
          name: 'Aline U.',
          phone: '0788000000',
          joinDate: DateTime(2026),
        ),
      );
      final texts =
          doc.header.whereType<ReceiptText>().map((t) => t.text).toList();
      expect(texts, containsAll(['Customer: Aline U.', '0788000000']));
    });

    test('customer missing on this phone uses the saved name, then the '
        'legacy typed text', () {
      String customerLine(Sale sale) => ReceiptDocument.build(
              sale, ReceiptSettings())
          .header
          .whereType<ReceiptText>()
          .map((t) => t.text)
          .firstWhere((t) => t.startsWith('Customer:'));
      expect(customerLine(_sale(customerId: 'c9', snapshot: 'Jean')),
          'Customer: Jean');
      expect(customerLine(_sale(customerId: 'Walk-in Bob')),
          'Customer: Walk-in Bob');
    });
  });

  group('items', () {
    test('quantity 1 fits on one row, others show quantity x price', () {
      final doc = ReceiptDocument.build(_sale(), ReceiptSettings());
      expect(doc.items[0].name, '1. Rice');
      expect(doc.items[0].detail, '2 x \$10.00');
      expect(doc.items[0].amount, '\$20.00');
      expect(doc.items[1].singleLine, isTrue);
      expect(doc.items[1].index, 1);
    });
  });

  group('totals and payment', () {
    test('credit shows subtotal and the credit applied', () {
      final doc = ReceiptDocument.build(
          _sale(total: 25, credit: 5), ReceiptSettings());
      expect(_pairs(doc),
          containsAll(['Subtotal=\$30.00', 'Credit applied=-\$5.00']));
    });

    test('cash shows cash received and change', () {
      final doc = ReceiptDocument.build(
          _sale(cash: 50, change: 20), ReceiptSettings());
      expect(_pairs(doc),
          containsAll(['TOTAL=\$30.00', 'Cash Received=\$50.00', 'Change Due=\$20.00']));
    });

    test('Pay Later shows paid and the amount due', () {
      final doc = ReceiptDocument.build(
          _sale(method: kPaymentPayLater, paid: 0), ReceiptSettings());
      expect(_pairs(doc),
          containsAll(['Pay Later=\$0.00', 'Paid=\$0.00', 'Amount Due=\$30.00']));
      final due = doc.footer
          .whereType<ReceiptPair>()
          .firstWhere((p) => p.label == 'Amount Due');
      expect(due.emphasis, ReceiptEmphasis.alert);
    });

    test('partial cash shows only the amount due after the cash line', () {
      final doc = ReceiptDocument.build(
          _sale(paid: 10, cash: 10), ReceiptSettings());
      final pairs = _pairs(doc);
      expect(pairs, contains('Amount Due=\$20.00'));
      expect(pairs.where((p) => p.startsWith('Paid=')), isEmpty);
    });

    test('rewards only when the bonus rule is on', () {
      final sale = _sale(customerId: 'c1', bonus: 5, balanceAfter: 5);
      expect(
          _pairs(ReceiptDocument.build(sale, ReceiptSettings()))
              .any((p) => p.startsWith('Bonus earned')),
          isFalse);
      expect(
          _pairs(ReceiptDocument.build(sale, ReceiptSettings(),
              bonusRuleEnabled: true)),
          containsAll(['Bonus earned=+\$5.00', 'Credit balance=\$5.00']));
    });
  });

  group('money', () {
    test('printers get an ASCII-only symbol', () {
      MoneyFormat.current = const MoneyFormat(symbol: '₣', decimalDigits: 0);
      final printed = ReceiptDocument.build(_sale(), ReceiptSettings(),
          money: MoneyFormat.current.printable);
      expect(printed.items[1].amount, '10');
      final shown = ReceiptDocument.build(_sale(), ReceiptSettings());
      expect(shown.items[1].amount, '₣10');
    });
  });

  group('plain text', () {
    test('has the lines and totals but never cost or profit', () {
      final sale = _sale(
        items: [
          SaleItem(
            productId: 'p1',
            productName: 'Rice',
            quantity: 2,
            price: 10,
            costPrice: 4,
          ),
        ],
        total: 20,
      );
      final text = ReceiptDocument.build(sale, ReceiptSettings(),
              fallbackShopName: 'Kigali Mart')
          .toPlainText();
      expect(text, startsWith('KIGALI MART'));
      expect(text, contains('1. Rice  2 x \$10.00 = \$20.00'));
      expect(text, contains('TOTAL: \$20.00'));
      expect(text.toLowerCase(), isNot(contains('profit')));
      expect(text.toLowerCase(), isNot(contains('cost')));
      expect(text, endsWith('Thank You'));
    });
  });
}
