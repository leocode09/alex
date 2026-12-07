import 'dart:async';

import 'package:flutter/foundation.dart' hide Category;
import 'package:shared_preferences/shared_preferences.dart';

import '../models/category.dart';
import '../models/customer.dart';
import '../models/customer_credit_entry.dart';
import '../models/employee.dart';
import '../models/expense.dart';
import '../models/inventory_movement.dart';
import '../models/sale.dart';
import '../models/store.dart';
import '../models/sync_data.dart';
import '../repositories/category_repository.dart';
import '../repositories/customer_credit_repository.dart';
import '../repositories/customer_repository.dart';
import '../repositories/employee_repository.dart';
import '../repositories/expense_repository.dart';
import '../repositories/inventory_movement_repository.dart';
import '../repositories/product_repository.dart';
import '../repositories/sale_repository.dart';
import '../repositories/store_repository.dart';
import 'admin/install_id_service.dart';
import 'database_helper.dart';
import 'shop_app_settings_service.dart';
import 'stock_baseline_store.dart';
import 'stock_reconciler.dart';
import 'sync_event_bus.dart';

/// Imports always merge (by id, newest version wins). The enum only exists
/// so existing `importData(..., strategy: SyncStrategy.merge)` call sites
/// keep compiling; the old replace / append modes were removed.
enum SyncStrategy { merge }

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
  Future<SyncData> exportAllData() => _export(null);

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

  Future<SyncData> _export(DateTime? since, {bool includeSales = true}) async {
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
              .where((s) => keep(s.updatedAt, s.createdAt))
              .toList()
          : const <Sale>[];
      final stores = (await _storeRepo.getAllStores())
          .where((s) => keep(s.updatedAt, s.createdAt))
          .toList();
      final movements = (await _movementRepo.getAllMovements())
          .where((m) => keep(null, m.createdAt))
          .toList();
      final creditEntries = (await _creditRepo.getAll())
          .where((e) => keep(null, e.createdAt))
          .toList();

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
        // Tombstones always ship in full so deletes propagate even when the
        // deletion happened before this delta window.
        deletedProductIds: await _productRepo.getDeletedProductIds(),
        deletedCategoryIds: await _categoryRepo.getDeletedCategoryIds(),
        deletedCustomerIds: await _customerRepo.getDeletedCustomerIds(),
        deletedEmployeeIds: await _employeeRepo.getDeletedEmployeeIds(),
        deletedExpenseIds: await _expenseRepo.getDeletedExpenseIds(),
        deletedStoreIds: await _storeRepo.getDeletedStoreIds(),
        deletedCustomerCreditEntryIds: await _creditRepo.getDeletedIds(),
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
  Future<SyncResult> importData(
    SyncData incomingData, {
    SyncStrategy strategy = SyncStrategy.merge,
    ImportOrigin origin = ImportOrigin.peer,
  }) {
    return runExclusive(() => _import(incomingData, origin));
  }

  Future<SyncResult> _import(SyncData data, ImportOrigin origin) async {
    try {
      final result = SyncResult();
      final appliedKeys = <String>[];
      final relayKeys = <String>[];
      void track(String collection, List<String> ids) {
        for (final id in ids) {
          final key = SyncCollections.key(collection, id);
          appliedKeys.add(key);
          if (collection != SyncCollections.sales) relayKeys.add(key);
        }
      }

      final (tombstonesRemoved, freshTombstones) = await _applyTombstones(data);
      appliedKeys.addAll(freshTombstones);

      final productIdsBefore = {
        for (final p in await _productRepo.getAllProducts()) p.id,
      };
      final products = await _productRepo.upsertFromSync(data.products);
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

      final categories = await _mergeBlob<Category>(
        incoming: data.categories,
        load: _categoryRepo.getAllCategories,
        deleted: _categoryRepo.getDeletedCategoryIds,
        save: _categoryRepo.replaceAllCategories,
        idOf: (c) => c.id,
        versionOf: (c) => c.updatedAt,
      );
      result.categoriesImported = categories.length;
      track(SyncCollections.categories, categories);

      final customers = await _mergeBlob<Customer>(
        incoming: data.customers,
        load: _customerRepo.getAllCustomers,
        deleted: _customerRepo.getDeletedCustomerIds,
        save: _customerRepo.replaceAllCustomers,
        idOf: (c) => c.id,
        versionOf: (c) => c.updatedAt,
      );
      result.customersImported = customers.length;
      track(SyncCollections.customers, customers);

      final employees = await _mergeBlob<Employee>(
        incoming: data.employees,
        load: _employeeRepo.getAllEmployees,
        deleted: _employeeRepo.getDeletedEmployeeIds,
        save: _employeeRepo.replaceAllEmployees,
        idOf: (e) => e.id,
        versionOf: (e) => e.updatedAt,
      );
      result.employeesImported = employees.length;
      track(SyncCollections.employees, employees);

      final expenses = await _mergeBlob<Expense>(
        incoming: data.expenses,
        load: _expenseRepo.getAllExpenses,
        deleted: _expenseRepo.getDeletedExpenseIds,
        save: _expenseRepo.replaceAllExpenses,
        idOf: (e) => e.id,
        versionOf: (e) => e.updatedAt,
      );
      result.expensesImported = expenses.length;
      track(SyncCollections.expenses, expenses);

      final sales = await _saleRepo.upsertSalesFromSync(
        data.sales,
        fromCloud: origin == ImportOrigin.cloud,
      );
      result.salesImported = sales.length;
      track(SyncCollections.sales, sales);

      final stores = await _mergeBlob<Store>(
        incoming: data.stores,
        load: _storeRepo.getAllStores,
        deleted: _storeRepo.getDeletedStoreIds,
        save: _storeRepo.replaceAllStores,
        idOf: (s) => s.id,
        versionOf: (s) => s.updatedAt,
      );
      result.storesImported = stores.length;
      track(SyncCollections.stores, stores);

      final movementsBefore = await _movementRepo.getAllMovements();
      // A full log drops its oldest entries, so an old movement arriving now
      // may already have been applied and dropped: never re-apply those.
      final pruneHorizon = movementsBefore.length >=
              InventoryMovementRepository.maxEntries
          ? movementsBefore
              .map((m) => m.createdAt)
              .reduce((a, b) => a.isBefore(b) ? a : b)
          : null;
      final movements = await _mergeBlob<InventoryMovement>(
        incoming: data.inventoryMovements,
        load: _movementRepo.getAllMovements,
        deleted: () async => const <String>[],
        save: _movementRepo.replaceAllMovements,
        idOf: (m) => m.id,
        versionOf: (m) => m.createdAt,
        appendOnly: true,
      );
      result.inventoryMovementsImported = movements.length;
      track(SyncCollections.inventoryMovements, movements);
      if (movements.isNotEmpty) {
        final newIds = movements.toSet();
        final baselines = await StockBaselineStore.instance.load();
        await _productRepo.reconcileStock(
          (current) async => StockReconciler.reconcile(
            currentStock: current,
            allMovements: await _movementRepo.getAllMovements(),
            newMovementIds: newIds,
            baselines: baselines,
            pruneHorizon: pruneHorizon,
          ),
        );
      }

      final creditEntries = await _mergeBlob<CustomerCreditEntry>(
        incoming: data.customerCreditEntries,
        load: _creditRepo.getAll,
        deleted: _creditRepo.getDeletedIds,
        save: _creditRepo.replaceAll,
        idOf: (e) => e.id,
        versionOf: (e) => e.createdAt,
        appendOnly: true,
      );
      result.customerCreditEntriesImported = creditEntries.length;
      track(SyncCollections.customerCreditEntries, creditEntries);

      var settingsChanged = false;
      final settings = data.shopAppSettings;
      if (settings != null && !settings.isEmpty) {
        settingsChanged = await _shopSettingsService.mergeIncoming(settings);
      }

      if (origin == ImportOrigin.peer) {
        _rememberPeerImports(appliedKeys);
        if (relayKeys.isNotEmpty) await _addPendingCloudRelay(relayKeys);
      }

      result.success = true;
      result.message = 'Sync completed successfully';
      result.changed = result.totalImported > 0 ||
          tombstonesRemoved ||
          freshTombstones.isNotEmpty ||
          settingsChanged;
      // Only wake up the rest of the app (which reloads lists from disk and
      // rebuilds the UI) when this import actually changed local data.
      if (result.totalImported > 0 || tombstonesRemoved || settingsChanged) {
        SyncEventBus.instance.emit(reason: 'import');
      }
      return result;
    } catch (e) {
      debugPrint('Error importing sync data: $e');
      return SyncResult(success: false, message: 'Sync failed: $e');
    }
  }

  /// Read-merge-write for the blob repositories. The local list is read as
  /// late as possible and written straight back (the repositories update
  /// their in-memory cache synchronously on save), keeping the window for a
  /// concurrent local edit to one microtask.
  Future<List<String>> _mergeBlob<T>({
    required List<T> incoming,
    required Future<List<T>> Function() load,
    required Future<List<String>> Function() deleted,
    required Future<bool> Function(List<T>) save,
    required String Function(T) idOf,
    required DateTime Function(T) versionOf,
    bool appendOnly = false,
  }) async {
    if (incoming.isEmpty) return const <String>[];
    final deletedIds = (await deleted()).toSet();
    final outcome = SyncMerge.newerWins<T>(
      existing: await load(),
      incoming: incoming,
      idOf: idOf,
      versionOf: versionOf,
      deletedIds: deletedIds,
      appendOnly: appendOnly,
    );
    if (!outcome.changed) return const <String>[];
    if (!await save(outcome.merged)) {
      throw StateError('Failed to save merged ${T.toString()} records.');
    }
    return outcome.applied.map(idOf).toList();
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
    final id = prefs.getString(localDataShopIdKey)?.trim();
    return (id == null || id.isEmpty) ? null : id;
  }

  Future<void> setLocalDataShopId(String shopId) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(localDataShopIdKey, shopId);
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
    await prefs.setStringList(_inheritedTombstonesKey, inherited);
    await prefs.setString(_adoptedShopIdKey, shopId);
    await setLocalDataShopId(shopId);
    return ShopDataCheck.adopted;
  }

  /// When the local data was adopted for [shopId] since the cloud uploader
  /// last started it from scratch: the tombstone keys inherited from the
  /// previous shop (possibly empty). Null when there is nothing pending.
  Future<List<String>?> pendingAdoption(String shopId) async {
    final prefs = await SharedPreferences.getInstance();
    if (prefs.getString(_adoptedShopIdKey) != shopId) return null;
    return prefs.getStringList(_inheritedTombstonesKey) ?? const <String>[];
  }

  /// The cloud uploader handled the adoption of [shopId].
  Future<void> completeAdoption(String shopId) async {
    final prefs = await SharedPreferences.getInstance();
    if (prefs.getString(_adoptedShopIdKey) != shopId) return;
    await prefs.remove(_adoptedShopIdKey);
    await prefs.remove(_inheritedTombstonesKey);
  }

  /// Whether this phone holds any shop business data. Categories are
  /// ignored because fresh installs seed default categories.
  Future<bool> hasLocalBusinessData() async {
    if ((await _productRepo.getAllProducts()).isNotEmpty) return true;
    if ((await _customerRepo.getAllCustomers()).isNotEmpty) return true;
    if ((await _expenseRepo.getAllExpenses()).isNotEmpty) return true;
    if ((await _employeeRepo.getAllEmployees()).isNotEmpty) return true;
    if ((await _storeRepo.getAllStores()).isNotEmpty) return true;
    if ((await _creditRepo.getAll()).isNotEmpty) return true;
    return await _saleRepo.getTotalSalesCount() > 0;
  }

  /// Wipes the local business data (catalog, sales, customers, ledgers) so
  /// this phone can start clean for another shop. Tombstone lists are kept
  /// (ids are unique, so they cannot affect another shop's records) and the
  /// shop settings are marked unversioned so the new shop's copy wins.
  Future<void> clearLocalBusinessData() {
    return runExclusive(() async {
      await _productRepo.replaceAllProducts(const []);
      await _categoryRepo.replaceAllCategories(const []);
      await _customerRepo.replaceAllCustomers(const []);
      await _employeeRepo.replaceAllEmployees(const []);
      await _expenseRepo.replaceAllExpenses(const []);
      await _storeRepo.replaceAllStores(const []);
      await _movementRepo.replaceAllMovements(const []);
      await _creditRepo.replaceAll(const []);
      await _saleRepo.clearAllLocalSales();
      await _shopSettingsService.resetLocalVersion();
      await _resetPendingCloudRelay();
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
      customerCreditEntriesImported;

  Map<String, dynamic> toMap() {
    return {
      'success': success,
      'message': message,
      'productsImported': productsImported,
      'categoriesImported': categoriesImported,
      'customersImported': customersImported,
      'employeesImported': employeesImported,
      'expensesImported': expensesImported,
      'salesImported': salesImported,
      'storesImported': storesImported,
      'inventoryMovementsImported': inventoryMovementsImported,
      'customerCreditEntriesImported': customerCreditEntriesImported,
      'totalImported': totalImported,
    };
  }
}
