import 'package:alex/models/sale.dart';
import 'package:flutter_test/flutter_test.dart';

SaleItem _line(int qty, double price) =>
    SaleItem(productId: 'p', productName: 'P', quantity: qty, price: price);

Sale _sale({
  required List<SaleItem> items,
  double credit = 0,
  double? paid,
  String method = 'Cash',
  double? cash,
}) {
  final subtotal = items.fold<double>(0, (s, i) => s + i.subtotal);
  final total = subtotal - credit;
  return Sale(
    id: 's',
    items: items,
    total: total,
    paymentMethod: method,
    employeeId: 'till',
    creditApplied: credit,
    amountPaid: paid ?? total,
    cashReceived: cash,
  );
}

void main() {
  test('a paid-in-full sale stays paid in full after an edit', () {
    final edited = _sale(items: [_line(2, 10)]).withEditedItems([_line(3, 10)]);
    expect(edited.total, 30);
    expect(edited.amountPaid, 30);
    expect(edited.amountDue, 0);
  });

  test('applied credit is kept and capped at the new subtotal', () {
    final sale = _sale(items: [_line(2, 10)], credit: 15);
    final kept = sale.withEditedItems([_line(3, 10)]);
    expect(kept.creditApplied, 15);
    expect(kept.total, 15);
    final capped = sale.withEditedItems([_line(1, 10)]);
    expect(capped.creditApplied, 10);
    expect(capped.total, 0);
  });

  test('a partly paid sale keeps what was paid', () {
    final sale = _sale(items: [_line(2, 10)], paid: 5);
    final edited = sale.withEditedItems([_line(3, 10)]);
    expect(edited.amountPaid, 5);
    expect(edited.amountDue, 25);
    final smaller = sale.withEditedItems([_line(1, 4)]);
    expect(smaller.amountPaid, 4);
    expect(smaller.amountDue, 0);
  });

  test('Pay Later stays unpaid', () {
    final sale = _sale(items: [_line(2, 10)], paid: 0, method: 'Pay Later');
    final edited = sale.withEditedItems([_line(1, 10)]);
    expect(edited.amountPaid, 0);
    expect(edited.amountDue, 10);
  });

  test(
      'a part-cash sale repaid later books added items as due, not as '
      'paid', () {
    // Cash 40 of 100 at checkout, 60 repaid later: looks paid in full.
    final sale = _sale(items: [_line(10, 10)], paid: 100, cash: 40);
    expect(sale.isPaidInFull, isTrue);
    expect(sale.paidInFullAtCheckout(), isFalse);
    final edited = sale.withEditedItems([_line(13, 10)]);
    expect(edited.total, 130);
    expect(edited.amountPaid, 100);
    expect(edited.amountDue, 30);
  });

  test('a sale settled by a logged repayment books added items as due', () {
    // Card sale, recorded as paid only through the payment log.
    final sale = _sale(items: [_line(10, 10)], paid: 100, method: 'Card');
    expect(sale.paidInFullAtCheckout(), isTrue);
    expect(sale.paidInFullAtCheckout(repaid: true), isFalse);
    final edited = sale.withEditedItems([_line(13, 10)], repaid: true);
    expect(edited.amountPaid, 100);
    expect(edited.amountDue, 30);
    // Without a repayment the paid-at-the-till sale stays paid in full.
    expect(sale.withEditedItems([_line(13, 10)]).amountDue, 0);
  });

  test('cash change follows the new total', () {
    final sale = _sale(items: [_line(2, 10)], cash: 50);
    expect(sale.withEditedItems([_line(3, 10)]).change, 20);
  });
}
