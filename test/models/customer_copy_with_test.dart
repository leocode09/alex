import 'package:alex/models/customer.dart';
import 'package:alex/ui/pages/customers/customer_profile_page.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final base = Customer(
    id: 'c1',
    name: 'Aline',
    phone: '0788',
    email: 'a@b.c',
    address: 'Kigali',
    notes: 'VIP',
    joinDate: DateTime(2026),
    updatedAt: DateTime(2026),
  );

  test('copyWith keeps optional fields that are left out', () {
    final c = base.copyWith(name: 'Aline M.');
    expect(c.phone, '0788');
    expect(c.email, 'a@b.c');
    expect(c.address, 'Kigali');
    expect(c.notes, 'VIP');
  });

  test('copyWith clears optional fields passed as null', () {
    final c = base.copyWith(phone: null, email: null, address: null, notes: null);
    expect(c.phone, isNull);
    expect(c.email, isNull);
    expect(c.address, isNull);
    expect(c.notes, isNull);
    expect(c.name, 'Aline');
  });

  group('customerDeleteWarning', () {
    test('no balance: plain confirmation', () {
      final w = customerDeleteWarning(
          name: 'Aline', amountDue: 0, creditBalance: 0);
      expect(w.hasBalance, isFalse);
      expect(w.message, contains('Past receipts are kept'));
    });

    test('amount due and credit are spelled out', () {
      final w = customerDeleteWarning(
          name: 'Aline', amountDue: 12.5, creditBalance: 3);
      expect(w.hasBalance, isTrue);
      expect(w.message, contains('still due'));
      expect(w.message, contains('store credit'));
    });
  });
}
