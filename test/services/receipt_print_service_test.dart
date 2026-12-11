import 'dart:async';

import 'package:alex/models/sale.dart';
import 'package:alex/providers/receipt_provider.dart';
import 'package:alex/services/printer_service.dart';
import 'package:alex/services/receipt_print_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('ReceiptPrintService', () {
    late ReceiptPrintService service;

    setUp(() {
      SharedPreferences.setMockInitialValues({});
      service = ReceiptPrintService();
    });

    test('starts with zero print count for unknown sale', () async {
      final count = await service.getPrintCount('sale-1');
      expect(count, 0);
    });

    test('increments through markPrinted and returns next print number',
        () async {
      const saleId = 'sale-2';

      expect(await service.getNextPrintNumber(saleId), 1);

      await service.markPrinted(saleId, printNumber: 1);
      expect(await service.getPrintCount(saleId), 1);
      expect(await service.getNextPrintNumber(saleId), 2);

      await service.markPrinted(saleId, printNumber: 2);
      expect(await service.getPrintCount(saleId), 2);
      expect(await service.getNextPrintNumber(saleId), 3);
    });

    test('does not reduce count when older print number is saved', () async {
      const saleId = 'sale-3';

      await service.markPrinted(saleId, printNumber: 3);
      await service.markPrinted(saleId, printNumber: 2);

      expect(await service.getPrintCount(saleId), 3);
    });

    test('builds human-readable print labels', () {
      expect(service.buildPrintLabel(1), 'Original Print');
      expect(service.buildPrintLabel(2), 'Reprint #2');
      expect(service.buildPrintLabel(4), 'Reprint #4');
    });
  });

  group('printSale', () {
    Sale sale(String id) => Sale(
          id: id,
          items: [
            SaleItem(productId: 'p', productName: 'P', quantity: 1, price: 1),
          ],
          total: 1,
          paymentMethod: 'Cash',
          employeeId: 'till',
        );

    setUp(() => SharedPreferences.setMockInitialValues({}));

    test('two prints fired together are numbered 1 and 2', () async {
      final printed = <int>[];
      final gate = Completer<void>();
      final printer = PrinterService()
        ..debugPrintOverride = (sale, settings, number) async {
          printed.add(number);
          if (printed.length == 1) await gate.future;
        };
      final service = ReceiptPrintService();
      final auto = service.printSale(printer, sale('s1'), ReceiptSettings());
      final manual = service.printSale(printer, sale('s1'), ReceiptSettings());
      await Future<void>.delayed(const Duration(milliseconds: 10));
      // The second job waits for the first to finish.
      expect(printed, [1]);
      gate.complete();
      expect(await auto, 1);
      expect(await manual, 2);
      expect(printed, [1, 2]);
      expect(await service.getPrintCount('s1'), 2);
    });

    test('a failed print does not count and does not block the queue',
        () async {
      var fail = true;
      final printer = PrinterService()
        ..debugPrintOverride = (sale, settings, number) async {
          if (fail) throw Exception('paper out');
        };
      final service = ReceiptPrintService();
      await expectLater(
        service.printSale(printer, sale('s2'), ReceiptSettings()),
        throwsException,
      );
      expect(await service.getPrintCount('s2'), 0);
      fail = false;
      expect(await service.printSale(printer, sale('s2'), ReceiptSettings()),
          1);
    });
  });

  group('pruning', () {
    setUp(() => SharedPreferences.setMockInitialValues({}));

    test('remove forgets deleted receipts', () async {
      final service = ReceiptPrintService();
      await service.markPrinted('a', printNumber: 1);
      await service.markPrinted('b', printNumber: 2);
      await service.remove(['a']);
      expect(await service.getPrintCount('a'), 0);
      expect(await service.getPrintCount('b'), 2);
    });

    test('keeps at most maxEntries counts, dropping the oldest', () async {
      final service = ReceiptPrintService();
      for (var i = 0; i < ReceiptPrintService.maxEntries + 3; i++) {
        await service.markPrinted('s$i', printNumber: 1);
      }
      expect(await service.getPrintCount('s0'), 0);
      expect(await service.getPrintCount('s2'), 0);
      expect(await service.getPrintCount('s3'), 1);
      expect(
          await service
              .getPrintCount('s${ReceiptPrintService.maxEntries + 2}'),
          1);
    });
  });

  test('chunk size follows the negotiated MTU within bounds', () {
    expect(PrinterService.chunkSizeForMtu(23), 20);
    expect(PrinterService.chunkSizeForMtu(10), 20);
    expect(PrinterService.chunkSizeForMtu(80), 77);
    expect(PrinterService.chunkSizeForMtu(512), 100);
  });
}
