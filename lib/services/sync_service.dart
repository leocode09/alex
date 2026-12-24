import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../helpers/license_gate.dart';
import '../models/license_policy.dart';
import '../models/sale.dart';
import '../models/sync_data.dart';
import '../repositories/category_repository.dart';
import '../repositories/customer_credit_repository.dart';
import '../repositories/customer_payment_repository.dart';
import '../repositories/stock_invoice_repository.dart';
import '../repositories/customer_repository.dart';
import '../repositories/employee_repository.dart';
import '../repositories/expense_repository.dart';
import '../repositories/inventory_movement_repository.dart';
import '../repositories/json_blob_store.dart';
import '../repositories/product_repository.dart';
import '../repositories/sale_repository.dart';
import '../repositories/store_repository.dart';
import 'admin/install_id_service.dart';
import 'cloud/firebase_init.dart';
import 'database_helper.dart';
import 'retention/local_retention_service.dart';
import 'shop_app_settings_service.dart';
import 'stock_baseline_store.dart';
import 'stock_reconciler.dart';
import 'sync_event_bus.dart';
import 'diag/freeze_watch.dart';
import 'data_slot.dart';

/// Where an import came from.
///  - [cloud]: the version is already in Firestore, so imported sales are
///    marked backed up and nothing needs to be uploaded again.
///  - [peer]: a LAN peer. Remembered for [SyncService.peerRelayWindow] so
///    the cloud uploader leaves the upload to the originating device instead
///    of writing the same docs twice.
enum ImportOrigin { peer, cloud }

/// Result of [SyncService.checkLocalDataShop].
enum ShopDataCheck {
  /// The local data already belongs to the shop.
  ok,

  /// The local data was unowned (first shop on this phone, or an upgrade
  /// from before the marker existed) or empty, and now belongs to the shop.
  adopted,

  /// The phone holds another shop's data: nothing may be shared or synced
  /// until the user clears it (Cloud Sync page).
  mismatch,
}

/// Local export / import of the shop dataset, shared by LAN and cloud sync.
class SyncService {
  final ProductRepository _productRepo = ProductRepository();
  final CategoryRepository _categoryRepo = CategoryRepository();
  final CustomerRepository _customerRepo = CustomerRepository();
  final CustomerCreditRepository _creditRepo = CustomerCreditRepository();
  final CustomerPaymentRepository _paymentRepo = CustomerPaymentRepository();
  final StockInvoiceRepository _stockInvoiceRepo = StockInvoiceRepository();
  final EmployeeRepository _employeeRepo = EmployeeRepository();
  final ExpenseRepository _expenseRepo = ExpenseRepository();
  final SaleRepository _saleRepo = SaleRepository();
  final StoreRepository _storeRepo = StoreRepository();
  final InventoryMovementRepository _movementRepo =
      InventoryMovementRepository();
  final ShopAppSettingsService _shopSettingsService = ShopAppSettingsService();

  /// Prefs key recording which shop the local business data belongs to.
  static const String localDataShopIdKey = 'local_data_shop_id';

  /// Set when the local data was adopted for a shop and the cloud uploader
  /// has not started that shop from scratch yet (any transport may adopt).
  static const String _adoptedShopIdKey = 'local_data_adopted_shop_id';

  /// Tombstone keys that existed when the data was adopted from another
  /// shop: they belong to that shop and must never be uploaded to this one.
  static const String _inheritedTombstonesKey =
      'local_data_inherited_tombstones';

  /// `collection/id` keys of records imported from LAN peers that this
  /// phone has not seen in the cloud yet (see [pendingCloudRelay]).
  static const String _pendingRelayKey = 'cloud_pending_relay_keys';

  /// How long a record received from a LAN peer is left for the peer to
  /// upload before this device relays it to the cloud itself.
  static const Duration peerRelayWindow = Duration(seconds: 45);

  /// Stable per-install device id (a stored UUID). `androidInfo.id` is a
  /// firmware build label shared by identical phones, so it is never used.
  Future<String> getDeviceId() => InstallIdService.ensure();

  // ======================= SERIALIZATION =======================

  static Future<void> _importTail = Future<void>.value();

  /// Runs [body] after every previously queued import finished, so LAN and
  /// cloud imports never interleave their read-merge-write cycles.
  static Future<T> runExclusive<T>(Future<T> Function() body) {
    final result = _importTail.then((_) => body());
    _importTail = result.then<void>((_) {}, onError: (_) {});
    return result;
  }

  // ======================= PEER IMPORT TRACKING =======================

  static final Map<String, DateTime> _peerImportedAt = <String, DateTime>{};

  /// Whether `collection/id` [key] arrived from a LAN peer within
  /// [peerRelayWindow].
  static bool importedFromPeerRecently(String key, {DateTime? now}) {
    final at = _peerImportedAt[key];
    if (at == null) return false;
    final current = now ?? DateTime.now();
    if (current.difference(at) < peerRelayWindow) return true;
    _peerImportedAt.remove(key);
    return false;
  }

  static void _rememberPeerImports(Iterable<String> keys) {
    final now = DateTime.now();
    _peerImportedAt.removeWhere(
      (_, at) => now.difference(at) >= peerRelayWindow,
    );
    for (final key in keys) {
      _peerImportedAt[key] = now;
    }
  }

  @visibleForTesting
  static void debugRecordPeerImport(String key, DateTime at) {
    _peerImportedAt[key] = at;
  }

  @visibleForTesting
  static void debugResetPeerImports() => _peerImportedAt.clear();

  // ======================= PENDING CLOUD RELAY =======================

  static Set<String>? _pendingRelay;
  static Future<void> _relayTail = Future<void>.value();

  static Future<T> _relayExclusive<T>(Future<T> Function() body) {
    final result = _relayTail.then((_) => body());
    _relayTail = result.then<void>((_) {}, onError: (_) {});
    return result;
  }

  static Future<Set<String>> _loadPendingRelay() async {
    final cached = _pendingRelay;
    if (cached != null) return cached;
    final loaded = <String>{};
    try {
      final raw = await StorageHelper().getData(_pendingRelayKey);
      if (raw != null) {
        loaded.addAll((await decodeJson(raw) as List).map((e) => '$e'));
      }
    } catch (_) {
      // Corrupt list: the full LAN snapshot / cloud pull still converge.
    }
    return _pendingRelay ??= loaded;
  }

  static Future<void> _savePendingRelay(Set<String> keys) async {
    try {
      await StorageHelper()
          .saveData(_pendingRelayKey, await encodeJson(keys.toList()));
    } catch (e) {
      debugPrint('SyncService: saving pending relay failed: $e');
    }
  }

  /// Non-sale records imported from LAN peers that the cloud has not
  /// confirmed yet. The cloud uploader includes them in its next push
  /// whatever their timestamps (a peer's record is usually older than this
  /// phone's push watermark), then clears them via [clearPendingCloudRelay]
  /// once the cloud holds that version or a newer one. Sales need no list:
  /// peer-imported sales stay "not backed up" until the cloud confirms them.
  static Future<Set<String>> pendingCloudRelay() =>
      _relayExclusive(() async => Set<String>.of(await _loadPendingRelay()));

  static Future<void> _addPendingCloudRelay(Iterable<String> keys) {
    return _relayExclusive(() async {
      final set = await _loadPendingRelay();
      final before = set.length;
      set.addAll(keys);
      if (set.length != before) await _savePendingRelay(set);
    });
  }

  static Future<void> clearPendingCloudRelay(Iterable<String> keys) {
    return _relayExclusive(() async {
      final set = await _loadPendingRelay();
      final before = set.length;
      set.removeAll(keys.toList());
      if (set.length != before) await _savePendingRelay(set);
    });
  }

  static Future<void> _resetPendingCloudRelay() {
    return _relayExclusive(() async {
      _pendingRelay = <String>{};
      await StorageHelper().deleteData(_pendingRelayKey);
    });
  }

  @visibleForTesting
  static void debugForgetPendingRelayCache() => _pendingRelay = null;

  /// The data slot is changing: waits for queued relay saves, then forgets
  /// the in-memory lists so the active slot's are read next.
  static Future<void> resetForDataSlot() async {
    await _relayTail;
    _pendingRelay = null;
    _peerImportedAt.clear();
  }

  /// The local non-sale records whose `collection/id` key is in [keys]
  /// (missing / deleted records are simply absent).
  Future<List<SyncRecord>> recordsForKeys(Set<String> keys) async {
    if (keys.isEmpty) return const <SyncRecord>[];
    final all = await _export(null, includeSales: false);
    return [
      for (final record in all.records())
        if (keys.contains(record.key)) record,
    ];
  }

  // ======================= EXPORT =======================

  /// Full snapshot of local data, every tombstone and the shop settings.
  ///
  /// LAN sends it when a peer connects and on "Sync now", so a new, wiped
  /// or long-away phone gets the whole sales history back.
  ///
  /// The movement log is capped to its newest
  /// [InventoryMovementRepository.minEntries]: that is what every phone
  /// (including older builds with a 2000-entry log) keeps, so a snapshot
  /// does not make peers re-insert and re-prune thousands of old
  /// movements each time. Recent movements still flow through deltas.
  Future<SyncData> exportAllData() => _export(null, capMovements: true);

  /// LAN's periodic safety-net snapshot (every few minutes, to peers that
  /// stayed connected). Like [exportAllData] except for sales, which are
  /// bounded the way a cloud device's first download is: see
  /// [keepInPeerSnapshot]. A shop without cloud backup would otherwise
  /// resend its whole sales history every five minutes, forever. Connected
  /// peers already got older sales in the whole-history snapshot sent when
  /// they connected, and imports never drop what is absent.
  Future<SyncData> exportPeerSnapshot({DateTime? now}) async {
    final cutoff = await LocalRetentionService.instance.localCutoff(now: now);
    Set<String>? notBackedUp;
    // Only when the shop can back sales up: then a peer may upload sales
    // this phone could not (pending staff, or long offline). Without cloud
    // every sale stays "not backed up", which would bound nothing.
    if (FirebaseInit.available && LicenseGate.isAllowed(FeatureKey.cloudSync)) {
      final pending = await _saleRepo.getSalesNotBackedUp(limit: 1 << 30);
      // No backup bookkeeping (SQLite unavailable): send every sale.
      if (pending == null) return _export(null, capMovements: true);
      notBackedUp = {for (final s in pending) s.id};
    }
    return _export(
      null,
      capMovements: true,
      keepSale: (s) =>
          keepInPeerSnapshot(s, cutoff: cutoff, notBackedUp: notBackedUp),
    );
  }

  /// Whether a LAN full snapshot carries [sale]: created or edited on or
  /// after [cutoff] (the local retention window), money still due, or not
  /// confirmed in the cloud yet (ids in [notBackedUp], when known).
  static bool keepInPeerSnapshot(
    Sale sale, {
    required DateTime cutoff,
    Set<String>? notBackedUp,
  }) {
    return isChangedSince(cutoff, sale.updatedAt, sale.createdAt) ||
        !sale.isPaidInFull ||
        (notBackedUp?.contains(sale.id) ?? false);
  }

  /// Records changed since [since] (plus all tombstones, which are tiny id
  /// lists). One sale puts a few KB on the wire, not the whole dataset.
  /// Set [includeSales] to false when the caller selects sales itself (the
  /// cloud uploader uses the `backed_up` flag instead of timestamps).
  Future<SyncData> exportChangedSince(
    DateTime since, {
    bool includeSales = true,
  }) =>
      _export(since, includeSales: includeSales);

  /// Delta predicate shared by every export: changed when [updatedAt] or
  /// [createdAt] is at or after [since].
  static bool isChangedSince(
    DateTime since,
    DateTime? updatedAt, [
    DateTime? createdAt,
  ]) {
    return (updatedAt != null && !updatedAt.isBefore(since)) ||
        (createdAt != null && !createdAt.isBefore(since));
  }

  Future<SyncData> _export(
    DateTime? since, {
    bool includeSales = true,
    bool capMovements = false,
    bool Function(Sale sale)? keepSale,
  }) async {
    try {
      final deviceId = await getDeviceId();
      bool keep(DateTime? updatedAt, [DateTime? createdAt]) =>
          since == null || isChangedSince(since, updatedAt, createdAt);

      final products = (await _productRepo.getAllProducts())
          .where((p) => keep(p.updatedAt, p.createdAt))
          .toList();
      final categories = (await _categoryRepo.getAllCategories())
          .where((c) => keep(c.updatedAt))
          .toList();
      final customers = (await _customerRepo.getAllCustomers())
          .where((c) => keep(c.updatedAt, c.joinDate))
          .toList();
      final employees = (await _employeeRepo.getAllEmployees())
          .where((e) => keep(e.updatedAt, e.joinDate))
          .toList();
      final expenses = (await _expenseRepo.getAllExpenses())
          .where((e) => keep(e.updatedAt))
          .toList();
      final sales = includeSales
          ? (await _saleRepo.getAllSales())
              .where((s) =>
                  keep(s.updatedAt, s.createdAt) &&
                  (keepSale == null || keepSale(s)))
              .toList()
          : const <Sale>[];
      final stores = (await _storeRepo.getAllStores())
          .where((s) => keep(s.updatedAt, s.createdAt))
          .toList();
      var movements = (await _movementRepo.getAllMovements())
          .where((m) => keep(null, m.createdAt))
          .toList();
      if (capMovements &&
          movements.length > InventoryMovementRepository.minEntries) {
        // The repository returns the log newest first.
        movements =
            movements.sublist(0, InventoryMovementRepository.minEntries);
      }
      final creditEntries = (await _creditRepo.getAll())
          .where((e) => keep(null, e.createdAt))
          .toList();
      final payments = (await _paymentRepo.getAll())
          .where((e) => keep(null, e.createdAt))
          .toList();
      var stockInvoices = (await _stockInvoiceRepo.getAll())
          .where((e) => keep(null, e.createdAt))
          .toList();
      if (capMovements &&
          stockInvoices.length > StockInvoiceRepository.snapshotEntries) {
        // Newest first, like the movements.
        stockInvoices =
            stockInvoices.sublist(0, StockInvoiceRepository.snapshotEntries);
      }

      return SyncData(
        products: products,
        categories: categories,
        customers: customers,
        employees: employees,
        expenses: expenses,
        sales: sales,
        stores: stores,
        inventoryMovements: movements,
        customerCreditEntries: creditEntries,
        customerPayments: payments,
        stockInvoices: stockInvoices,
        // Tombstones always ship in full so deletes propagate even when the
        // deletion happened before this delta window.
        deletedProductIds: await _productRepo.getDeletedProductIds(),
        deletedCategoryIds: await _categoryRepo.getDeletedCategoryIds(),
        deletedCustomerIds: await _customerRepo.getDeletedCustomerIds(),
        deletedEmployeeIds: await _employeeRepo.getDeletedEmployeeIds(),
        deletedExpenseIds: await _expenseRepo.getDeletedExpenseIds(),
        deletedStoreIds: await _storeRepo.getDeletedStoreIds(),
        deletedCustomerCreditEntryIds: await _creditRepo.getDeletedIds(),
        deletedCustomerPaymentIds: await _paymentRepo.getDeletedIds(),
        deletedStockInvoiceIds: await _stockInvoiceRepo.getDeletedIds(),
        deletedSaleIds: await _saleRepo.getDeletedSaleIds(),
        // Null until the owner actually saved settings: an unstamped copy
        // must never overwrite real settings on another device.
        shopAppSettings: await _shopSettingsService.snapshotForSync(),
        deviceId: deviceId,
      );
    } catch (e) {
      debugPrint('Error exporting sync data: $e');
      rethrow;
    }
  }

  // ======================= IMPORT =======================

  /// Upsert-merges [incomingData] into local storage: by id, newest version
  /// wins, tombstones are applied first and never resurrected, nothing local
  /// is dropped. Imports are serialized with [runExclusive].
  ///
  /// A big batch (a full share from a peer, a long cloud catch-up) is
  /// imported in slices of [importSliceSize] records, one collection at a
  /// time in the usual order, with a pause between slices: the UI isolate
  /// runs on Android's main thread, and one import of thousands of records
  /// froze the phone ("ALEX isn't responding").
  Future<SyncResult> importData(
    SyncData incomingData, {
    ImportOrigin origin = ImportOrigin.peer,
  }) async {
    // Data received for the shop this phone was in. Should the owner switch
    // shops meanwhile (ShopSwitchService), the rest is refused, never
    // written into the other shop; the sender retries.
    final slot = DataSlot.current;
    Future<SyncResult> importIn(SyncData data) async {
      if (DataSlot.current != slot) {
        return SyncResult(
            success: false,
            message: 'This phone switched shops; the data was not imported.');
      }
      return _import(data, origin);
    }

    final slices = sliceForImport(incomingData);
    if (slices.length == 1) {
      return runExclusive(() => importIn(incomingData));
    }
    final total = SyncResult(success: true);
    for (var i = 0; i < slices.length; i++) {
      if (i > 0) await Future<void>.delayed(importSlicePause);
      final r = await runExclusive(() => importIn(slices[i]));
      total
        ..changed = total.changed || r.changed
        ..productsImported += r.productsImported
        ..categoriesImported += r.categoriesImported
        ..customersImported += r.customersImported
        ..employeesImported += r.employeesImported
        ..expensesImported += r.expensesImported
        ..salesImported += r.salesImported
        ..storesImported += r.storesImported
        ..inventoryMovementsImported += r.inventoryMovementsImported
        ..customerCreditEntriesImported += r.customerCreditEntriesImported
        ..customerPaymentsImported += r.customerPaymentsImported
        ..stockInvoicesImported += r.stockInvoicesImported;
      if (!r.success) {
        total
          ..success = false
          ..message = r.message;
        return total;
      }
    }
    total.message = 'Sync completed successfully';
    return total;
  }

  /// Records per import slice. See [importData].
  static const int importSliceSize = 100;

  /// Pause between import slices.
  static const Duration importSlicePause = Duration(milliseconds: 150);

  /// Splits [data] into slices of at most [importSliceSize] records, one
  /// collection per slice, in import order. Tombstones and shop settings
  /// ride with the first slice. Small data stays one slice (itself).
  @visibleForTesting
  static List<SyncData> sliceForImport(SyncData data) {
    final sizes = [
      data.products.length,
      data.categories.length,
      data.customers.length,
      data.employees.length,
      data.expenses.length,
      data.sales.length,
      data.stores.length,
      data.inventoryMovements.length,
      data.customerCreditEntries.length,
      data.customerPayments.length,
      data.stockInvoices.length,
    ];
    if (sizes.fold<int>(0, (a, b) => a + b) <= importSliceSize) return [data];

    SyncData empty() => SyncData(
          products: const [],
          categories: const [],
          customers: const [],
          employees: const [],
          expenses: const [],
          sales: const [],
          stores: const [],
          deviceId: data.deviceId,
          syncTimestamp: data.syncTimestamp,
          syncVersion: data.syncVersion,
        );
    final slices = <SyncData>[
      SyncData(
        products: const [],
        categories: const [],
        customers: const [],
        employees: const [],
        expenses: const [],
        sales: const [],
        stores: const [],
        deletedProductIds: data.deletedProductIds,
        deletedCategoryIds: data.deletedCategoryIds,
        deletedCustomerIds: data.deletedCustomerIds,
        deletedEmployeeIds: data.deletedEmployeeIds,
        deletedExpenseIds: data.deletedExpenseIds,
        deletedStoreIds: data.deletedStoreIds,
        deletedCustomerCreditEntryIds: data.deletedCustomerCreditEntryIds,
        deletedCustomerPaymentIds: data.deletedCustomerPaymentIds,
        deletedStockInvoiceIds: data.deletedStockInvoiceIds,
        deletedSaleIds: data.deletedSaleIds,
        shopAppSettings: data.shopAppSettings,
        deviceId: data.deviceId,
        syncTimestamp: data.syncTimestamp,
        syncVersion: data.syncVersion,
      ),
    ];
    void add<T>(List<T> items, SyncData Function(SyncData e, List<T> p) put) {
      for (var i = 0; i < items.length; i += importSliceSize) {
        final end = i + importSliceSize > items.length
            ? items.length
            : i + importSliceSize;
        slices.add(put(empty(), items.sublist(i, end)));
      }
    }

    add(data.products, (e, p) => e.copyWith(products: p));
    add(data.categories, (e, p) => e.copyWith(categories: p));
    add(data.customers, (e, p) => e.copyWith(customers: p));
    add(data.employees, (e, p) => e.copyWith(employees: p));
    add(data.expenses, (e, p) => e.copyWith(expenses: p));
    add(data.sales, (e, p) => e.copyWith(sales: p));
    add(data.stores, (e, p) => e.copyWith(stores: p));
    add(data.inventoryMovements, (e, p) => e.copyWith(inventoryMovements: p));
    add(data.customerCreditEntries,
        (e, p) => e.copyWith(customerCreditEntries: p));
    add(data.customerPayments, (e, p) => e.copyWith(customerPayments: p));
    add(data.stockInvoices, (e, p) => e.copyWith(stockInvoices: p));
    return slices;
  }

  Future<SyncResult> _import(SyncData data, ImportOrigin origin) async {
    FreezeWatch.mark('import ${origin.name} '
        'p${data.products.length} c${data.customers.length} '
        's${data.sales.length} m${data.inventoryMovements.length} '
        'cr${data.customerCreditEntries.length} '
        'pay${data.customerPayments.length}');
    try {
      final result = SyncResult();
      final appliedKeys = <String>[];
      final relayKeys = <String>[];
      // Collections whose local data changed, so the UI reloads only those.
      final changedCollections = <String>{};
      // A collection merged in memory but not saved: its follow-up steps
      // still run for the ids it applied (a re-delivery would report none),
      // and the import then fails so the cursor does not advance.
      SyncSaveException? saveFailure;
      Future<List<String>> merge(Future<List<String>> Function() upsert) async {
        try {
          return await upsert();
        } on SyncSaveException catch (e) {
          saveFailure ??= e;
          return e.appliedIds;
        }
      }

      void track(String collection, List<String> ids) {
        if (ids.isNotEmpty) changedCollections.add(collection);
        for (final id in ids) {
          final key = SyncCollections.key(collection, id);
          appliedKeys.add(key);
          if (collection != SyncCollections.sales) relayKeys.add(key);
        }
      }

      final (tombstonesRemoved, freshTombstones) = await _applyTombstones(data);
      appliedKeys.addAll(freshTombstones);
      for (final key in freshTombstones) {
        changedCollections.add(key.substring(0, key.indexOf('/')));
      }

      final productIdsBefore = {
        for (final p in await _productRepo.getAllProducts()) p.id,
      };
      final products =
          await merge(() => _productRepo.upsertFromSync(data.products));
      result.productsImported = products.length;
      if (products.isNotEmpty) {
        // Products new to this phone arrive with stock that already includes
        // the movements made up to their updatedAt.
        final applied = products.toSet();
        await StockBaselineStore.instance.record({
          for (final p in data.products)
            if (applied.contains(p.id) && !productIdsBefore.contains(p.id))
              p.id: p.updatedAt,
        });
      }
      track(SyncCollections.products, products);

      final categories =
          await merge(() => _categoryRepo.upsertFromSync(data.categories));
      result.categoriesImported = categories.length;
      track(SyncCollections.categories, categories);

      final customers =
          await merge(() => _customerRepo.upsertFromSync(data.customers));
      result.customersImported = customers.length;
      track(SyncCollections.customers, customers);

      final employees =
          await merge(() => _employeeRepo.upsertFromSync(data.employees));
      result.employeesImported = employees.length;
      track(SyncCollections.employees, employees);

      final expenses =
          await merge(() => _expenseRepo.upsertFromSync(data.expenses));
      result.expensesImported = expenses.length;
      track(SyncCollections.expenses, expenses);

      final sales = await _saleRepo.upsertSalesFromSync(
        data.sales,
        fromCloud: origin == ImportOrigin.cloud,
      );
      result.salesImported = sales.length;
      track(SyncCollections.sales, sales);

      final stores = await merge(() => _storeRepo.upsertFromSync(data.stores));
      result.storesImported = stores.length;
      track(SyncCollections.stores, stores);

      final movementsBefore = await _movementRepo.getAllMovements();
      // A pruned log has dropped its oldest entries, so an old movement
      // arriving now may already have been applied and dropped: never
      // re-apply those.
      final pruneHorizon =
          InventoryMovementRepository.historyStart(movementsBefore);
      final movements = await merge(
          () => _movementRepo.upsertFromSync(data.inventoryMovements));
      result.inventoryMovementsImported = movements.length;
      track(SyncCollections.inventoryMovements, movements);
      if (movements.isNotEmpty) {
        // Stock converges through movements: the catalog changes too.
        changedCollections.add(SyncCollections.products);
        final newIds = movements.toSet();
        final baselines = await StockBaselineStore.instance.load();
        await merge(() => _productRepo.reconcileStock(
              (current) async => StockReconciler.reconcile(
                currentStock: current,
                allMovements: await _movementRepo.getAllMovements(),
                newMovementIds: newIds,
                baselines: baselines,
                pruneHorizon: pruneHorizon,
              ),
            ));
      }

      final creditEntries = await merge(
          () => _creditRepo.upsertFromSync(data.customerCreditEntries));
      result.customerCreditEntriesImported = creditEntries.length;
      track(SyncCollections.customerCreditEntries, creditEntries);

      final payments =
          await merge(() => _paymentRepo.upsertFromSync(data.customerPayments));
      result.customerPaymentsImported = payments.length;
      track(SyncCollections.customerPayments, payments);

      final stockInvoices = await merge(
          () => _stockInvoiceRepo.upsertFromSync(data.stockInvoices));
      result.stockInvoicesImported = stockInvoices.length;
      track(SyncCollections.stockInvoices, stockInvoices);

      if (payments.isNotEmpty || sales.isNotEmpty) {
        // Repayments converge through the payment log: a sale row from
        // another phone (last writer wins) may lack a payment recorded
        // here, and a new payment entry may raise a sale's paid amount.
        // A row imported now is the newest version known, so its raise is
        // stamped and pushed on. A row reached only through a new payment
        // may be a stale copy (cloud collections arrive independently):
        // it is repaired locally without a new timestamp, so the paying
        // phone's newer version (an edit, say) still wins when it lands.
        final importedSales = sales.toSet();
        final paymentOnly = <String>{
          for (final e in data.customerPayments)
            if (payments.contains(e.id))
              for (final id in e.saleIds)
                if (!importedSales.contains(id)) id,
        };
        final raised = [
          ...await _saleRepo.reconcilePayments(saleIds: importedSales),
          ...await _saleRepo.reconcilePayments(
              saleIds: paymentOnly, bump: false),
        ];
        if (raised.isNotEmpty) changedCollections.add(SyncCollections.sales);
      }

      var settingsChanged = false;
      final settings = data.shopAppSettings;
      if (settings != null && !settings.isEmpty) {
        settingsChanged = await _shopSettingsService.mergeIncoming(settings);
        if (settingsChanged) changedCollections.add(SyncEvent.settings);
      }

      if (origin == ImportOrigin.peer) {
        _rememberPeerImports(appliedKeys);
        if (relayKeys.isNotEmpty) await _addPendingCloudRelay(relayKeys);
      }

      final failure = saveFailure;
      result.success = failure == null;
      result.message = failure == null
          ? 'Sync completed successfully'
          : 'Sync failed: $failure';
      result.changed = result.totalImported > 0 ||
          tombstonesRemoved ||
          freshTombstones.isNotEmpty ||
          settingsChanged;
      // Only wake up the rest of the app (which reloads lists from disk and
      // rebuilds the UI) when this import actually changed local data.
      if (result.totalImported > 0 || tombstonesRemoved || settingsChanged) {
        SyncEventBus.instance.emit(
          reason: 'import',
          collections: changedCollections,
        );
      }
      FreezeWatch.mark('import done ${result.totalImported}');
      return result;
    } catch (e) {
      debugPrint('Error importing sync data: $e');
      return SyncResult(success: false, message: 'Sync failed: $e');
    }
  }

  /// Applies the tombstones in [incoming] that are new to this device.
  /// Returns whether any local row was actually removed (so callers can skip
  /// a UI refresh on no-op syncs) and the `collection/id` keys of the new
  /// tombstones.
  Future<(bool, List<String>)> _applyTombstones(SyncData incoming) async {
    final table = <(
      String,
      Future<List<String>> Function(),
      Future<bool> Function(List<String>)
    )>[
      (
        SyncCollections.products,
        _productRepo.getDeletedProductIds,
        _productRepo.applyDeletedProductIds,
      ),
      (
        SyncCollections.categories,
        _categoryRepo.getDeletedCategoryIds,
        _categoryRepo.applyDeletedCategoryIds,
      ),
      (
        SyncCollections.customers,
        _customerRepo.getDeletedCustomerIds,
        _customerRepo.applyDeletedCustomerIds,
      ),
      (
        SyncCollections.employees,
        _employeeRepo.getDeletedEmployeeIds,
        _employeeRepo.applyDeletedEmployeeIds,
      ),
      (
        SyncCollections.expenses,
        _expenseRepo.getDeletedExpenseIds,
        _expenseRepo.applyDeletedExpenseIds,
      ),
      (
        SyncCollections.stores,
        _storeRepo.getDeletedStoreIds,
        _storeRepo.applyDeletedStoreIds,
      ),
      (
        SyncCollections.customerCreditEntries,
        _creditRepo.getDeletedIds,
        _creditRepo.applyDeletedIds,
      ),
      (
        SyncCollections.customerPayments,
        _paymentRepo.getDeletedIds,
        _paymentRepo.applyDeletedIds,
      ),
      (
        SyncCollections.stockInvoices,
        _stockInvoiceRepo.getDeletedIds,
        _stockInvoiceRepo.applyDeletedIds,
      ),
      (
        SyncCollections.sales,
        _saleRepo.getDeletedSaleIds,
        _saleRepo.applyDeletedSaleIds,
      ),
    ];
    final byCollection = incoming.tombstonesByCollection();
    var removed = false;
    final freshKeys = <String>[];
    for (final (collection, current, apply) in table) {
      final ids = byCollection[collection] ?? const <String>[];
      if (ids.isEmpty) continue;
      final known = (await current()).toSet();
      final fresh = ids.where((id) => !known.contains(id)).toSet().toList();
      if (fresh.isEmpty) continue;
      removed = await apply(fresh) || removed;
      freshKeys.addAll(fresh.map((id) => SyncCollections.key(collection, id)));
    }
    return (removed, freshKeys);
  }

  // ======================= LOCAL DATA OWNERSHIP =======================

  /// The shop the local business data belongs to (null on installs that
  /// predate this marker or never synced).
  Future<String?> localDataShopId() async {
    final prefs = await SharedPreferences.getInstance();
    final id = prefs.getString(DataSlot.key(localDataShopIdKey))?.trim();
    return (id == null || id.isEmpty) ? null : id;
  }

  Future<void> setLocalDataShopId(String shopId) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(DataSlot.key(localDataShopIdKey), shopId);
  }

  static Future<void> _shopCheckTail = Future<void>.value();

  /// The one rule LAN and cloud sync both apply before touching shop data:
  ///  - marker == [shopId] → [ShopDataCheck.ok];
  ///  - no marker (first shop on this phone / upgrade), or another shop's
  ///    marker but no local business data → adopt for [shopId];
  ///  - another shop's marker and local business data → mismatch (never
  ///    send, import or upload until the user clears it).
  /// Local only. Adoption is recorded for the cloud uploader
  /// ([pendingAdoption]) whichever transport adopted first.
  Future<ShopDataCheck> checkLocalDataShop(String shopId) {
    final result = _shopCheckTail.then((_) => _checkLocalDataShop(shopId));
    _shopCheckTail = result.then<void>((_) {}, onError: (_) {});
    return result;
  }

  Future<ShopDataCheck> _checkLocalDataShop(String shopId) async {
    final owner = await localDataShopId();
    if (owner == shopId) return ShopDataCheck.ok;
    if (owner != null && await hasLocalBusinessData()) {
      return ShopDataCheck.mismatch;
    }
    final prefs = await SharedPreferences.getInstance();
    // Deletions recorded for a previous shop must not be uploaded here.
    final inherited =
        owner == null ? const <String>[] : await allTombstoneKeys();
    await prefs.setStringList(DataSlot.key(_inheritedTombstonesKey), inherited);
    await prefs.setString(DataSlot.key(_adoptedShopIdKey), shopId);
    await setLocalDataShopId(shopId);
    return ShopDataCheck.adopted;
  }

  /// When the local data was adopted for [shopId] since the cloud uploader
  /// last started it from scratch: the tombstone keys inherited from the
  /// previous shop (possibly empty). Null when there is nothing pending.
  Future<List<String>?> pendingAdoption(String shopId) async {
    final prefs = await SharedPreferences.getInstance();
    if (prefs.getString(DataSlot.key(_adoptedShopIdKey)) != shopId) return null;
    return prefs.getStringList(DataSlot.key(_inheritedTombstonesKey)) ??
        const <String>[];
  }

  /// The cloud uploader handled the adoption of [shopId].
  Future<void> completeAdoption(String shopId) async {
    final prefs = await SharedPreferences.getInstance();
    if (prefs.getString(DataSlot.key(_adoptedShopIdKey)) != shopId) return;
    await prefs.remove(DataSlot.key(_adoptedShopIdKey));
    await prefs.remove(DataSlot.key(_inheritedTombstonesKey));
  }

  /// Whether this phone holds any shop business data. Categories are
  /// ignored because fresh installs seed default categories. Throws when a
  /// collection cannot be read, so unreadable data is never mistaken for
  /// "no data" (which would let cloud sync adopt or re-pull over it).
  Future<bool> hasLocalBusinessData() async {
    if ((await _productRepo.getAllProducts()).isNotEmpty) return true;
    if ((await _customerRepo.getAllCustomers()).isNotEmpty) return true;
    if ((await _expenseRepo.getAllExpenses()).isNotEmpty) return true;
    if ((await _employeeRepo.getAllEmployees()).isNotEmpty) return true;
    if ((await _storeRepo.getAllStores()).isNotEmpty) return true;
    if ((await _creditRepo.getAll()).isNotEmpty) return true;
    if ((await _paymentRepo.getAll()).isNotEmpty) return true;
    if ((await _stockInvoiceRepo.getAll()).isNotEmpty) return true;
    return await _saleRepo.getTotalSalesCount() > 0;
  }

  /// Wipes the local business data (catalog, sales, customers, ledgers,
  /// stock baselines) from storage and from every in-memory cache, so this
  /// phone starts clean. Tombstone lists are kept (ids are unique, so they
  /// cannot affect another shop's records, and they stop peers from
  /// resurrecting deleted records), categories seed their defaults again,
  /// and the shop settings are marked unversioned so the shop's copy wins.
  Future<void> clearLocalBusinessData() {
    return runExclusive(() async {
      await _productRepo.clearLocal();
      await _categoryRepo.clearLocal();
      await _customerRepo.clearLocal();
      await _employeeRepo.clearLocal();
      await _expenseRepo.clearLocal();
      await _storeRepo.clearLocal();
      await _movementRepo.clearLocal();
      await _creditRepo.clearLocal();
      await _paymentRepo.clearLocal();
      await _stockInvoiceRepo.clearLocal();
      await _saleRepo.clearAllLocalSales();
      await StockBaselineStore.instance.clear();
      await _shopSettingsService.resetLocalVersion();
      await _resetPendingCloudRelay();
      _peerImportedAt.clear();
      SyncEventBus.instance.emit(reason: 'local_data_cleared');
    });
  }

  /// All local tombstones keyed `collection/id` (used to avoid uploading a
  /// previous shop's deletions after a shop switch).
  Future<List<String>> allTombstoneKeys() async {
    final data = SyncData(
      products: const [],
      categories: const [],
      customers: const [],
      employees: const [],
      expenses: const [],
      sales: const [],
      stores: const [],
      deletedProductIds: await _productRepo.getDeletedProductIds(),
      deletedCategoryIds: await _categoryRepo.getDeletedCategoryIds(),
      deletedCustomerIds: await _customerRepo.getDeletedCustomerIds(),
      deletedEmployeeIds: await _employeeRepo.getDeletedEmployeeIds(),
      deletedExpenseIds: await _expenseRepo.getDeletedExpenseIds(),
      deletedStoreIds: await _storeRepo.getDeletedStoreIds(),
      deletedCustomerCreditEntryIds: await _creditRepo.getDeletedIds(),
      deletedCustomerPaymentIds: await _paymentRepo.getDeletedIds(),
      deletedStockInvoiceIds: await _stockInvoiceRepo.getDeletedIds(),
      deletedSaleIds: await _saleRepo.getDeletedSaleIds(),
      deviceId: '',
    );
    return [
      for (final entry in data.tombstonesByCollection().entries)
        for (final id in entry.value) SyncCollections.key(entry.key, id),
    ];
  }
}

/// Result of a sync operation
class SyncResult {
  bool success;
  String message;

  /// Whether the import changed anything locally (records, tombstones or
  /// shop settings).
  bool changed = false;
  int productsImported;
  int categoriesImported;
  int customersImported;
  int employeesImported;
  int expensesImported;
  int salesImported;
  int storesImported;
  int inventoryMovementsImported;
  int customerCreditEntriesImported;
  int customerPaymentsImported;
  int stockInvoicesImported;

  SyncResult({
    this.success = false,
    this.message = '',
    this.productsImported = 0,
    this.categoriesImported = 0,
    this.customersImported = 0,
    this.employeesImported = 0,
    this.expensesImported = 0,
    this.salesImported = 0,
    this.storesImported = 0,
    this.inventoryMovementsImported = 0,
    this.customerCreditEntriesImported = 0,
    this.customerPaymentsImported = 0,
    this.stockInvoicesImported = 0,
  });

  int get totalImported =>
      productsImported +
      categoriesImported +
      customersImported +
      employeesImported +
      expensesImported +
      salesImported +
      storesImported +
      inventoryMovementsImported +
      customerCreditEntriesImported +
      customerPaymentsImported +
      stockInvoicesImported;
}
