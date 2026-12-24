import 'category.dart';
import 'customer.dart';
import 'customer_credit_entry.dart';
import 'customer_payment_entry.dart';
import 'employee.dart';
import 'expense.dart';
import 'inventory_movement.dart';
import 'product.dart';
import 'sale.dart';
import 'store.dart';
import 'stock_invoice.dart';
import 'shop_app_settings.dart';

/// Envelope for all synced data.
///
/// Carries inventory movements and per-entity tombstone lists. All optional
/// fields use empty-list defaults so older LAN peers that send a v1 payload
/// (or leftover money fields) continue to deserialize cleanly.
class SyncData {
  final List<Product> products;
  final List<Category> categories;
  final List<Customer> customers;
  final List<Employee> employees;
  final List<Expense> expenses;
  final List<Sale> sales;
  final List<Store> stores;
  final List<InventoryMovement> inventoryMovements;
  final List<CustomerCreditEntry> customerCreditEntries;

  /// Repayment log. Older versions ignore the key (unknown JSON keys are
  /// skipped by their parser), so adding it is harmless to them.
  final List<CustomerPaymentEntry> customerPayments;

  /// Stock invoices (in store, came in, sold). Older versions ignore them.
  final List<StockInvoice> stockInvoices;

  final List<String> deletedProductIds;
  final List<String> deletedCategoryIds;
  final List<String> deletedCustomerIds;
  final List<String> deletedEmployeeIds;
  final List<String> deletedExpenseIds;
  final List<String> deletedStoreIds;
  final List<String> deletedCustomerCreditEntryIds;
  final List<String> deletedCustomerPaymentIds;
  final List<String> deletedStockInvoiceIds;
  final List<String> deletedSaleIds;

  final ShopAppSettings? shopAppSettings;
  final DateTime syncTimestamp;
  final String deviceId;
  final String syncVersion;

  SyncData({
    required this.products,
    required this.categories,
    required this.customers,
    required this.employees,
    required this.expenses,
    required this.sales,
    required this.stores,
    this.inventoryMovements = const [],
    this.customerCreditEntries = const [],
    this.customerPayments = const [],
    this.stockInvoices = const [],
    this.deletedProductIds = const [],
    this.deletedCategoryIds = const [],
    this.deletedCustomerIds = const [],
    this.deletedEmployeeIds = const [],
    this.deletedExpenseIds = const [],
    this.deletedStoreIds = const [],
    this.deletedCustomerCreditEntryIds = const [],
    this.deletedCustomerPaymentIds = const [],
    this.deletedStockInvoiceIds = const [],
    this.deletedSaleIds = const [],
    this.shopAppSettings,
    DateTime? syncTimestamp,
    required this.deviceId,
    this.syncVersion = '2.0.0',
  }) : syncTimestamp = syncTimestamp ?? DateTime.now();

  Map<String, dynamic> toJson() {
    return {
      'products': products.map((p) => p.toMap()).toList(),
      'categories': categories.map((c) => c.toMap()).toList(),
      'customers': customers.map((c) => c.toMap()).toList(),
      'employees': employees.map((e) => e.toMap()).toList(),
      'expenses': expenses.map((e) => e.toMap()).toList(),
      'sales': sales.map((s) => s.toMap()).toList(),
      'stores': stores.map((s) => s.toMap()).toList(),
      'inventoryMovements': inventoryMovements.map((m) => m.toMap()).toList(),
      'customerCreditEntries':
          customerCreditEntries.map((e) => e.toMap()).toList(),
      'customerPayments': customerPayments.map((e) => e.toMap()).toList(),
      'stockInvoices': stockInvoices.map((e) => e.toMap()).toList(),
      'deletedProductIds': deletedProductIds,
      'deletedCategoryIds': deletedCategoryIds,
      'deletedCustomerIds': deletedCustomerIds,
      'deletedEmployeeIds': deletedEmployeeIds,
      'deletedExpenseIds': deletedExpenseIds,
      'deletedStoreIds': deletedStoreIds,
      'deletedCustomerCreditEntryIds': deletedCustomerCreditEntryIds,
      'deletedCustomerPaymentIds': deletedCustomerPaymentIds,
      'deletedStockInvoiceIds': deletedStockInvoiceIds,
      'deletedSaleIds': deletedSaleIds,
      if (shopAppSettings != null) 'shopAppSettings': shopAppSettings!.toJson(),
      'syncTimestamp': syncTimestamp.toIso8601String(),
      'deviceId': deviceId,
      'syncVersion': syncVersion,
    };
  }

  factory SyncData.fromJson(Map<String, dynamic> json) {
    try {
      final rawExpenses = (json['expenses'] ?? json['expances']) as List? ?? [];
      final expenses = <Expense>[];
      for (final item in rawExpenses) {
        if (item is! Map) {
          continue;
        }
        try {
          expenses.add(Expense.fromMap(Map<String, dynamic>.from(item)));
        } catch (e) {
          print('Skipping invalid expense in sync payload: $e');
        }
      }

      return SyncData(
        products: _decodeList(
          json['products'],
          (m) => Product.fromMap(m),
        ),
        categories: _decodeList(
          json['categories'],
          (m) => Category.fromMap(m),
        ),
        customers: _decodeList(
          json['customers'],
          (m) => Customer.fromMap(m),
        ),
        employees: _decodeList(
          json['employees'],
          (m) => Employee.fromMap(m),
        ),
        expenses: expenses,
        sales: _decodeList(
          json['sales'],
          (m) => Sale.fromMap(m),
        ),
        stores: _decodeList(
          json['stores'],
          (m) => Store.fromMap(m),
        ),
        inventoryMovements: _decodeList(
          json['inventoryMovements'],
          (m) => InventoryMovement.fromMap(m),
        ),
        customerCreditEntries: _decodeList(
          json['customerCreditEntries'],
          (m) => CustomerCreditEntry.fromMap(m),
        ),
        customerPayments: _decodeList(
          json['customerPayments'],
          (m) => CustomerPaymentEntry.fromMap(m),
        ),
        stockInvoices: _decodeList(
          json['stockInvoices'],
          (m) => StockInvoice.fromMap(m),
        ),
        deletedProductIds: _decodeIds(json['deletedProductIds']),
        deletedCategoryIds: _decodeIds(json['deletedCategoryIds']),
        deletedCustomerIds: _decodeIds(json['deletedCustomerIds']),
        deletedEmployeeIds: _decodeIds(json['deletedEmployeeIds']),
        deletedExpenseIds: _decodeIds(json['deletedExpenseIds']),
        deletedStoreIds: _decodeIds(json['deletedStoreIds']),
        deletedCustomerCreditEntryIds:
            _decodeIds(json['deletedCustomerCreditEntryIds']),
        deletedCustomerPaymentIds:
            _decodeIds(json['deletedCustomerPaymentIds']),
        deletedStockInvoiceIds: _decodeIds(json['deletedStockInvoiceIds']),
        deletedSaleIds: _decodeIds(json['deletedSaleIds']),
        shopAppSettings: json['shopAppSettings'] is Map
            ? ShopAppSettings.fromJson(
                Map<String, dynamic>.from(json['shopAppSettings'] as Map),
              )
            : null,
        syncTimestamp: json['syncTimestamp'] != null
            ? DateTime.parse(json['syncTimestamp'] as String)
            : DateTime.now(),
        deviceId: json['deviceId'] as String? ?? 'unknown',
        syncVersion: json['syncVersion'] as String? ?? '1.0.0',
      );
    } catch (e) {
      print('Error parsing SyncData from JSON: $e');
      rethrow;
    }
  }

  int get totalItems =>
      products.length +
      categories.length +
      customers.length +
      employees.length +
      expenses.length +
      sales.length +
      stores.length +
      inventoryMovements.length +
      customerCreditEntries.length +
      customerPayments.length +
      stockInvoices.length;

  /// No entity records (tombstones / shop settings may still be present).
  bool get isEmpty => totalItems == 0;

  /// Anything an import could apply: records, tombstones or shop settings.
  bool get hasContent =>
      !isEmpty ||
      shopAppSettings != null ||
      tombstonesByCollection().values.any((ids) => ids.isNotEmpty);

  /// Every entity in this payload as a [SyncRecord] (collection, id,
  /// version). Lets cloud push / pull treat all entity types through one
  /// table instead of one hand-written loop per type.
  List<SyncRecord> records() => [
        for (final v in products) SyncRecord.of(SyncCollections.products, v),
        for (final v in categories)
          SyncRecord.of(SyncCollections.categories, v),
        for (final v in customers) SyncRecord.of(SyncCollections.customers, v),
        for (final v in employees) SyncRecord.of(SyncCollections.employees, v),
        for (final v in expenses) SyncRecord.of(SyncCollections.expenses, v),
        for (final v in sales) SyncRecord.of(SyncCollections.sales, v),
        for (final v in stores) SyncRecord.of(SyncCollections.stores, v),
        for (final v in inventoryMovements)
          SyncRecord.of(SyncCollections.inventoryMovements, v),
        for (final v in customerCreditEntries)
          SyncRecord.of(SyncCollections.customerCreditEntries, v),
        for (final v in customerPayments)
          SyncRecord.of(SyncCollections.customerPayments, v),
        for (final v in stockInvoices)
          SyncRecord.of(SyncCollections.stockInvoices, v),
      ];

  /// Tombstoned ids keyed by collection.
  Map<String, List<String>> tombstonesByCollection() => {
        SyncCollections.products: deletedProductIds,
        SyncCollections.categories: deletedCategoryIds,
        SyncCollections.customers: deletedCustomerIds,
        SyncCollections.employees: deletedEmployeeIds,
        SyncCollections.expenses: deletedExpenseIds,
        SyncCollections.sales: deletedSaleIds,
        SyncCollections.stores: deletedStoreIds,
        SyncCollections.customerCreditEntries: deletedCustomerCreditEntryIds,
        SyncCollections.customerPayments: deletedCustomerPaymentIds,
        SyncCollections.stockInvoices: deletedStockInvoiceIds,
      };

  /// One payload holding all of [parts] (oldest first): the newest version
  /// of each record (the later part on a tie), every tombstone, and the
  /// newest shop settings. Importing it once does what importing the parts
  /// one by one would, for a fraction of the work.
  static SyncData merge(List<SyncData> parts) {
    if (parts.length == 1) return parts.single;
    final records = <String, SyncRecord>{};
    final tombstones = <String, Set<String>>{};
    ShopAppSettings? settings;
    for (final part in parts) {
      for (final record in part.records()) {
        final have = records[record.key];
        if (have == null || !record.version.isBefore(have.version)) {
          records[record.key] = record;
        }
      }
      part.tombstonesByCollection().forEach((collection, ids) {
        if (ids.isEmpty) return;
        tombstones.putIfAbsent(collection, () => <String>{}).addAll(ids);
      });
      final s = part.shopAppSettings;
      if (s != null && (settings == null || !s.updatedAt.isBefore(settings.updatedAt))) {
        settings = s;
      }
    }
    final builder = SyncDataBuilder();
    records.values.forEach(builder.add);
    tombstones.forEach((collection, ids) {
      for (final id in ids) {
        builder.addTombstone(collection, id);
      }
    });
    return builder.build(
      deviceId: parts.isEmpty ? '' : parts.last.deviceId,
      settings: settings,
    );
  }

  SyncData copyWith({
    List<Product>? products,
    List<Category>? categories,
    List<Customer>? customers,
    List<Employee>? employees,
    List<Expense>? expenses,
    List<Sale>? sales,
    List<Store>? stores,
    List<InventoryMovement>? inventoryMovements,
    List<CustomerCreditEntry>? customerCreditEntries,
    List<CustomerPaymentEntry>? customerPayments,
    List<StockInvoice>? stockInvoices,
    List<String>? deletedProductIds,
    List<String>? deletedCategoryIds,
    List<String>? deletedCustomerIds,
    List<String>? deletedEmployeeIds,
    List<String>? deletedExpenseIds,
    List<String>? deletedStoreIds,
    List<String>? deletedCustomerCreditEntryIds,
    List<String>? deletedCustomerPaymentIds,
    List<String>? deletedStockInvoiceIds,
    List<String>? deletedSaleIds,
    ShopAppSettings? shopAppSettings,
    DateTime? syncTimestamp,
    String? deviceId,
    String? syncVersion,
  }) {
    return SyncData(
      products: products ?? this.products,
      categories: categories ?? this.categories,
      customers: customers ?? this.customers,
      employees: employees ?? this.employees,
      expenses: expenses ?? this.expenses,
      sales: sales ?? this.sales,
      stores: stores ?? this.stores,
      inventoryMovements: inventoryMovements ?? this.inventoryMovements,
      customerCreditEntries:
          customerCreditEntries ?? this.customerCreditEntries,
      customerPayments: customerPayments ?? this.customerPayments,
      stockInvoices: stockInvoices ?? this.stockInvoices,
      deletedProductIds: deletedProductIds ?? this.deletedProductIds,
      deletedCategoryIds: deletedCategoryIds ?? this.deletedCategoryIds,
      deletedCustomerIds: deletedCustomerIds ?? this.deletedCustomerIds,
      deletedEmployeeIds: deletedEmployeeIds ?? this.deletedEmployeeIds,
      deletedExpenseIds: deletedExpenseIds ?? this.deletedExpenseIds,
      deletedStoreIds: deletedStoreIds ?? this.deletedStoreIds,
      deletedCustomerCreditEntryIds:
          deletedCustomerCreditEntryIds ?? this.deletedCustomerCreditEntryIds,
      deletedCustomerPaymentIds:
          deletedCustomerPaymentIds ?? this.deletedCustomerPaymentIds,
      deletedStockInvoiceIds:
          deletedStockInvoiceIds ?? this.deletedStockInvoiceIds,
      deletedSaleIds: deletedSaleIds ?? this.deletedSaleIds,
      shopAppSettings: shopAppSettings ?? this.shopAppSettings,
      syncTimestamp: syncTimestamp ?? this.syncTimestamp,
      deviceId: deviceId ?? this.deviceId,
      syncVersion: syncVersion ?? this.syncVersion,
    );
  }
}

/// Entity collection keys shared by LAN and cloud sync. Identical to the
/// Firestore subcollection names under `/shops/{shopId}`.
class SyncCollections {
  const SyncCollections._();

  static const String products = 'products';
  static const String categories = 'categories';
  static const String customers = 'customers';
  static const String employees = 'employees';
  static const String expenses = 'expenses';
  static const String sales = 'sales';
  static const String stores = 'stores';
  static const String inventoryMovements = 'inventoryMovements';
  static const String customerCreditEntries = 'customerCreditEntries';
  static const String customerPayments = 'customerPayments';
  static const String stockInvoices = 'stockInvoices';

  static const List<String> all = <String>[
    products,
    categories,
    customers,
    employees,
    expenses,
    sales,
    stores,
    inventoryMovements,
    customerCreditEntries,
    customerPayments,
    stockInvoices,
  ];

  /// Collections no page writes or reads any more (the old Employees and
  /// Stores screens). Their records still import and relay over LAN, so
  /// older phones keep working, but cloud sync neither listens to nor
  /// uploads them: two Firestore listeners per device for nothing.
  static const Set<String> lanOnly = <String>{employees, stores};

  /// Collections cloud sync listens to and uploads: [all] minus [lanOnly].
  static const List<String> cloud = <String>[
    products,
    categories,
    customers,
    expenses,
    sales,
    inventoryMovements,
    customerCreditEntries,
    customerPayments,
    stockInvoices,
  ];

  /// Immutable ledgers: written once, never edited. Versioned by createdAt.
  static const Set<String> appendOnly = <String>{
    inventoryMovements,
    customerCreditEntries,
    customerPayments,
    stockInvoices,
  };

  /// Stable `collection/id` key used by sync bookkeeping maps and sets.
  static String key(String collection, String id) => '$collection/$id';
}

/// One entity of a sync payload with the version used for newest-wins
/// merges (`updatedAt`, or `createdAt` for append-only ledgers).
class SyncRecord {
  const SyncRecord({
    required this.collection,
    required this.id,
    required this.version,
    required this.value,
  });

  final String collection;
  final String id;
  final DateTime version;

  /// The model object (Product, Sale, ...).
  final Object value;

  String get key => SyncCollections.key(collection, id);

  /// Builds a record for a model object of [collection].
  static SyncRecord of(String collection, Object value) {
    final (String id, DateTime version) = switch (value) {
      Product v => (v.id, v.updatedAt),
      Category v => (v.id, v.updatedAt),
      Customer v => (v.id, v.updatedAt),
      Employee v => (v.id, v.updatedAt),
      Expense v => (v.id, v.updatedAt),
      Sale v => (v.id, v.updatedAt),
      Store v => (v.id, v.updatedAt),
      InventoryMovement v => (v.id, v.createdAt),
      CustomerCreditEntry v => (v.id, v.createdAt),
      CustomerPaymentEntry v => (v.id, v.createdAt),
      StockInvoice v => (v.id, v.createdAt),
      _ => throw ArgumentError('Unsupported sync value: ${value.runtimeType}'),
    };
    return SyncRecord(
      collection: collection,
      id: id,
      version: version,
      value: value,
    );
  }

  /// Decodes a model map (the shape produced by `toMap`) of [collection].
  /// Returns null for malformed maps or unknown collections.
  static SyncRecord? fromMap(String collection, Map<String, dynamic> map) {
    try {
      final Object value = switch (collection) {
        SyncCollections.products => Product.fromMap(map),
        SyncCollections.categories => Category.fromMap(map),
        SyncCollections.customers => Customer.fromMap(map),
        SyncCollections.employees => Employee.fromMap(map),
        SyncCollections.expenses => Expense.fromMap(map),
        SyncCollections.sales => Sale.fromMap(map),
        SyncCollections.stores => Store.fromMap(map),
        SyncCollections.inventoryMovements => InventoryMovement.fromMap(map),
        SyncCollections.customerCreditEntries =>
          CustomerCreditEntry.fromMap(map),
        SyncCollections.customerPayments => CustomerPaymentEntry.fromMap(map),
        SyncCollections.stockInvoices => StockInvoice.fromMap(map),
        _ => throw ArgumentError('Unknown collection $collection'),
      };
      return of(collection, value);
    } catch (_) {
      return null;
    }
  }

  Map<String, dynamic> toMap() => switch (value) {
        Product v => v.toMap(),
        Category v => v.toMap(),
        Customer v => v.toMap(),
        Employee v => v.toMap(),
        Expense v => v.toMap(),
        Sale v => v.toMap(),
        Store v => v.toMap(),
        InventoryMovement v => v.toMap(),
        CustomerCreditEntry v => v.toMap(),
        CustomerPaymentEntry v => v.toMap(),
        StockInvoice v => v.toMap(),
        _ =>
          throw ArgumentError('Unsupported sync value: ${value.runtimeType}'),
      };
}

/// Accumulates decoded records / tombstones (e.g. from Firestore snapshots)
/// into a [SyncData] envelope.
class SyncDataBuilder {
  final Map<String, List<Object>> _items = {};
  final Map<String, List<String>> _tombstones = {};

  bool get isEmpty => _items.isEmpty && _tombstones.isEmpty;

  void add(SyncRecord record) {
    _items.putIfAbsent(record.collection, () => <Object>[]).add(record.value);
  }

  void addTombstone(String collection, String id) {
    _tombstones.putIfAbsent(collection, () => <String>[]).add(id);
  }

  SyncData build({required String deviceId, ShopAppSettings? settings}) {
    List<T> items<T>(String c) =>
        (_items[c] ?? const <Object>[]).whereType<T>().toList();
    List<String> dead(String c) => _tombstones[c] ?? const <String>[];
    return SyncData(
      products: items<Product>(SyncCollections.products),
      categories: items<Category>(SyncCollections.categories),
      customers: items<Customer>(SyncCollections.customers),
      employees: items<Employee>(SyncCollections.employees),
      expenses: items<Expense>(SyncCollections.expenses),
      sales: items<Sale>(SyncCollections.sales),
      stores: items<Store>(SyncCollections.stores),
      inventoryMovements:
          items<InventoryMovement>(SyncCollections.inventoryMovements),
      customerCreditEntries:
          items<CustomerCreditEntry>(SyncCollections.customerCreditEntries),
      customerPayments:
          items<CustomerPaymentEntry>(SyncCollections.customerPayments),
      stockInvoices: items<StockInvoice>(SyncCollections.stockInvoices),
      deletedProductIds: dead(SyncCollections.products),
      deletedCategoryIds: dead(SyncCollections.categories),
      deletedCustomerIds: dead(SyncCollections.customers),
      deletedEmployeeIds: dead(SyncCollections.employees),
      deletedExpenseIds: dead(SyncCollections.expenses),
      deletedStoreIds: dead(SyncCollections.stores),
      deletedCustomerCreditEntryIds:
          dead(SyncCollections.customerCreditEntries),
      deletedCustomerPaymentIds: dead(SyncCollections.customerPayments),
      deletedStockInvoiceIds: dead(SyncCollections.stockInvoices),
      deletedSaleIds: dead(SyncCollections.sales),
      shopAppSettings: settings,
      deviceId: deviceId,
    );
  }
}

/// Result of [SyncMerge.newerWins].
class SyncMergeOutcome<T> {
  const SyncMergeOutcome({required this.merged, required this.applied});

  /// Existing items with incoming winners applied (insertion order kept,
  /// new ids appended).
  final List<T> merged;

  /// Incoming items that were inserted or replaced an older local copy.
  final List<T> applied;

  bool get changed => applied.isNotEmpty;
}

/// Pure upsert-merge used by every sync import: by id, newest version wins,
/// tombstoned ids are never resurrected, and nothing local is dropped.
class SyncMerge {
  const SyncMerge._();

  /// [skipInsert] only keeps unknown ids out (e.g. evicted sales); a newer
  /// version of a record that exists locally always applies.
  static SyncMergeOutcome<T> newerWins<T>({
    required Iterable<T> existing,
    required Iterable<T> incoming,
    required String Function(T) idOf,
    required DateTime Function(T) versionOf,
    Set<String> deletedIds = const <String>{},
    bool appendOnly = false,
    bool Function(T item)? skipInsert,
  }) {
    final byId = <String, T>{for (final e in existing) idOf(e): e};
    final applied = <String, T>{};
    for (final item in incoming) {
      final id = idOf(item);
      if (deletedIds.contains(id)) continue;
      final current = byId[id];
      if (current == null && skipInsert != null && skipInsert(item)) continue;
      if (current == null ||
          (!appendOnly && versionOf(item).isAfter(versionOf(current)))) {
        byId[id] = item;
        applied[id] = item;
      }
    }
    return SyncMergeOutcome<T>(
      merged: byId.values.toList(),
      applied: applied.values.toList(),
    );
  }
}

List<T> _decodeList<T>(
  dynamic raw,
  T Function(Map<String, dynamic>) build,
) {
  if (raw is! List) return const [];
  final out = <T>[];
  for (final item in raw) {
    if (item is! Map) continue;
    try {
      out.add(build(Map<String, dynamic>.from(item)));
    } catch (_) {
      // Skip malformed entry.
    }
  }
  return out;
}

List<String> _decodeIds(dynamic raw) {
  if (raw is! List) return const [];
  return raw.map((e) => e.toString()).toList();
}
