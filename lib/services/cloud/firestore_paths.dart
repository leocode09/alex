/// Central place for Firestore collection / document paths.
///
/// Data is partitioned under `/shops/{shopId}` so multiple isolated shops
/// can live in the same Firebase project.
class FirestorePaths {
  const FirestorePaths._();

  static const String shopsCollection = 'shops';

  /// Top-level collection listing every device install that has booted
  /// the app. Doc id is the per-install UUID. Used by the super admin.
  static const String devicesCollection = 'devices';

  /// Top-level allowlist. Presence of a doc with id == uid grants
  /// super-admin privileges on read/write rules.
  static const String adminsCollection = 'admins';

  /// Top-level per-user profile keyed by the stable Firebase Auth uid
  /// (phone + password login). Stores `phone`, `phoneKey`, `displayName`
  /// and a best-effort pointer to the user's current `shopId` / `role`
  /// so a fresh device can restore membership after logging in.
  static const String usersCollection = 'users';

  /// Per-device / per-shop daily usage counters.
  static const String usageDailySubcollection = 'usageDaily';

  // Subcollection names under /shops/{shopId}
  static const String membersSubcollection = 'members';
  static const String productsSubcollection = 'products';
  static const String categoriesSubcollection = 'categories';
  static const String customersSubcollection = 'customers';
  static const String employeesSubcollection = 'employees';
  static const String expensesSubcollection = 'expenses';
  static const String salesSubcollection = 'sales';
  static const String storesSubcollection = 'stores';
  static const String inventoryMovementsSubcollection = 'inventoryMovements';
  static const String customerCreditEntriesSubcollection =
      'customerCreditEntries';

  /// Repayment log (append-only). Covered by the generic synced-data rule
  /// under `/shops/{shopId}`; older versions never listen to it.
  static const String customerPaymentsSubcollection = 'customerPayments';

  /// Stock invoices (append-only, deletions as tombstones). Same rule.
  static const String stockInvoicesSubcollection = 'stockInvoices';
  static const String settingsSubcollection = 'settings';

  /// Member-only docs under /shops/{shopId}/private (e.g. `lan` holds the
  /// shop's LAN pairing key). Readable by approved and pending members.
  static const String privateSubcollection = 'private';
  static const String lanKeyDoc = 'lan';

  /// `/shops/{shopId}/devices/{installId}`: each approved member's phone
  /// lists itself (name, role, model, last seen) so the owner can give it
  /// its own PIN settings. Covered by the generic synced-data rule; never
  /// synced.
  static const String shopDevicesSubcollection = 'devices';

  /// Top-level `/shopCodes/{CODE}` → `{shopId, name}` lookup used to join a
  /// shop by its code. Readable by direct get only (no listing), so shop
  /// owners' details are never exposed through a directory.
  static const String shopCodesCollection = 'shopCodes';

  /// Collections that receive live snapshot listeners for two-way sync.
  /// [employeesSubcollection] and [storesSubcollection] are left out: no
  /// page uses them any more, so this version neither listens to nor
  /// uploads them (older versions still may; the paths stay valid).
  static const List<String> syncedEntityCollections = <String>[
    productsSubcollection,
    categoriesSubcollection,
    customersSubcollection,
    expensesSubcollection,
    salesSubcollection,
    inventoryMovementsSubcollection,
    customerCreditEntriesSubcollection,
    customerPaymentsSubcollection,
    stockInvoicesSubcollection,
  ];
}
