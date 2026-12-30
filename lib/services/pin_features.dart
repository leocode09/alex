import 'package:flutter/material.dart';

import '../models/license_policy.dart';

/// Keys of the PIN preferences that guard a real action. The stored map
/// (`pin_preferences`, also published in the shop PIN doc) uses these
/// strings; never rename them.
abstract final class PinKeys {
  static const login = 'login';
  static const settings = 'settings';
  static const changePin = 'changePin';
  static const clearAllData = 'clearAllData';

  static const createSale = 'createSale';
  static const viewSalesHistory = 'viewSalesHistory';
  static const editReceipt = 'editReceipt';
  static const deleteReceipt = 'deleteReceipt';
  static const applyDiscount = 'applyDiscount';

  static const addProduct = 'addProduct';
  static const editProduct = 'editProduct';
  static const deleteProduct = 'deleteProduct';
  static const viewProductDetails = 'viewProductDetails';
  static const adjustStock = 'adjustStock';
  static const scanBarcode = 'scanBarcode';

  static const viewStockReceipts = 'viewStockReceipts';
  static const countStock = 'countStock';
  static const receiveStock = 'receiveStock';
  static const editStockReceipt = 'editStockReceipt';
  static const deleteStockReceipt = 'deleteStockReceipt';
  static const viewDaySales = 'viewDaySales';

  static const viewCategories = 'viewCategories';
  static const addCategory = 'addCategory';
  static const editCategory = 'editCategory';
  static const deleteCategory = 'deleteCategory';

  static const viewCustomers = 'viewCustomers';
  static const addCustomer = 'addCustomer';
  static const editCustomer = 'editCustomer';
  static const deleteCustomer = 'deleteCustomer';

  static const reports = 'reports';
  static const viewFinancialReports = 'viewFinancialReports';
  static const viewInventoryReports = 'viewInventoryReports';

  static const hardwareSetup = 'hardwareSetup';
  static const dataSync = 'dataSync';
  static const receiptSettings = 'receiptSettings';
  static const rewardsSettings = 'rewardsSettings';
}

/// One PIN-guarded action.
@immutable
class PinFeature {
  const PinFeature(
    this.key,
    this.title,
    this.subtitle, {
    this.defaultRequired = false,
    this.forcedBy,
    this.inherits = const [],
  });

  final String key;
  final String title;
  final String subtitle;
  final bool defaultRequired;

  /// The license feature whose admin "Force PIN" flag also requires the
  /// PIN for this action, if any.
  final FeatureKey? forcedBy;

  /// Keys that guarded this action before it had its own (1.2.1). While the
  /// owner has not chosen for it, it needs the PIN when any of them does,
  /// so an update never opens what was locked.
  final List<String> inherits;
}

/// A group of PIN-guarded actions, shown together in the editor.
@immutable
class PinFeatureGroup {
  const PinFeatureGroup({
    required this.title,
    required this.icon,
    required this.features,
    this.hideLabel,
    this.legacyVisibilityKeys = const [],
  });

  final String title;
  final IconData icon;
  final List<PinFeature> features;

  /// When set, the group has a "show in the app" switch with this label.
  /// It writes the `visible_*` flag of every key in the group, which is
  /// what the router gate and the navigation bar read.
  final String? hideLabel;

  /// Keys that are no longer PIN features but that earlier releases still
  /// count when deciding whether this group's tab is visible (any visible
  /// key keeps the tab). The visibility switch writes their `visible_*`
  /// flag too, so hiding a tab also hides it on staff phones that have not
  /// updated yet. This version's gate ignores them.
  final List<String> legacyVisibilityKeys;

  bool get canHide => hideLabel != null;

  Iterable<String> get keys => features.map((f) => f.key);

  /// Every key whose `visible_*` flag the visibility switch writes.
  Iterable<String> get visibilityKeys => [...keys, ...legacyVisibilityKeys];
}

/// The single declarative list of PIN preferences: the editor, the
/// defaults, the admin "Force PIN" mapping and the gate's visibility
/// groups all come from it.
abstract final class PinFeatures {
  static const List<PinFeatureGroup> groups = [
    PinFeatureGroup(
      title: 'App and settings',
      icon: Icons.lock_outline,
      features: [
        PinFeature(PinKeys.login, 'Open the app',
            'Ask for the PIN when ALEX starts',
            defaultRequired: true),
        PinFeature(PinKeys.settings, 'Open More',
            'Ask for the PIN before opening the More tab'),
        PinFeature(PinKeys.changePin, 'Change PIN',
            'Ask for the current PIN before changing it',
            defaultRequired: true),
        PinFeature(PinKeys.clearAllData, 'Clear all data',
            'Ask for the PIN before wiping this device',
            defaultRequired: true),
        PinFeature(PinKeys.rewardsSettings, 'Customer rewards',
            'Ask for the PIN before changing the reward rule'),
      ],
    ),
    PinFeatureGroup(
      title: 'Sales',
      icon: Icons.point_of_sale_outlined,
      hideLabel: 'Show the Sales tab',
      legacyVisibilityKeys: ['issueRefund'],
      features: [
        PinFeature(PinKeys.createSale, 'Complete a sale',
            'Ask for the PIN when tapping Pay',
            forcedBy: FeatureKey.sales),
        PinFeature(PinKeys.viewSalesHistory, 'View receipts',
            'Ask for the PIN before opening past receipts',
            forcedBy: FeatureKey.sales),
        PinFeature(PinKeys.editReceipt, 'Edit receipts',
            'Ask for the PIN before changing a receipt',
            forcedBy: FeatureKey.sales),
        PinFeature(PinKeys.deleteReceipt, 'Delete receipts',
            'Ask for the PIN before deleting a receipt',
            forcedBy: FeatureKey.sales),
        PinFeature(PinKeys.applyDiscount, 'Discounts and credit',
            'Ask for the PIN before giving a discount or using store credit',
            forcedBy: FeatureKey.sales),
      ],
    ),
    PinFeatureGroup(
      title: 'Products',
      icon: Icons.inventory_2_outlined,
      hideLabel: 'Show the Inventory tab',
      legacyVisibilityKeys: [PinKeys.scanBarcode],
      features: [
        PinFeature(PinKeys.addProduct, 'Add products', 'Create new products',
            forcedBy: FeatureKey.inventoryEdit),
        PinFeature(PinKeys.editProduct, 'Edit products',
            'Change names, prices and packages',
            forcedBy: FeatureKey.inventoryEdit),
        PinFeature(PinKeys.deleteProduct, 'Delete products',
            'Remove products from the catalog',
            forcedBy: FeatureKey.inventoryEdit),
        PinFeature(PinKeys.viewProductDetails, 'Product details',
            'Open a product to see its cost and history',
            forcedBy: FeatureKey.inventoryEdit),
        PinFeature(PinKeys.adjustStock, 'Adjust stock',
            'Add, set or correct stock on the product pages',
            forcedBy: FeatureKey.inventoryEdit),
      ],
    ),
    PinFeatureGroup(
      title: 'Stock receipts',
      icon: Icons.receipt_long_outlined,
      hideLabel: 'Show stock receipts',
      features: [
        PinFeature(PinKeys.viewStockReceipts, 'Open stock receipts',
            'See, share and print what is in store, came in and sold'),
        PinFeature(PinKeys.countStock, 'Add In store',
            'Count what is left, which makes the Sold receipt',
            forcedBy: FeatureKey.inventoryEdit,
            inherits: [PinKeys.adjustStock, PinKeys.createSale]),
        PinFeature(PinKeys.receiveStock, 'Add Came in',
            'Write the goods that arrived',
            forcedBy: FeatureKey.inventoryEdit,
            inherits: [PinKeys.adjustStock]),
        PinFeature(PinKeys.editStockReceipt, 'Edit stock receipts',
            'Change the numbers of the newest receipt',
            forcedBy: FeatureKey.inventoryEdit,
            inherits: [
              PinKeys.adjustStock,
              PinKeys.createSale,
              PinKeys.deleteReceipt,
            ]),
        PinFeature(PinKeys.deleteStockReceipt, 'Delete stock receipts',
            'Delete the newest receipt, with the sale it made',
            forcedBy: FeatureKey.inventoryEdit,
            inherits: [PinKeys.adjustStock, PinKeys.deleteReceipt]),
        PinFeature(PinKeys.viewDaySales, "Today's sales",
            'See what each day sold, with its total and profit',
            forcedBy: FeatureKey.sales,
            inherits: [PinKeys.viewSalesHistory]),
      ],
    ),
    PinFeatureGroup(
      title: 'Categories',
      icon: Icons.category_outlined,
      hideLabel: 'Show Categories',
      features: [
        PinFeature(PinKeys.viewCategories, 'View categories',
            'Open the category list'),
        PinFeature(PinKeys.addCategory, 'Add categories',
            'Create new categories'),
        PinFeature(PinKeys.editCategory, 'Edit categories',
            'Rename or recolour categories'),
        PinFeature(PinKeys.deleteCategory, 'Delete categories',
            'Remove categories'),
      ],
    ),
    PinFeatureGroup(
      title: 'Customers',
      icon: Icons.people_outline,
      hideLabel: 'Show Customers',
      features: [
        PinFeature(PinKeys.viewCustomers, 'View customers',
            'Open the customer list and profiles'),
        PinFeature(PinKeys.addCustomer, 'Add customers',
            'Create new customers'),
        PinFeature(PinKeys.editCustomer, 'Edit customers',
            'Change details, credit and record repayments'),
        PinFeature(PinKeys.deleteCustomer, 'Delete customers',
            'Remove customers'),
      ],
    ),
    PinFeatureGroup(
      title: 'Reports',
      icon: Icons.assessment_outlined,
      hideLabel: 'Show the Reports tab',
      legacyVisibilityKeys: ['exportReports'],
      features: [
        PinFeature(PinKeys.reports, 'Open reports',
            'Ask for the PIN before opening the Reports tab',
            forcedBy: FeatureKey.reports),
        PinFeature(PinKeys.viewFinancialReports, 'Financial reports',
            'Sales, invoices, profit and expenses',
            forcedBy: FeatureKey.reports),
        PinFeature(PinKeys.viewInventoryReports, 'Inventory reports',
            'Stock value and movements',
            forcedBy: FeatureKey.reports),
      ],
    ),
    PinFeatureGroup(
      title: 'Printer and receipts',
      icon: Icons.print_outlined,
      hideLabel: 'Show printer setup',
      features: [
        PinFeature(PinKeys.hardwareSetup, 'Printer setup',
            'Pair or change the receipt printer'),
        PinFeature(PinKeys.receiptSettings, 'Receipt settings',
            'Change the receipt header and currency'),
      ],
    ),
    PinFeatureGroup(
      title: 'Sync',
      icon: Icons.sync,
      hideLabel: 'Show sync settings',
      features: [
        PinFeature(PinKeys.dataSync, 'Sync settings',
            'Open LAN and cloud sync',
            forcedBy: FeatureKey.cloudSync),
      ],
    ),
  ];

  /// The group a key belongs to.
  static PinFeatureGroup groupOf(String key) =>
      groups.firstWhere((g) => g.keys.contains(key));

  static final Map<String, PinFeature> byKey = {
    for (final g in groups)
      for (final f in g.features) f.key: f,
  };

  /// Default "PIN required" value of every key.
  static final Map<String, bool> defaults = {
    for (final f in byKey.values) f.key: f.defaultRequired,
  };

  /// Admin-forceable features (those with at least one guarded action).
  static final Set<FeatureKey> forceable = {
    for (final f in byKey.values)
      if (f.forcedBy != null) f.forcedBy!,
  };
}
