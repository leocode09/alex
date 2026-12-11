import 'dart:async';
import 'dart:convert';
import 'package:go_router/go_router.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';
import '../../../providers/category_provider.dart';
import '../../../providers/product_provider.dart';
import '../../../providers/sale_provider.dart';
import '../../../providers/inventory_movement_provider.dart';
import '../../../models/customer.dart';
import '../../../models/product.dart';
import '../../../models/sale.dart';
import '../../../models/sync_data.dart';
import '../../../providers/customer_provider.dart';
import '../../../providers/printer_provider.dart';
import '../../../providers/receipt_provider.dart';
import '../../../helpers/license_gate.dart';
import '../../../helpers/pin_protection.dart';
import '../../../models/license_policy.dart';
import '../../../services/bonus_engine.dart';
import '../../../services/pin_service.dart';
import '../../../services/data_sync_triggers.dart';
import '../../../services/identity_label.dart';
import '../../../services/receipt_print_service.dart';
import '../../../services/sync_event_bus.dart';
import 'receipts_page.dart';
import 'widgets/customer_picker_sheet.dart';

class SalesPage extends ConsumerStatefulWidget {
  const SalesPage({super.key});

  @override
  ConsumerState<SalesPage> createState() => _SalesPageState();
}

class _SalesPageState extends ConsumerState<SalesPage>
    with SingleTickerProviderStateMixin {
  final List<Map<String, dynamic>> _cart = [];
  final _searchController = TextEditingController();
  String _selectedCategory = 'All';
  String _paymentMethod = 'Cash';
  final TextEditingController _customerController = TextEditingController();
  Customer? _selectedCustomer;
  double _creditApplied = 0.0;
  final TextEditingController _cashReceivedController = TextEditingController();
  final TextEditingController _creditAppliedController = TextEditingController();
  late TabController _tabController;
  SharedPreferences? _prefs;
  bool _hasLoadedEditingReceipt = false;
  int _previousTabIndex = 0;
  bool _receiptsPinInFlight = false;

  // Debounced search: typing bumps [_searchRevision] after a short pause so
  // only the product grid (wrapped in a ValueListenableBuilder) rebuilds,
  // instead of setState-ing the whole page per keystroke.
  Timer? _searchDebounce;
  final ValueNotifier<int> _searchRevision = ValueNotifier<int>(0);

  // Memoized catalog entries so re-filtering + package expansion only runs
  // when the products list instance, query, or category actually changes.
  List<Product>? _entriesCacheProducts;
  String? _entriesCacheQuery;
  String? _entriesCacheCategory;
  List<_CatalogEntry>? _entriesCache;

  @override
  void initState() {
    super.initState();
    _tabController = TabController(length: 3, vsync: this);
    _tabController.addListener(_handleTabControllerChange);
    _initPrefs();
  }

  @override
  void dispose() {
    _searchDebounce?.cancel();
    _searchRevision.dispose();
    _tabController.removeListener(_handleTabControllerChange);
    _tabController.dispose();
    _searchController.dispose();
    _customerController.dispose();
    _cashReceivedController.dispose();
    _creditAppliedController.dispose();
    super.dispose();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Check if we're editing a receipt and load it into the cart
    _loadEditingReceipt();
  }

  Future<void> _loadEditingReceipt() async {
    final editingReceipt = ref.watch(editingReceiptProvider);
    if (editingReceipt != null && !_hasLoadedEditingReceipt) {
      _hasLoadedEditingReceipt = true;
      // Load the receipt items into the cart
      setState(() {
        _cart.clear();
        for (var item in editingReceipt.items) {
          _cart.add({
            'id': item.productId,
            'name': item.productName,
            'price': item.price,
            'quantity': item.quantity,
            'packageId': item.packageId,
            'packageName': item.packageName,
            'unitsPerPackage': item.unitsPerPackage,
            'costPrice': item.costPrice,
            'stock': null,
          });
        }
        _paymentMethod = editingReceipt.paymentMethod;
        _creditApplied = editingReceipt.creditApplied;
        if (_effectiveCredit > 0) {
          _creditAppliedController.text =
              _effectiveCredit.toStringAsFixed(2);
        }
      });
      _saveCart();
      if (editingReceipt.customerId != null) {
        final repo = ref.read(customerRepositoryProvider);
        final resolved =
            await repo.getCustomerById(editingReceipt.customerId!);
        if (!mounted) return;
        setState(() {
          if (resolved != null) {
            _selectedCustomer = resolved;
            _customerController.text = resolved.name;
          } else {
            _customerController.text =
                editingReceipt.customerNameSnapshot ??
                    editingReceipt.customerId!;
          }
        });
      }
      // Switch to products tab so user can add items
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          _tabController.index = 0;
        }
      });
    } else if (editingReceipt == null && _hasLoadedEditingReceipt) {
      // Reset the flag when editing is cancelled
      _hasLoadedEditingReceipt = false;
    }
  }

  Future<void> _initPrefs() async {
    _prefs = await SharedPreferences.getInstance();
    _loadCart();
  }

  void _loadCart() {
    if (_prefs == null) return;
    final cartString = _prefs!.getString('cart');
    if (cartString != null && mounted) {
      setState(() {
        _cart.clear();
        final List<dynamic> decodedCart = jsonDecode(cartString);
        _cart.addAll(decodedCart.cast<Map<String, dynamic>>());
      });
    }
  }

  Future<void> _saveCart() async {
    if (_prefs == null) return;
    final cartString = jsonEncode(_cart);
    await _prefs!.setString('cart', cartString);
  }

  double get _subtotal {
    return _cart.fold(0.0, (sum, item) {
      final itemPrice = item['price'];
      return sum + (itemPrice * item['quantity']);
    });
  }

  double get _total {
    final t = _subtotal - _effectiveCredit;
    return t < 0 ? 0 : t;
  }

  /// How much the customer is actually paying up-front for the given
  /// payment [method] and [total]. Pay Later books the entire amount as
  /// due. For Cash, a partial cash entry creates a remainder due.
  double _amountPaidFor(String method, double total) {
    if (method == 'Pay Later') return 0.0;
    if (method == 'Cash') {
      final cash = double.tryParse(_cashReceivedController.text);
      if (cash != null && cash > 0 && cash < total) {
        return cash;
      }
    }
    return total;
  }

  double get _maxApplicableCredit {
    if (_selectedCustomer == null) return 0.0;
    final bal = _selectedCustomer!.creditBalance;
    return bal < _subtotal ? bal : _subtotal;
  }

  /// Credit actually applied: what was asked for, capped by the
  /// customer's balance and the current subtotal (the cart may have
  /// shrunk since the amount was typed).
  double get _effectiveCredit {
    final max = _maxApplicableCredit;
    if (_creditApplied <= 0) return 0.0;
    return _creditApplied > max ? max : _creditApplied;
  }

  /// 'All' plus the shop's categories (from the Categories page and from
  /// products). Falls back to 'All' when the selected one disappears.
  List<String> _catalogCategories() {
    final names = <String>{
      ...?ref.watch(categoryNamesProvider).asData?.value,
      ...?ref.watch(categoriesProvider).asData?.value,
    }.toList()
      ..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
    if (_selectedCategory != 'All' && !names.contains(_selectedCategory)) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) setState(() => _selectedCategory = 'All');
      });
    }
    return ['All', ...names];
  }

  void _clampCreditApplied() {
    final max = _maxApplicableCredit;
    if (_creditApplied > max) _creditApplied = max;
    if (_creditApplied < 0) _creditApplied = 0;
  }

  Future<void> _pickCustomer() async {
    final picked = await showCustomerPickerSheet(context);
    if (picked != null) {
      setState(() {
        _selectedCustomer = picked;
        _customerController.text = picked.name;
        _creditApplied = 0.0;
        _creditAppliedController.clear();
      });
    }
  }

  void _clearCustomer() {
    setState(() {
      _selectedCustomer = null;
      _customerController.clear();
      _creditApplied = 0.0;
      _creditAppliedController.clear();
    });
  }

  void _onSearchChanged(String value) {
    _searchDebounce?.cancel();
    _searchDebounce = Timer(const Duration(milliseconds: 220), () {
      if (!mounted) return;
      // Bump the revision so only the product grid rebuilds.
      _searchRevision.value++;
    });
  }

  List<_CatalogEntry> _getFilteredEntries(List<Product> allProducts) {
    final query = _searchController.text.toLowerCase();
    final cached = _entriesCache;
    if (cached != null &&
        identical(_entriesCacheProducts, allProducts) &&
        _entriesCacheQuery == query &&
        _entriesCacheCategory == _selectedCategory) {
      return cached;
    }
    final filtered = allProducts.where((product) {
      final matchesCategory =
          _selectedCategory == 'All' || product.category == _selectedCategory;
      // Same search as the Inventory tab: name, barcode, SKU, category.
      final matchesSearch = productMatchesQuery(product, query);
      return matchesCategory && matchesSearch;
    });
    final entries = <_CatalogEntry>[];
    for (final product in filtered) {
      if (product.packages.isEmpty) {
        entries.add(_CatalogEntry(product));
      } else {
        if (product.price > 0) {
          entries.add(_CatalogEntry(
            product,
            ProductPackage(
              id: productPackageSingleItemId,
              name: 'Single',
              unitsPerPackage: 1,
            ),
          ));
        }
        for (final pkg in product.packages) {
          entries.add(_CatalogEntry(product, pkg));
        }
      }
    }
    _entriesCacheProducts = allProducts;
    _entriesCacheQuery = query;
    _entriesCacheCategory = _selectedCategory;
    _entriesCache = entries;
    return entries;
  }

  int _getCartQuantity(Product product) {
    return _cart.fold<int>(0, (sum, item) {
      if (item['id'] != product.id) return sum;
      final qty = item['quantity'] as int? ?? 0;
      final units = item['unitsPerPackage'] as int?;
      return sum + (units != null ? qty * units : qty);
    });
  }

  int _getEntryCartQuantity(_CatalogEntry entry) {
    final matchPkgId = entry.package?.id;
    return _cart.fold<int>(0, (sum, item) {
      if (item['id'] != entry.product.id) return sum;
      final itemPkgId = item['packageId'] as String?;
      if (itemPkgId != matchPkgId) return sum;
      return sum + (item['quantity'] as int? ?? 0);
    });
  }

  void _removeEntryFromCart(_CatalogEntry entry) {
    final matchPkgId = entry.package?.id;
    setState(() {
      _cart.removeWhere((item) {
        if (item['id'] != entry.product.id) return false;
        final itemPkgId = item['packageId'] as String?;
        return itemPkgId == matchPkgId;
      });
    });
    _saveCart();
    HapticFeedback.mediumImpact();
  }

  void _addToCart(Product product, {ProductPackage? package}) {
    final unitsPerPackage = package?.unitsPerPackage ?? 1;
    final price = package != null
        ? sellingPriceForPackage(unitPrice: product.price, pkg: package)
        : product.price;
    final name = package != null
        ? '${product.name} (${package.name})'
        : product.name;
    final packageId = package?.id;
    final packageName = package?.name;

    setState(() {
      final existingIndex = _cart.indexWhere((item) {
        if (item['id'] != product.id) return false;
        final itemPkgId = item['packageId'] as String?;
        return itemPkgId == packageId;
      });
      final baseUnitsToAdd = unitsPerPackage;
      final currentBaseUnits = _getCartQuantity(product);
      if (currentBaseUnits + baseUnitsToAdd > product.stock) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Not enough stock for ${product.name}')),
        );
        return;
      }
      if (existingIndex >= 0) {
        _cart[existingIndex]['quantity'] =
            (_cart[existingIndex]['quantity'] as int) + 1;
      } else {
        _cart.add({
          'id': product.id,
          'name': name,
          'price': price,
          'quantity': 1,
          'stock': product.stock,
          'packageId': packageId,
          'packageName': packageName,
          'unitsPerPackage': unitsPerPackage,
          'costPrice': package?.packageCostPrice != null
              ? package!.packageCostPrice! / package.unitsPerPackage
              : product.costPrice,
        });
      }
    });
    _saveCart();
    HapticFeedback.lightImpact();
  }

  Future<void> _onCartItemIncrement(int index) async {
    final item = _cart[index];
    final products = await ref.read(productsProvider.future);
    Product? product;
    for (final p in products) {
      if (p.id == item['id']) {
        product = p;
        break;
      }
    }
    if (product == null) return;
    ProductPackage? pkg;
    final pkgId = item['packageId'] as String?;
    if (pkgId != null) {
      try {
        pkg = product.packages.firstWhere((p) => p.id == pkgId);
      } catch (_) {
        pkg = ProductPackage(
          id: pkgId,
          name: item['packageName'] as String? ?? '',
          unitsPerPackage: item['unitsPerPackage'] as int? ?? 1,
        );
      }
    }
    if (mounted) _addToCart(product, package: pkg);
  }

  void _removeFromCart(int index) {
    setState(() {
      if (_cart[index]['quantity'] > 1) {
        _cart[index]['quantity']--;
      } else {
        _cart.removeAt(index);
      }
    });
    _saveCart();
    HapticFeedback.lightImpact();
  }

  /// Max line quantity (packs or units) for this cart row given live catalog stock
  /// and other cart lines for the same product.
  int _maxLineQuantityForIndex(Product product, int index) {
    final item = _cart[index];
    final unitsPer = item['unitsPerPackage'] as int? ?? 1;
    final currentQty = item['quantity'] as int;
    final thisLineBase = currentQty * unitsPer;
    final totalBase = _getCartQuantity(product);
    final otherLinesBase = totalBase - thisLineBase;
    final maxBase = product.stock - otherLinesBase;
    if (maxBase < unitsPer) return 0;
    return unitsPer == 1 ? maxBase : maxBase ~/ unitsPer;
  }

  Future<void> _commitCartLineQuantity(int index, String raw) async {
    final t = raw.trim();
    if (t.isEmpty) {
      return;
    }
    final parsed = int.tryParse(t);
    if (parsed == null) {
      return;
    }
    if (parsed <= 0) {
      setState(() {
        _cart.removeAt(index);
      });
      _saveCart();
      HapticFeedback.lightImpact();
      return;
    }

    final item = _cart[index];
    final products = await ref.read(productsProvider.future);
    Product? product;
    for (final p in products) {
      if (p.id == item['id']) {
        product = p;
        break;
      }
    }
    if (!mounted || product == null) {
      return;
    }

    final maxLine = _maxLineQuantityForIndex(product, index);
    var next = parsed;
    if (parsed > maxLine) {
      next = maxLine;
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Not enough stock for ${product.name}')),
        );
      }
    }
    if (next < 1) {
      setState(() {
        _cart.removeAt(index);
      });
      _saveCart();
      HapticFeedback.lightImpact();
      return;
    }

    setState(() {
      _cart[index]['quantity'] = next;
    });
    _saveCart();
    HapticFeedback.lightImpact();
  }

  Future<void> _showEditPriceDialog(BuildContext context, int index) async {
    final allowed = await PinProtection.requirePinIfNeeded(
      context,
      isRequired: () => PinService().isPinRequired(PinKeys.applyDiscount),
      title: 'Adjust Price',
      subtitle: 'Enter PIN to adjust item price',
    );
    if (!allowed) {
      return;
    }
    if (!mounted) {
      return;
    }

    final item = _cart[index];
    final priceController = TextEditingController(
      text: item['price'].toString(),
    );

    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Edit Price - ${item['name']}'),
        content: TextField(
          controller: priceController,
          keyboardType: TextInputType.number,
          autofocus: true,
          decoration: InputDecoration(
            labelText: 'Price',
            prefixText: '\$',
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(8),
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          ElevatedButton(
            onPressed: () {
              final newPrice = double.tryParse(priceController.text);
              if (newPrice != null && newPrice > 0) {
                setState(() {
                  _cart[index]['price'] = newPrice;
                });
                _saveCart();
                Navigator.pop(context);
              } else {
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(
                    content: Text('Please enter a valid price'),
                    backgroundColor: Colors.red,
                  ),
                );
              }
            },
            child: const Text('Save'),
          ),
        ],
      ),
    );
  }

  Map<String, int> _buildCartQuantities() {
    final quantities = <String, int>{};
    for (final item in _cart) {
      final productId = item['id'] as String?;
      final quantity = item['quantity'] as int?;
      final unitsPerPackage = item['unitsPerPackage'] as int?;
      if (productId == null || quantity == null) continue;
      final baseUnits = unitsPerPackage != null ? quantity * unitsPerPackage : quantity;
      quantities[productId] = (quantities[productId] ?? 0) + baseUnits;
    }
    return quantities;
  }

  Map<String, int> _buildSaleQuantities(List<SaleItem> items) {
    final quantities = <String, int>{};
    for (final item in items) {
      quantities[item.productId] =
          (quantities[item.productId] ?? 0) + item.baseUnitsSold;
    }
    return quantities;
  }

  Map<String, int> _buildStockDeltas({
    required Map<String, int> oldQuantities,
    required Map<String, int> newQuantities,
  }) {
    final stockDeltas = <String, int>{};
    final productIds = <String>{...oldQuantities.keys, ...newQuantities.keys};
    for (final productId in productIds) {
      final oldQuantity = oldQuantities[productId] ?? 0;
      final newQuantity = newQuantities[productId] ?? 0;
      final delta = oldQuantity - newQuantity;
      if (delta != 0) {
        stockDeltas[productId] = delta;
      }
    }
    return stockDeltas;
  }

  Map<String, int> _invertStockDeltas(Map<String, int> deltas) {
    return {
      for (final entry in deltas.entries) entry.key: -entry.value,
    };
  }

  /// Print the receipt off the checkout spinner path. BLE chunked writes
  /// can take several seconds; we don't want to make the cashier wait.
  /// Failures surface as a non-blocking snackbar.
  Future<void> _printReceiptInBackground(
    Sale sale,
    ScaffoldMessengerState scaffoldMessenger,
  ) async {
    final printerService = ref.read(printerServiceProvider);
    // No printer ever paired: nothing to print, and no error to show.
    if (!await printerService.hasKnownPrinter()) return;
    try {
      final receiptSettings = ref.read(receiptSettingsProvider);
      final receiptPrintService = ReceiptPrintService();
      final nextPrintNumber =
          await receiptPrintService.getNextPrintNumber(sale.id);

      await printerService.printReceipt(
        sale,
        receiptSettings,
        printNumber: nextPrintNumber,
      );
      await receiptPrintService.markPrinted(
        sale.id,
        printNumber: nextPrintNumber,
      );
    } catch (e) {
      debugPrint('Auto-print failed: $e');
      if (!mounted) return;
      scaffoldMessenger.showSnackBar(
        const SnackBar(
          content: Text('Print failed: Check printer connection'),
          backgroundColor: Colors.red,
          behavior: SnackBarBehavior.floating,
          duration: Duration(seconds: 3),
        ),
      );
    }
  }

  /// True while a checkout runs: a second tap on Pay must not book the
  /// sale (and deduct stock) twice.
  bool _checkoutInFlight = false;

  Future<void> _processPayment(String method) async {
    if (_checkoutInFlight || _cart.isEmpty) return;
    _checkoutInFlight = true;
    try {
      await _runCheckout(method);
    } finally {
      _checkoutInFlight = false;
    }
  }

  Future<void> _runCheckout(String method) async {
    if (_cart.isEmpty) return;

    final totalAmount = _total;
    final editingReceipt = ref.read(editingReceiptProvider);
    final isEditingMode = editingReceipt != null;

    if (!await LicenseGate.ensure(context, FeatureKey.sales)) {
      return;
    }

    if (_effectiveCredit > 0) {
      final allowed = await PinProtection.requirePinIfNeeded(
        context,
        isRequired: () => PinService().isPinRequired(PinKeys.applyDiscount),
        title: 'Apply Credit',
        subtitle: 'Enter PIN to apply customer credit',
      );
      if (!allowed) {
        return;
      }
    }

    if (isEditingMode) {
      final allowed = await PinProtection.requirePinIfNeeded(
        context,
        isRequired: () => PinService().isPinRequired(PinKeys.editReceipt),
        title: 'Edit Receipt',
        subtitle: 'Enter PIN to update receipt',
      );
      if (!allowed) {
        return;
      }
    } else {
      final allowed = await PinProtection.requirePinIfNeeded(
        context,
        isRequired: () => PinService().isPinRequired(PinKeys.createSale),
        title: 'Create Sale',
        subtitle: 'Enter PIN to create a sale',
      );
      if (!allowed) {
        return;
      }
    }

    if (!mounted) {
      return;
    }

    // Determine the amount actually paid up-front. Anything less than the
    // total leaves an "amount due" tied to the selected customer.
    final amountPaid = _amountPaidFor(method, totalAmount);
    final amountDue = totalAmount - amountPaid;
    if (amountDue > 0.000001 && _selectedCustomer == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(method == 'Pay Later'
              ? 'Select a customer before using Pay Later.'
              : 'Partial payment requires a selected customer.'),
        ),
      );
      return;
    }

    // Capture navigators before async gap
    // showDialog uses root navigator by default
    final rootNavigator = Navigator.of(context, rootNavigator: true);
    // showModalBottomSheet uses local navigator (Shell) by default
    final localNavigator = Navigator.of(context);
    final scaffoldMessenger = ScaffoldMessenger.of(context);

    // Show loading dialog
    showDialog(
      context: context,
      barrierDismissible: false,
      useRootNavigator: true,
      builder: (context) => const Center(child: CircularProgressIndicator()),
    );

    try {
      final productRepo = ref.read(productRepositoryProvider);
      final saleRepo = ref.read(saleRepositoryProvider);
      final saleItems = _cart.map((item) {
        return SaleItem(
          productId: item['id'],
          productName: item['name'],
          quantity: item['quantity'],
          price: item['price'],
          packageId: item['packageId'],
          packageName: item['packageName'],
          unitsPerPackage: item['unitsPerPackage'],
          costPrice: item['costPrice'] != null
              ? (item['costPrice'] as num).toDouble()
              : null,
        );
      }).toList();

      final oldQuantities = isEditingMode
          ? _buildSaleQuantities(editingReceipt.items)
          : <String, int>{};
      final newQuantities = _buildCartQuantities();
      final stockDeltas = _buildStockDeltas(
        oldQuantities: oldQuantities,
        newQuantities: newQuantities,
      );
      final saleId = isEditingMode ? editingReceipt.id : const Uuid().v4();
      bool stockApplied = false;
      bool bucketsReconciled = false;

      if (stockDeltas.isNotEmpty) {
        await productRepo.applyStockChanges(
          stockDeltas,
          reason: isEditingMode ? 'sale_receipt_edit' : 'sale',
          referenceId: saleId,
          note: isEditingMode
              ? 'Stock adjusted from receipt update'
              : 'Stock deducted from sale',
          absorbInventoryDrift: false,
        );
        stockApplied = true;
        await productRepo.reconcilePackageBucketsAfterSale(
          deduct: saleItems,
          reverseFirst:
              isEditingMode ? editingReceipt.items : const <SaleItem>[],
        );
        bucketsReconciled = true;
      }

      try {
        // Calculate cash received and change for Cash payments
        double? cashReceived;
        double? change;
        if (method == 'Cash') {
          final cashReceivedValue =
              double.tryParse(_cashReceivedController.text);
          if (cashReceivedValue != null && cashReceivedValue > 0) {
            cashReceived = cashReceivedValue;
            final difference = cashReceivedValue - totalAmount;
            if (difference >= 0) {
              change = difference;
            }
          }
        }
        final paidNow = amountPaid;

        if (isEditingMode) {
          // Only a picked customer: a typed name is never a customer id.
          final effectiveCustomerId = _selectedCustomer?.id;
          // Preserve any prior repayments: the new amount paid is the
          // larger of the editing-time amount and what's actually been
          // paid against the receipt so far.
          final preservedPaid =
              editingReceipt.amountPaid > paidNow ? editingReceipt.amountPaid : paidNow;
          final updatedSale = Sale(
            id: saleId,
            items: saleItems,
            total: totalAmount,
            paymentMethod: method,
            employeeId: editingReceipt.employeeId,
            customerId: effectiveCustomerId,
            customerNameSnapshot:
                _selectedCustomer?.name ?? editingReceipt.customerNameSnapshot,
            cashReceived: cashReceived,
            change: change,
            creditApplied: _effectiveCredit,
            bonusEarned: editingReceipt.bonusEarned,
            customerTotalSpentAfter: editingReceipt.customerTotalSpentAfter,
            customerCreditBalanceAfter:
                editingReceipt.customerCreditBalanceAfter,
            amountPaid: preservedPaid > totalAmount ? totalAmount : preservedPaid,
            createdAt: editingReceipt.createdAt,
          );

          final updated = await saleRepo.updateSale(updatedSale);
          if (!updated) {
            throw Exception('Failed to update receipt.');
          }
          // Fan-out to LAN/Cloud sync runs in the background so
          // network round-trips never block the checkout spinner.
          DataSyncTriggers.trigger(reason: 'receipt_updated');

          // Clear editing state
          ref.read(editingReceiptProvider.notifier).state = null;
        } else {
          // Sales are attributed to the one signed-in person identity.
          await IdentityLabel.initialize();
          final employeeId = IdentityLabel.current;

          final effectiveCustomerId = _selectedCustomer?.id ??
              (_customerController.text.isNotEmpty
                  ? _customerController.text
                  : null);
          var sale = Sale(
            id: saleId,
            items: saleItems,
            total: totalAmount,
            paymentMethod: method,
            employeeId: employeeId,
            customerId: effectiveCustomerId,
            customerNameSnapshot: _selectedCustomer?.name,
            cashReceived: cashReceived,
            change: change,
            creditApplied: _effectiveCredit,
            amountPaid: paidNow,
            createdAt: DateTime.now(),
          );

          final inserted = await saleRepo.insertSale(sale);
          if (!inserted) {
            throw Exception('Failed to save sale.');
          }

          // Apply bonus rule + running totals + credit ledger for the
          // selected customer, then stamp snapshots back on the sale row.
          if (_selectedCustomer != null) {
            try {
              // Re-read: the picked copy may be stale (a repayment or a
              // synced change since it was chosen).
              var customer = await ref
                      .read(customerRepositoryProvider)
                      .getCustomerById(_selectedCustomer!.id) ??
                  _selectedCustomer!;
              if (_effectiveCredit > 0) {
                customer = customer.copyWith(
                  creditBalance: customer.creditBalance - _effectiveCredit,
                  totalCreditRedeemed:
                      customer.totalCreditRedeemed + _effectiveCredit,
                  updatedAt: DateTime.now(),
                );
                await ref
                    .read(customerRepositoryProvider)
                    .updateCustomer(customer);
              }
              final result = await BonusEngine().applyForNewSale(
                sale: sale,
                customer: customer,
              );
              if (result != null) {
                sale = sale.copyWith(
                  bonusEarned: result.bonusEarned,
                  customerTotalSpentAfter: result.totalSpentAfter,
                  customerCreditBalanceAfter: result.creditBalanceAfter,
                );
                await saleRepo.updateSale(sale);
              }
              // Only the customer views need a reload (sales are refreshed
              // below), so the ledger is not reloaded twice per checkout.
              SyncEventBus.instance.emit(
                reason: 'customer_updated',
                collections: const {
                  SyncCollections.customers,
                  SyncCollections.customerCreditEntries,
                },
              );
            } catch (e) {
              debugPrint('BonusEngine.applyForNewSale failed: $e');
            }
          }
          // Fan-out to LAN/Cloud sync runs in the background so
          // network round-trips never block the checkout spinner.
          DataSyncTriggers.trigger(reason: 'sale_created');

          // Receipt printing happens off the spinner path: BLE chunked
          // writes can take several seconds, and the sale is already
          // committed — we surface failures via a separate snackbar below.
          if (LicenseGate.isAllowed(FeatureKey.printing)) {
            unawaited(_printReceiptInBackground(sale, scaffoldMessenger));
          }
        }
      } catch (e) {
        if (stockApplied) {
          try {
            await productRepo.applyStockChanges(
              _invertStockDeltas(stockDeltas),
              reason: 'rollback',
              referenceId: saleId,
              note: 'Rollback failed sale stock update',
              recordMovement: false,
              absorbInventoryDrift: false,
            );
            if (bucketsReconciled) {
              await productRepo.reconcilePackageBucketsAfterSale(
                reverseFirst: saleItems,
                deduct: isEditingMode
                    ? editingReceipt.items
                    : const <SaleItem>[],
              );
            }
          } catch (rollbackError) {
            throw Exception('$e Stock rollback failed: $rollbackError');
          }
        }
        rethrow;
      }

      // 4. Update UI State (derived providers follow their source)
      ref.invalidate(productsProvider);
      ref.invalidate(salesProvider);
      ref.invalidate(inventoryMovementsProvider);

      // 5. Clear Local State
      setState(() {
        _cart.clear();
        _customerController.clear();
        _selectedCustomer = null;
        _creditApplied = 0.0;
        _creditAppliedController.clear();
        _cashReceivedController.clear();
        _paymentMethod = 'Cash';
      });
      _saveCart();

      // 6. Navigation & Feedback
      if (mounted) {
        rootNavigator.pop(); // Close loading (Dialog)
        localNavigator.pop(); // Close checkout sheet (BottomSheet)
        _tabController.animateTo(0); // Go to products tab

        scaffoldMessenger.showSnackBar(
          SnackBar(
            content: Row(
              children: [
                const Icon(Icons.check_circle, color: Colors.white),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    isEditingMode
                        ? 'Receipt updated successfully! \$${totalAmount.toStringAsFixed(2)}'
                        : 'Payment successful! \$${totalAmount.toStringAsFixed(2)}',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            ),
            backgroundColor: Colors.green,
            behavior: SnackBarBehavior.floating,
            duration: const Duration(seconds: 3),
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        rootNavigator.pop(); // Close loading
        scaffoldMessenger.showSnackBar(
          SnackBar(
            content: Text('Error: $e'),
            backgroundColor: Colors.red,
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    }
  }

  void _checkout() {
    if (_cart.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Cart is empty')),
      );
      return;
    }

    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.white,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (context) => StatefulBuilder(
        builder: (context, setModalState) => Padding(
          padding: EdgeInsets.only(
            bottom: MediaQuery.of(context).viewInsets.bottom,
            left: 16,
            right: 16,
            top: 16,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  const Text(
                    'Checkout',
                    style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
                  ),
                  IconButton(
                    icon: const Icon(Icons.close),
                    onPressed: () => Navigator.pop(context),
                  ),
                ],
              ),
              const SizedBox(height: 16),
              Container(
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  color: Colors.grey[50],
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: Colors.grey[200]!),
                ),
                child: Column(
                  children: [
                    _buildSummaryRow('Subtotal', _subtotal),
                    if (_effectiveCredit > 0) ...[
                      const SizedBox(height: 4),
                      _buildSummaryRow('Credit applied', -_effectiveCredit),
                    ],
                    const Divider(height: 16),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        const Text('Total',
                            style: TextStyle(fontWeight: FontWeight.bold)),
                        Text(
                          '\$${_total.toStringAsFixed(2)}',
                          style: const TextStyle(
                              fontWeight: FontWeight.bold, color: Colors.green),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              if (_selectedCustomer != null &&
                  _selectedCustomer!.creditBalance > 0) ...[
                const SizedBox(height: 16),
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: Colors.green[50],
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: Colors.green[200]!),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'Available credit: \$${_selectedCustomer!.creditBalance.toStringAsFixed(2)}',
                        style: TextStyle(
                            color: Colors.green[900],
                            fontWeight: FontWeight.w600),
                      ),
                      const SizedBox(height: 8),
                      TextField(
                        controller: _creditAppliedController,
                        keyboardType: const TextInputType.numberWithOptions(
                            decimal: true),
                        decoration: InputDecoration(
                          labelText: 'Apply credit',
                          prefixText: '\$',
                          isDense: true,
                          border: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(8)),
                          suffixIcon: TextButton(
                            onPressed: () {
                              setModalState(() {
                                _creditApplied = _maxApplicableCredit;
                                _creditAppliedController.text =
                                    _effectiveCredit.toStringAsFixed(2);
                              });
                            },
                            child: const Text('Max'),
                          ),
                        ),
                        onChanged: (v) {
                          setModalState(() {
                            _creditApplied = double.tryParse(v) ?? 0.0;
                            _clampCreditApplied();
                          });
                        },
                      ),
                    ],
                  ),
                ),
              ],
              const SizedBox(height: 16),
              const Text('Payment Method',
                  style: TextStyle(fontWeight: FontWeight.w600)),
              const SizedBox(height: 12),
              Row(
                children: [
                  Expanded(
                      child: _buildPaymentMethodChip(
                          setModalState, 'Cash', Icons.money)),
                  const SizedBox(width: 8),
                  Expanded(
                      child: _buildPaymentMethodChip(
                          setModalState, 'Card', Icons.credit_card)),
                  const SizedBox(width: 8),
                  Expanded(
                      child: _buildPaymentMethodChip(
                          setModalState, 'Mobile Money', Icons.phone_android)),
                ],
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: _buildPaymentMethodChip(
                        setModalState, 'Pay Later', Icons.schedule),
                  ),
                ],
              ),
              if (_paymentMethod == 'Pay Later') ...[
                const SizedBox(height: 12),
                Builder(
                  builder: (context) {
                    final extras = Theme.of(context).colorScheme;
                    return Container(
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: extras.errorContainer,
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(color: extras.error.withValues(alpha: 0.4)),
                      ),
                      child: Row(
                        children: [
                          Icon(Icons.info_outline, color: extras.onErrorContainer),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              _selectedCustomer == null
                                  ? 'Select a customer first \u2014 Pay Later books the full \$${_total.toStringAsFixed(2)} as amount due.'
                                  : 'Booking \$${_total.toStringAsFixed(2)} as amount due for ${_selectedCustomer!.name}.',
                              style: TextStyle(color: extras.onErrorContainer),
                            ),
                          ),
                        ],
                      ),
                    );
                  },
                ),
              ],
              if (_paymentMethod == 'Cash') ...[
                const SizedBox(height: 16),
                TextField(
                  controller: _cashReceivedController,
                  keyboardType: TextInputType.number,
                  decoration: InputDecoration(
                    labelText: 'Cash Received',
                    prefixText: '\$',
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(8),
                    ),
                    contentPadding: const EdgeInsets.symmetric(
                        horizontal: 16, vertical: 16),
                  ),
                  onChanged: (_) => setModalState(() {}),
                ),
                Builder(
                  builder: (context) {
                    final cashReceived =
                        double.tryParse(_cashReceivedController.text) ?? 0.0;
                    if (cashReceived > 0) {
                      final difference = cashReceived - _total;
                      if (difference >= 0) {
                        return Padding(
                          padding: const EdgeInsets.only(top: 12),
                          child: Container(
                            padding: const EdgeInsets.all(12),
                            decoration: BoxDecoration(
                              color: Colors.green[50],
                              borderRadius: BorderRadius.circular(8),
                              border: Border.all(color: Colors.green[200]!),
                            ),
                            child: Row(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                Text(
                                  'Change Due',
                                  style: TextStyle(
                                    color: Colors.green[900],
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                                Text(
                                  '\$${difference.toStringAsFixed(2)}',
                                  style: TextStyle(
                                    color: Colors.green[900],
                                    fontSize: 18,
                                    fontWeight: FontWeight.bold,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        );
                      } else {
                        return Padding(
                          padding: const EdgeInsets.only(top: 12),
                          child: Container(
                            padding: const EdgeInsets.all(12),
                            decoration: BoxDecoration(
                              color: Colors.orange[50],
                              borderRadius: BorderRadius.circular(8),
                              border: Border.all(color: Colors.orange[200]!),
                            ),
                            child: Row(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                Text(
                                  'Amount Due',
                                  style: TextStyle(
                                    color: Colors.orange[900],
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                                Text(
                                  '\$${(-difference).toStringAsFixed(2)}',
                                  style: TextStyle(
                                    color: Colors.orange[900],
                                    fontSize: 18,
                                    fontWeight: FontWeight.bold,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        );
                      }
                    }
                    return const SizedBox.shrink();
                  },
                ),
              ],
              const SizedBox(height: 24),
              ElevatedButton(
                onPressed: () => _processPayment(_paymentMethod),
                style: ElevatedButton.styleFrom(
                  backgroundColor: Theme.of(context).colorScheme.primary,
                  foregroundColor: Colors.white,
                  padding: const EdgeInsets.symmetric(vertical: 16),
                  shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(8)),
                ),
                child: Builder(
                  builder: (context) {
                    final paid = _amountPaidFor(_paymentMethod, _total);
                    final due = _total - paid;
                    if (due > 0.000001) {
                      return Text(
                          'Charge \$${paid.toStringAsFixed(2)} now \u00B7 \$${due.toStringAsFixed(2)} due');
                    }
                    return Text('Pay \$${_total.toStringAsFixed(2)}');
                  },
                ),
              ),
              const SizedBox(height: 16),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildPaymentMethodChip(
      StateSetter setModalState, String method, IconData icon) {
    final isSelected = _paymentMethod == method;
    return InkWell(
      onTap: () => setModalState(() => _paymentMethod = method),
      borderRadius: BorderRadius.circular(8),
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 12),
        decoration: BoxDecoration(
          color:
              isSelected ? Theme.of(context).colorScheme.primary : Colors.white,
          border: Border.all(
              color: isSelected
                  ? Theme.of(context).colorScheme.primary
                  : Colors.grey[300]!),
          borderRadius: BorderRadius.circular(8),
        ),
        child: Column(
          children: [
            Icon(icon,
                color: isSelected ? Colors.white : Colors.grey[600], size: 20),
            const SizedBox(height: 4),
            Text(
              method,
              style: TextStyle(
                color: isSelected ? Colors.white : Colors.grey[600],
                fontSize: 10,
                fontWeight: FontWeight.w500,
              ),
              textAlign: TextAlign.center,
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildCustomerTile() {
    final customer = _selectedCustomer;
    if (customer == null) {
      return InkWell(
        onTap: _pickCustomer,
        borderRadius: BorderRadius.circular(6),
        child: Container(
          padding:
              const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(6),
            border: Border.all(color: Colors.grey[400]!),
          ),
          child: Row(
            children: [
              Icon(Icons.person_add_alt_1,
                  size: 18, color: Colors.grey[700]),
              const SizedBox(width: 8),
              Text(
                'Select customer (optional)',
                style: TextStyle(
                    color: Colors.grey[700], fontSize: 13),
              ),
            ],
          ),
        ),
      );
    }
    return InkWell(
      onTap: _pickCustomer,
      borderRadius: BorderRadius.circular(6),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(6),
          border: Border.all(color: Colors.grey[400]!),
        ),
        child: Row(
          children: [
            Icon(Icons.person_outline,
                size: 18, color: Colors.grey[800]),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(customer.name,
                      style: const TextStyle(
                          fontSize: 13, fontWeight: FontWeight.w600)),
                  if (customer.creditBalance > 0)
                    Text(
                      'Credit: \$${customer.creditBalance.toStringAsFixed(2)}',
                      style: TextStyle(
                          color: Colors.green[700], fontSize: 11),
                    ),
                ],
              ),
            ),
            IconButton(
              icon: const Icon(Icons.close, size: 18),
              visualDensity: VisualDensity.compact,
              padding: EdgeInsets.zero,
              tooltip: 'Clear customer',
              onPressed: _clearCustomer,
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildSummaryRow(String label, double value) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        Text(label, style: TextStyle(color: Colors.grey[600], fontSize: 13)),
        Text(
          '\$${value.toStringAsFixed(2)}',
          style: const TextStyle(fontWeight: FontWeight.w500, fontSize: 13),
        ),
      ],
    );
  }

  Widget _buildCartSummaryRow(String label, double value, bool isBold) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        Text(
          label,
          style: TextStyle(
            color: isBold ? Colors.black : Colors.grey[600],
            fontSize: isBold ? 14 : 12,
            fontWeight: isBold ? FontWeight.bold : FontWeight.normal,
          ),
        ),
        Text(
          '\$${value.toStringAsFixed(2)}',
          style: TextStyle(
            fontWeight: isBold ? FontWeight.bold : FontWeight.w500,
            fontSize: isBold ? 16 : 12,
            color: value < 0
                ? Colors.green[700]
                : (isBold ? Colors.black : Colors.grey[800]),
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final productsAsync = ref.watch(productsProvider);
    final editingReceipt = ref.watch(editingReceiptProvider);
    final isEditingMode = editingReceipt != null;

    return Scaffold(
      appBar: AppBar(
        title: Text(
          isEditingMode ? 'Edit Receipt' : 'Sales',
          style: const TextStyle(fontWeight: FontWeight.w600),
        ),
        centerTitle: false,
        leading: isEditingMode
            ? IconButton(
                icon: const Icon(Icons.close),
                onPressed: () {
                  // Cancel editing and clear cart
                  ref.read(editingReceiptProvider.notifier).state = null;
                  setState(() {
                    _cart.clear();
                    _customerController.clear();
                    _selectedCustomer = null;
                    _creditApplied = 0.0;
                    _creditAppliedController.clear();
                    _paymentMethod = 'Cash';
                  });
                  _saveCart();
                },
              )
            : null,
        backgroundColor: isEditingMode ? Colors.orange[700] : null,
        bottom: TabBar(
          controller: _tabController,
          labelColor: isEditingMode
              ? Colors.white
              : Theme.of(context).colorScheme.primary,
          unselectedLabelColor: isEditingMode ? Colors.white70 : Colors.grey,
          indicatorColor: isEditingMode
              ? Colors.white
              : Theme.of(context).colorScheme.primary,
          indicatorSize: TabBarIndicatorSize.label,
          tabs: [
            const Tab(text: 'Products'),
            Tab(text: 'Cart (${_cart.length})'),
            const Tab(text: 'Receipts'),
          ],
        ),
      ),
      body: TabBarView(
        controller: _tabController,
        physics: const PageScrollPhysics(),
        children: [
          // Products Tab
          Column(
            children: [
              Padding(
                padding: const EdgeInsets.all(12.0),
                child: TextField(
                  controller: _searchController,
                  decoration: InputDecoration(
                    hintText: 'Search products...',
                    prefixIcon: const Icon(Icons.search, size: 20),
                    contentPadding:
                        const EdgeInsets.symmetric(vertical: 0, horizontal: 16),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(8),
                      borderSide: BorderSide(color: Colors.grey[300]!),
                    ),
                    enabledBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(8),
                      borderSide: BorderSide(color: Colors.grey[300]!),
                    ),
                    filled: true,
                    fillColor: Colors.grey[50],
                  ),
                  onChanged: _onSearchChanged,
                ),
              ),
              SizedBox(
                height: 40,
                child: ListView(
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  children: _catalogCategories().map((category) {
                    final isSelected = _selectedCategory == category;
                    return Padding(
                      padding: const EdgeInsets.only(right: 8),
                      child: ChoiceChip(
                        label: Text(category),
                        selected: isSelected,
                        onSelected: (selected) {
                          if (selected) {
                            setState(() => _selectedCategory = category);
                          }
                        },
                        backgroundColor: Colors.white,
                        selectedColor: Theme.of(context).colorScheme.primary,
                        labelStyle: TextStyle(
                          color: isSelected ? Colors.white : Colors.black,
                          fontSize: 12,
                        ),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(20),
                          side: BorderSide(
                              color: isSelected
                                  ? Colors.transparent
                                  : Colors.grey[300]!),
                        ),
                      ),
                    );
                  }).toList(),
                ),
              ),
              const SizedBox(height: 8),
              Expanded(
                child: ValueListenableBuilder<int>(
                  valueListenable: _searchRevision,
                  builder: (context, _, __) => productsAsync.when(
                  data: (products) {
                    final filtered = _getFilteredEntries(products);
                    if (filtered.isEmpty) {
                      return Center(
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Icon(Icons.inventory_2_outlined,
                                size: 48, color: Colors.grey[300]),
                            const SizedBox(height: 16),
                            const Text('No products found',
                                style: TextStyle(color: Colors.grey)),
                            const SizedBox(height: 24),
                            ElevatedButton.icon(
                              onPressed: () async {
                                final allowed =
                                    await PinProtection.requirePinIfNeeded(
                                  context,
                                  isRequired: () =>
                                      PinService().isPinRequired(PinKeys.addProduct),
                                  title: 'Add Product',
                                  subtitle: 'Enter PIN to add a product',
                                );
                                if (!allowed) {
                                  return;
                                }
                                if (!mounted) {
                                  return;
                                }
                                final searchQuery =
                                    _searchController.text.trim();
                                if (searchQuery.isNotEmpty) {
                                  context.push(
                                      '/products/add?name=${Uri.encodeComponent(searchQuery)}');
                                } else {
                                  context.push('/products/add');
                                }
                              },
                              icon: const Icon(Icons.add),
                              label: const Text('Create Product'),
                              style: ElevatedButton.styleFrom(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 24, vertical: 12),
                              ),
                            ),
                          ],
                        ),
                      );
                    }
                    return GridView.builder(
                      padding: const EdgeInsets.all(12),
                      gridDelegate:
                          const SliverGridDelegateWithFixedCrossAxisCount(
                        crossAxisCount: 3,
                        childAspectRatio: 0.75,
                        crossAxisSpacing: 12,
                        mainAxisSpacing: 12,
                      ),
                      itemCount: filtered.length,
                      itemBuilder: (context, index) {
                        final entry = filtered[index];
                        final product = entry.product;
                        final pkg = entry.package;
                        final cartQuantity =
                            _getEntryCartQuantity(entry);
                        final isInCart = cartQuantity > 0;
                        final displayPrice = pkg != null
                            ? sellingPriceForPackage(
                                unitPrice: product.price, pkg: pkg)
                            : product.price;
                        final isSingleEntry =
                            pkg?.id == productPackageSingleItemId;
                        final isPackageEntry =
                            pkg != null && !isSingleEntry;
                        // What can be sold: sales open packs as needed, so a
                        // pack card shows how many packs the stock can make
                        // and a Single card the whole base-unit stock.
                        final stockCount = isPackageEntry
                            ? packsAvailable(product, pkg)
                            : product.stock;

                        return InkWell(
                          onTap: () =>
                              _addToCart(product, package: pkg),
                          onLongPress: () =>
                              _removeEntryFromCart(entry),
                          borderRadius: BorderRadius.circular(8),
                          child: Container(
                            decoration: BoxDecoration(
                              border: Border.all(
                                color: isInCart
                                    ? Theme.of(context).colorScheme.primary
                                    : Colors.grey[200]!,
                                width: isInCart ? 2 : 1,
                              ),
                              borderRadius: BorderRadius.circular(8),
                            ),
                            child: Stack(
                              children: [
                                Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Expanded(
                                      child: Container(
                                        decoration: BoxDecoration(
                                          color: isInCart
                                              ? Theme.of(context)
                                                  .colorScheme
                                                  .primary
                                                  .withOpacity(0.05)
                                              : Colors.grey[100],
                                          borderRadius:
                                              const BorderRadius.vertical(
                                                  top: Radius.circular(8)),
                                        ),
                                        child: Center(
                                          child: Column(
                                            mainAxisSize: MainAxisSize.min,
                                            children: [
                                              Icon(
                                                Icons.inventory_2_outlined,
                                                color: isInCart
                                                    ? Theme.of(context)
                                                        .colorScheme
                                                        .primary
                                                    : Colors.grey[400],
                                                size: 32,
                                              ),
                                              if (isPackageEntry)
                                                Text(
                                                  '×${pkg.unitsPerPackage}',
                                                  style: TextStyle(
                                                    fontSize: 11,
                                                    fontWeight: FontWeight.w600,
                                                    color: Theme.of(context)
                                                        .colorScheme
                                                        .primary,
                                                  ),
                                                ),
                                            ],
                                          ),
                                        ),
                                      ),
                                    ),
                                    Padding(
                                      padding: const EdgeInsets.all(8.0),
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          Text(
                                            product.name,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: const TextStyle(
                                                fontWeight: FontWeight.w500,
                                                fontSize: 12),
                                          ),
                                          if (pkg != null) ...[
                                            const SizedBox(height: 2),
                                            Container(
                                              padding:
                                                  const EdgeInsets.symmetric(
                                                      horizontal: 4,
                                                      vertical: 1),
                                              decoration: BoxDecoration(
                                                color: isSingleEntry
                                                    ? Colors.grey[200]
                                                    : Theme.of(context)
                                                        .colorScheme
                                                        .primary
                                                        .withOpacity(0.1),
                                                borderRadius:
                                                    BorderRadius.circular(4),
                                              ),
                                              child: Text(
                                                pkg.name,
                                                maxLines: 1,
                                                overflow:
                                                    TextOverflow.ellipsis,
                                                style: TextStyle(
                                                  fontSize: 9,
                                                  fontWeight: FontWeight.w600,
                                                  color: isSingleEntry
                                                      ? Colors.grey[700]
                                                      : Theme.of(context)
                                                          .colorScheme
                                                          .primary,
                                                ),
                                              ),
                                            ),
                                          ],
                                          const SizedBox(height: 2),
                                          Text(
                                            '\$${displayPrice.toStringAsFixed(2)}',
                                            style: const TextStyle(
                                                fontWeight: FontWeight.bold,
                                                fontSize: 11),
                                          ),
                                          Text(
                                            isPackageEntry
                                                ? 'Stock: $stockCount pks'
                                                : 'Stock: $stockCount',
                                            style: TextStyle(
                                                color: Colors.grey[500],
                                                fontSize: 10),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ],
                                ),
                                if (isInCart)
                                  Positioned(
                                    top: 8,
                                    right: 8,
                                    child: Container(
                                      padding: const EdgeInsets.all(6),
                                      decoration: BoxDecoration(
                                        color: Theme.of(context)
                                            .colorScheme
                                            .primary,
                                        shape: BoxShape.circle,
                                      ),
                                      child: Text(
                                        '$cartQuantity',
                                        style: const TextStyle(
                                          color: Colors.white,
                                          fontWeight: FontWeight.bold,
                                          fontSize: 12,
                                        ),
                                      ),
                                    ),
                                  ),
                              ],
                            ),
                          ),
                        );
                      },
                    );
                  },
                  loading: () =>
                      const Center(child: CircularProgressIndicator()),
                  error: (err, stack) => Center(child: Text('Error: $err')),
                  ),
                ),
              ),
            ],
          ),

          // Cart Tab
          Column(
            children: [
              Expanded(
                child: _cart.isEmpty
                    ? const Center(child: Text('Cart is empty'))
                    : ListView.separated(
                        padding: const EdgeInsets.all(16),
                        itemCount: _cart.length,
                        separatorBuilder: (_, __) => const Divider(height: 1),
                        itemBuilder: (context, index) {
                          final item = _cart[index];
                          final pkgName = item['packageName'] as String?;
                          final unitsPerPkg = item['unitsPerPackage'] as int?;
                          final qty = item['quantity'] as int;
                          final lineTotal =
                              (item['price'] as num).toDouble() * qty;

                          // Derive clean product name (strip "(package)" suffix)
                          String displayName = item['name'] as String;
                          if (pkgName != null &&
                              displayName.endsWith('($pkgName)')) {
                            displayName = displayName
                                .substring(
                                    0,
                                    displayName.length -
                                        pkgName.length -
                                        3)
                                .trim();
                          }

                          return Container(
                            padding: const EdgeInsets.symmetric(
                                vertical: 10, horizontal: 8),
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(displayName,
                                          style: const TextStyle(
                                              fontWeight: FontWeight.w600,
                                              fontSize: 14)),
                                      if (pkgName != null) ...[
                                        const SizedBox(height: 3),
                                        Container(
                                          padding: const EdgeInsets.symmetric(
                                              horizontal: 6, vertical: 2),
                                          decoration: BoxDecoration(
                                            color: Colors.blue[50],
                                            borderRadius:
                                                BorderRadius.circular(4),
                                          ),
                                          child: Text(
                                            '$pkgName · ${unitsPerPkg ?? 1}u per pack',
                                            style: TextStyle(
                                                color: Colors.blue[800],
                                                fontSize: 11,
                                                fontWeight: FontWeight.w500),
                                          ),
                                        ),
                                      ],
                                      const SizedBox(height: 3),
                                      InkWell(
                                        onTap: () => _showEditPriceDialog(
                                            context, index),
                                        child: Row(
                                          children: [
                                            Text(
                                              '\$${(item['price'] as num).toStringAsFixed(2)}${pkgName != null ? ' / pack' : ' / unit'}',
                                              style: TextStyle(
                                                  color: Colors.grey[600],
                                                  fontSize: 12),
                                            ),
                                            const SizedBox(width: 4),
                                            Icon(Icons.edit,
                                                size: 12,
                                                color: Colors.blue[700]),
                                          ],
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                Column(
                                  crossAxisAlignment: CrossAxisAlignment.end,
                                  children: [
                                    Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        InkWell(
                                          onTap: () => _removeFromCart(index),
                                          borderRadius:
                                              BorderRadius.circular(14),
                                          child: const Icon(
                                              Icons.remove_circle_outline,
                                              size: 26),
                                        ),
                                        _CartQuantityField(
                                          key: ValueKey(
                                              '${item['id']}_${item['packageId'] ?? ''}'),
                                          quantity: qty,
                                          onCommitted: (text) =>
                                              _commitCartLineQuantity(
                                                  index, text),
                                        ),
                                        InkWell(
                                          onTap: () =>
                                              _onCartItemIncrement(index),
                                          borderRadius:
                                              BorderRadius.circular(14),
                                          child: const Icon(
                                              Icons.add_circle_outline,
                                              size: 26),
                                        ),
                                      ],
                                    ),
                                    const SizedBox(height: 4),
                                    Text(
                                      '\$${lineTotal.toStringAsFixed(2)}',
                                      style: const TextStyle(
                                          fontWeight: FontWeight.bold,
                                          fontSize: 13),
                                    ),
                                    if (pkgName != null &&
                                        unitsPerPkg != null &&
                                        unitsPerPkg > 1)
                                      Text(
                                        '${qty * unitsPerPkg} units total',
                                        style: TextStyle(
                                            color: Colors.grey[500],
                                            fontSize: 11),
                                      ),
                                  ],
                                ),
                              ],
                            ),
                          );
                        },
                      ),
              ),
              Container(
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  color: Colors.white,
                  border: Border(top: BorderSide(color: Colors.grey[200]!)),
                ),
                child: SafeArea(
                  child: Column(
                    children: [
                      _buildCustomerTile(),
                      const SizedBox(height: 10),
                      Container(
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: Colors.grey[50],
                          borderRadius: BorderRadius.circular(6),
                          border: Border.all(color: Colors.grey[200]!),
                        ),
                        child: Column(
                          children: [
                            _buildCartSummaryRow('Subtotal', _subtotal, false),
                            if (_effectiveCredit > 0) ...[
                              const SizedBox(height: 4),
                              _buildCartSummaryRow(
                                  'Credit applied', -_effectiveCredit, false),
                            ],
                            const Divider(height: 12),
                            _buildCartSummaryRow('Total', _total, true),
                          ],
                        ),
                      ),
                      const SizedBox(height: 10),
                      SizedBox(
                        width: double.infinity,
                        child: ElevatedButton(
                          onPressed: _checkout,
                          style: ElevatedButton.styleFrom(
                            padding: const EdgeInsets.symmetric(vertical: 14),
                            shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(6)),
                            backgroundColor:
                                isEditingMode ? Colors.orange[700] : null,
                          ),
                          child: Text(
                            isEditingMode ? 'Update Receipt' : 'Checkout',
                            style: const TextStyle(
                                fontSize: 14, fontWeight: FontWeight.w600),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),

          // Receipts Tab
          const ReceiptsTab(),
        ],
      ),
      floatingActionButton: FloatingActionButton.small(
        onPressed: _cycleToNextTab,
        tooltip: 'Next tab',
        backgroundColor: isEditingMode
            ? Colors.orange[700]
            : Theme.of(context).colorScheme.primary,
        foregroundColor: Colors.white,
        elevation: 2,
        child: const Icon(Icons.chevron_right),
      ),
    );
  }

  void _handleTabControllerChange() {
    final newIndex = _tabController.index;
    if (newIndex == _previousTabIndex) {
      return;
    }
    final previousIndex = _previousTabIndex;
    _previousTabIndex = newIndex;

    if (newIndex == 2) {
      _gateReceiptsTab(previousIndex);
    }
  }

  Future<void> _gateReceiptsTab(int fallbackIndex) async {
    if (_receiptsPinInFlight) {
      return;
    }
    _receiptsPinInFlight = true;
    try {
      final allowed = await PinProtection.requirePinIfNeeded(
        context,
        isRequired: () => PinService().isPinRequired(PinKeys.viewSalesHistory),
        title: 'Sales History',
        subtitle: 'Enter PIN to view receipts',
      );
      if (!allowed && mounted) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) {
            _tabController.index = fallbackIndex;
          }
        });
      }
    } finally {
      _receiptsPinInFlight = false;
    }
  }

  void _cycleToNextTab() {
    final nextIndex = (_tabController.index + 1) % _tabController.length;
    _tabController.animateTo(nextIndex);
  }
}

class _CartQuantityField extends StatefulWidget {
  const _CartQuantityField({
    super.key,
    required this.quantity,
    required this.onCommitted,
  });

  final int quantity;
  final Future<void> Function(String text) onCommitted;

  @override
  State<_CartQuantityField> createState() => _CartQuantityFieldState();
}

class _CartQuantityFieldState extends State<_CartQuantityField> {
  late final TextEditingController _controller;
  late final FocusNode _focusNode;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: '${widget.quantity}');
    _focusNode = FocusNode();
    _focusNode.addListener(_onFocusChange);
  }

  void _onFocusChange() {
    if (!_focusNode.hasFocus) {
      _submit();
    }
  }

  @override
  void didUpdateWidget(_CartQuantityField oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.quantity != oldWidget.quantity && !_focusNode.hasFocus) {
      _controller.text = '${widget.quantity}';
    }
  }

  Future<void> _submit() async {
    await widget.onCommitted(_controller.text);
    if (mounted) {
      _controller.text = '${widget.quantity}';
    }
  }

  @override
  void dispose() {
    _focusNode.removeListener(_onFocusChange);
    _focusNode.dispose();
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: 44,
      child: TextField(
        controller: _controller,
        focusNode: _focusNode,
        keyboardType: TextInputType.number,
        inputFormatters: [FilteringTextInputFormatter.digitsOnly],
        textAlign: TextAlign.center,
        style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 15),
        decoration: const InputDecoration(
          isDense: true,
          border: InputBorder.none,
          contentPadding: EdgeInsets.symmetric(vertical: 2),
        ),
        onSubmitted: (_) => _focusNode.unfocus(),
      ),
    );
  }
}

class _CatalogEntry {
  final Product product;
  final ProductPackage? package;
  const _CatalogEntry(this.product, [this.package]);
}

