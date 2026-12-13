import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart' show inMemoryDatabasePath;

import 'package:alex/models/account_state.dart';
import 'package:alex/models/sale.dart';
import 'package:alex/repositories/sale_repository.dart';
import 'package:alex/services/bonus_rule_service.dart';
import 'package:alex/services/db/app_database.dart';
import 'package:alex/services/retention/local_retention_service.dart';
import 'package:alex/services/sync_service.dart';

Sale _sale(String id, DateTime createdAt,
    {DateTime? updatedAt, double paid = 10}) {
  return Sale(
    id: id,
    items: [
      SaleItem(productId: 'p', productName: 'P', quantity: 1, price: 10),
    ],
    total: 10,
    amountPaid: paid,
    paymentMethod: 'cash',
    employeeId: 'tester',
    createdAt: createdAt,
    updatedAt: updatedAt ?? createdAt,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const approved = AccountState(
    stage: AccountStage.approved,
    role: AccountRole.owner,
    shopId: 'shop-1',
  );

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    await AppDatabase.instance.debugReset(path: inMemoryDatabasePath);
    SaleRepository.debugReset();
  });
  tearDown(() async {
    await AppDatabase.instance.debugReset();
    SaleRepository.debugReset();
  });

  group('eviction gate', () {
    bool allowed({
      bool firebase = true,
      bool licensed = true,
      AccountState account = approved,
      String? localShop = 'shop-1',
    }) =>
        LocalRetentionService.evictionAllowed(
          firebaseAvailable: firebase,
          cloudSyncLicensed: licensed,
          account: account,
          localDataShopId: localShop,
        );

    test('needs Firebase, a cloud license, approval and matching data', () {
      expect(allowed(), isTrue);
      expect(allowed(firebase: false), isFalse);
      expect(allowed(licensed: false), isFalse);
      expect(
        allowed(
          account: const AccountState(
            stage: AccountStage.staffPending,
            role: AccountRole.staff,
            shopId: 'shop-1',
          ),
        ),
        isFalse,
      );
      expect(
        allowed(account: const AccountState(stage: AccountStage.approved)),
        isFalse,
      );
      expect(allowed(localShop: 'other-shop'), isFalse);
      expect(allowed(localShop: null), isFalse);
    });

    test('canEvict is false on a device without Firebase', () async {
      expect(await LocalRetentionService.instance.canEvict(), isFalse);
    });
  });

  group('local window', () {
    final now = DateTime(2026, 12, 11, 15, 30);

    test('is 14 days from midnight by default', () async {
      expect(await LocalRetentionService.instance.localCutoff(now: now),
          DateTime(2026, 11, 27));
    });

    test('widens to an enabled bonus window, ignores a disabled one',
        () async {
      final service = BonusRuleService();
      await service.save(
          BonusRule.defaults.copyWith(enabled: true, windowDays: 30));
      expect(await LocalRetentionService.instance.localCutoff(now: now),
          DateTime(2026, 11, 11));
      await service.save(
          BonusRule.defaults.copyWith(enabled: false, windowDays: 30));
      expect(await LocalRetentionService.instance.localCutoff(now: now),
          DateTime(2026, 11, 27));
    });
  });

  test('evictBefore drops only paid, backed-up older sales', () async {
    final repo = SaleRepository();
    final now = DateTime.now();
    final cutoff = await LocalRetentionService.instance.localCutoff(now: now);
    final old = cutoff.subtract(const Duration(days: 1));
    final oldPaid = _sale('old-paid', old);
    final oldUnpaid = _sale('old-unpaid', old, paid: 0);
    final oldPending = _sale('old-pending', old);
    final recentPaid = _sale('recent-paid', now);
    for (final s in [oldPaid, oldUnpaid, oldPending, recentPaid]) {
      await repo.insertSale(s);
    }
    await repo.markSalesBackedUp({
      for (final s in [oldPaid, oldUnpaid, recentPaid]) s.id: s.updatedAt,
    });

    expect(await LocalRetentionService.instance.evictBefore(cutoff), 1);
    expect((await repo.getAllSales()).map((s) => s.id).toSet(),
        {'old-unpaid', 'old-pending', 'recent-paid'});
    expect(await repo.getDeletedSaleIds(), isEmpty);
    expect(await repo.getRetentionWatermark(), cutoff);
  });

  group('LAN full snapshot', () {
    final cutoff = DateTime(2026, 11, 27);
    final before = cutoff.subtract(const Duration(days: 3));
    final after = cutoff.add(const Duration(days: 3));

    test('keeps the window, money due and sales the cloud lacks', () {
      bool keep(Sale s, {Set<String>? pending}) =>
          SyncService.keepInPeerSnapshot(s,
              cutoff: cutoff, notBackedUp: pending);

      expect(keep(_sale('recent', after)), isTrue);
      expect(keep(_sale('old', before)), isFalse);
      expect(keep(_sale('old-edited', before, updatedAt: after)), isTrue);
      expect(keep(_sale('old-unpaid', before, paid: 0)), isTrue);
      expect(keep(_sale('old-partial', before, paid: 6)), isTrue);
      expect(keep(_sale('old-pending', before), pending: {'old-pending'}),
          isTrue);
    });

    test('exportPeerSnapshot leaves old paid sales out (no cloud)', () async {
      final repo = SaleRepository();
      final now = DateTime.now();
      final windowStart =
          await LocalRetentionService.instance.localCutoff(now: now);
      final old = windowStart.subtract(const Duration(days: 2));
      for (final s in [
        _sale('recent', now),
        _sale('old-paid', old),
        _sale('old-unpaid', old, paid: 0),
        _sale('old-edited', old, updatedAt: now),
      ]) {
        await repo.insertSale(s);
      }

      final snapshot = await SyncService().exportPeerSnapshot(now: now);
      expect(snapshot.sales.map((s) => s.id).toSet(),
          {'recent', 'old-unpaid', 'old-edited'});
      // The plain full export still carries everything.
      expect((await SyncService().exportAllData()).sales, hasLength(4));
    });
  });
}
