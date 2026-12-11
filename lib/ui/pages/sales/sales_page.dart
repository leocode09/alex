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
import '../../../providers/printer_provider.dart';
import '../../../providers/receipt_provider.dart';
import '../../../helpers/license_gate.dart';
import '../../../helpers/pin_protection.dart';
import '../../../models/license_policy.dart';
import '../../../services/identity_label.dart';
import '../../../services/pin_service.dart';
import '../../../services/receipt_print_service.dart';
import '../../../services/sale_ledger_service.dart';
import '../../../utils/money_format.dart';
import '../../design_system/app_theme_extensions.dart';
import '../../design_system/app_tokens.dart';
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
  Customer? _selectedCustomer;
  double _creditApplied = 0.0;
  final TextEditingController _cashReceivedController = TextEditingController();
  final TextEditingController _creditAppliedController = TextEditingController();
  late TabController _tabController;
  SharedPreferences? _prefs;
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
    _cashReceivedController.dispose();
    _creditAppliedController.dispose();
    super.dispose();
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
        _creditApplied = 0.0;
        _creditAppliedController.clear();
      });
    }
  }

  void _clearCustomer() {
    setState(() {
      _selectedCustomer = null;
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
      final matchesSearch =
          query.isEmpty || product.name.toLowerCase().contains(query);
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
            prefixText: MoneyFormat.current.symbol,
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(AppTokens.radiusS),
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
                  SnackBar(
                    content: const Text('Please enter a valid price'),
                    backgroundColor: Theme.of(context).colorScheme.error,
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
        SnackBar(
          content: const Text('Print failed: Check printer connection'),
          backgroundColor: Theme.of(context).colorScheme.error,
          behavior: SnackBarBehavior.floating,
          duration: const Duration(seconds: 3),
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

    if (!await LicenseGate.ensure(context, FeatureKey.sales)) {
      return;
    }
    if (!mounted) return;

    if (_effectiveCredit > 0) {
      final allowed = await PinProtection.requirePinIfNeeded(
        context,
        isRequired: () => PinService().isPinRequired(PinKeys.applyDiscount),
        title: 'Apply Credit',
        subtitle: 'Enter PIN to apply customer credit',
      );
      if (!allowed || !mounted) return;
    }

    final allowed = await PinProtection.requirePinIfNeeded(
      context,
      isRequired: () => PinService().isPinRequired(PinKeys.createSale),
      title: 'Create Sale',
      subtitle: 'Enter PIN to create a sale',
    );
    if (!allowed || !mounted) return;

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
    final colors = Theme.of(context).colorScheme;

    showDialog(
      context: context,
      barrierDismissible: false,
      useRootNavigator: true,
      builder: (context) => const Center(child: CircularProgressIndicator()),
    );

    try {
      final saleItems = [
        for (final item in _cart)
          SaleItem(
            productId: item['id'],
            productName: item['name'],
            quantity: item['quantity'],
            price: (item['price'] as num).toDouble(),
            packageId: item['packageId'],
            packageName: item['packageName'],
            unitsPerPackage: item['unitsPerPackage'],
            costPrice: item['costPrice'] != null
                ? (item['costPrice'] as num).toDouble()
                : null,
          ),
      ];

      double? cashReceived;
      double? change;
      if (method == 'Cash') {
        final cash = double.tryParse(_cashReceivedController.text);
        if (cash != null && cash > 0) {
          cashReceived = cash;
          if (cash >= totalAmount) change = cash - totalAmount;
        }
      }

      // Sales are attributed to the one signed-in person identity.
      await IdentityLabel.initialize();
      final customer = _selectedCustomer;
      final sale = Sale(
        id: const Uuid().v4(),
        items: saleItems,
        total: totalAmount,
        paymentMethod: method,
        employeeId: IdentityLabel.current,
        // Only a picked customer: typed text is never a customer id.
        customerId: customer?.id,
        customerNameSnapshot: customer?.name,
        cashReceived: cashReceived,
        change: change,
        creditApplied: _effectiveCredit,
        amountPaid: amountPaid,
        createdAt: DateTime.now(),
      );

      // Stock, the sale row, rollback, the customer's ledger and the sync
      // trigger all live in the ledger service.
      final result = await SaleLedgerService(
        productRepository: ref.read(productRepositoryProvider),
        saleRepository: ref.read(saleRepositoryProvider),
      ).commitSale(sale);

      // Receipt printing happens off the spinner path: BLE chunked writes
      // can take several seconds, and the sale is already committed.
      if (LicenseGate.isAllowed(FeatureKey.printing)) {
        unawaited(_printReceiptInBackground(result.sale, scaffoldMessenger));
      }

      // Refresh the sources; derived providers follow them.
      ref.invalidate(productsProvider);
      ref.invalidate(salesProvider);
      ref.invalidate(inventoryMovementsProvider);

      if (!mounted) return;
      setState(() {
        _cart.clear();
        _selectedCustomer = null;
        _creditApplied = 0.0;
        _creditAppliedController.clear();
        _cashReceivedController.clear();
        _paymentMethod = 'Cash';
      });
      _saveCart();

      rootNavigator.pop(); // Close loading (Dialog)
      localNavigator.pop(); // Close checkout sheet (BottomSheet)
      _tabController.animateTo(0); // Go to products tab

      final warning = result.customerWarning;
      scaffoldMessenger.showSnackBar(
        SnackBar(
          content: Row(
            children: [
              Icon(
                warning == null ? Icons.check_circle : Icons.warning_amber,
                color: warning == null ? null : colors.onError,
              ),
              const SizedBox(width: AppTokens.space2),
              Expanded(
                child: Text(
                  warning ?? 'Payment successful! ${formatMoney(totalAmount)}',
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                  style: warning == null
                      ? null
                      : TextStyle(color: colors.onError),
                ),
              ),
            ],
          ),
          backgroundColor: warning == null ? null : colors.error,
          behavior: SnackBarBehavior.floating,
          duration: Duration(seconds: warning == null ? 3 : 6),
        ),
      );
    } catch (e) {
      if (mounted) {
        rootNavigator.pop(); // Close loading
        scaffoldMessenger.showSnackBar(
          SnackBar(
            content: Text('Error: $e', style: TextStyle(color: colors.onError)),
            backgroundColor: colors.error,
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
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(AppTokens.radiusL)),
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
                  color: context.appExtras.panelAlt,
                  borderRadius: BorderRadius.circular(AppTokens.radiusS),
                  border: Border.all(color: context.appExtras.border),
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
                          formatMoney(_total),
                          style: TextStyle(
                              fontWeight: FontWeight.bold,
                              color: context.appExtras.success),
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
                    color: context.appExtras.success.withValues(alpha: 0.08),
                    borderRadius: BorderRadius.circular(AppTokens.radiusS),
                    border: Border.all(color: context.appExtras.success.withValues(alpha: 0.4)),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'Available credit: ${formatMoney(_selectedCustomer!.creditBalance)}',
                        style: TextStyle(
                            color: context.appExtras.success,
                            fontWeight: FontWeight.w600),
                      ),
                      const SizedBox(height: 8),
                      TextField(
                        controller: _creditAppliedController,
                        keyboardType: const TextInputType.numberWithOptions(
                            decimal: true),
                        decoration: InputDecoration(
                          labelText: 'Apply credit',
                          prefixText: MoneyFormat.current.symbol,
                          isDense: true,
                          border: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(AppTokens.radiusS)),
                          suffixIcon: TextButton(
                            onPressed: () {
                              setModalState(() {
                                _creditApplied = _maxApplicableCredit;
                                _creditAppliedController.text =
                                    _effectiveCredit.toStringAsFixed(
                                        MoneyFormat.current.decimalDigits);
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
                        borderRadius: BorderRadius.circular(AppTokens.radiusS),
                        border: Border.all(color: extras.error.withValues(alpha: 0.4)),
                      ),
                      child: Row(
                        children: [
                          Icon(Icons.info_outline, color: extras.onErrorContainer),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              _selectedCustomer == null
                                  ? 'Select a customer first \u2014 Pay Later books the full ${formatMoney(_total)} as amount due.'
                                  : 'Booking ${formatMoney(_total)} as amount due for ${_selectedCustomer!.name}.',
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
                    prefixText: MoneyFormat.current.symbol,
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(AppTokens.radiusS),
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
                              color: context.appExtras.success.withValues(alpha: 0.08),
                              borderRadius: BorderRadius.circular(AppTokens.radiusS),
                              border: Border.all(color: context.appExtras.success.withValues(alpha: 0.4)),
                            ),
                            child: Row(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                Text(
                                  'Change Due',
                                  style: TextStyle(
                                    color: context.appExtras.success,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                                Text(
                                  formatMoney(difference),
                                  style: TextStyle(
                                    color: context.appExtras.success,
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
                              color: context.appExtras.warning.withValues(alpha: 0.08),
                              borderRadius: BorderRadius.circular(AppTokens.radiusS),
                              border: Border.all(color: context.appExtras.warning.withValues(alpha: 0.4)),
                            ),
                            child: Row(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                Text(
                                  'Amount Due',
                                  style: TextStyle(
                                    color: context.appExtras.warning,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                                Text(
                                  formatMoney((-difference)),
                                  style: TextStyle(
                                    color: context.appExtras.warning,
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
                  foregroundColor: Theme.of(context).colorScheme.onPrimary,
                  padding: const EdgeInsets.symmetric(vertical: 16),
                  shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(AppTokens.radiusS)),
                ),
                child: Builder(
                  builder: (context) {
                    final paid = _amountPaidFor(_paymentMethod, _total);
                    final due = _total - paid;
                    if (due > 0.000001) {
                      return Text(
                          'Charge ${formatMoney(paid)} now \u00B7 ${formatMoney(due)} due');
                    }
                    return Text('Pay ${formatMoney(_total)}');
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
      borderRadius: BorderRadius.circular(AppTokens.radiusS),
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 12),
        decoration: BoxDecoration(
          color:
              isSelected ? Theme.of(context).colorScheme.primary : context.appExtras.panel,
          border: Border.all(
              color: isSelected
                  ? Theme.of(context).colorScheme.primary
                  : context.appExtras.border),
          borderRadius: BorderRadius.circular(AppTokens.radiusS),
        ),
        child: Column(
          children: [
            Icon(icon,
                color: isSelected ? Theme.of(context).colorScheme.onPrimary : context.appExtras.muted, size: 20),
            const SizedBox(height: 4),
            Text(
              method,
              style: TextStyle(
                color: isSelected ? Theme.of(context).colorScheme.onPrimary : context.appExtras.muted,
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
        borderRadius: BorderRadius.circular(AppTokens.radiusS),
        child: Container(
          padding:
              const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(AppTokens.radiusS),
            border: Border.all(color: context.appExtras.borderStrong),
          ),
          child: Row(
            children: [
              Icon(Icons.person_add_alt_1,
                  size: 18, color: context.appExtras.muted),
              const SizedBox(width: 8),
              Text(
                'Select customer (optional)',
                style: TextStyle(
                    color: context.appExtras.muted, fontSize: 13),
              ),
            ],
          ),
        ),
      );
    }
    return InkWell(
      onTap: _pickCustomer,
      borderRadius: BorderRadius.circular(AppTokens.radiusS),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(AppTokens.radiusS),
          border: Border.all(color: context.appExtras.borderStrong),
        ),
        child: Row(
          children: [
            Icon(Icons.person_outline,
                size: 18, color: context.appExtras.muted),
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
                      'Credit: ${formatMoney(customer.creditBalance)}',
                      style: TextStyle(
                          color: context.appExtras.success, fontSize: 11),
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
        Text(label, style: TextStyle(color: context.appExtras.muted, fontSize: 13)),
        Text(
          formatMoney(value),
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
            color: isBold ? Theme.of(context).colorScheme.onSurface : context.appExtras.muted,
            fontSize: isBold ? 14 : 12,
            fontWeight: isBold ? FontWeight.bold : FontWeight.normal,
          ),
        ),
        Text(
          formatMoney(value),
          style: TextStyle(
            fontWeight: isBold ? FontWeight.bold : FontWeight.w500,
            fontSize: isBold ? 16 : 12,
            color: value < 0
                ? context.appExtras.success
                : (isBold ? Theme.of(context).colorScheme.onSurface : context.appExtras.muted),
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final productsAsync = ref.watch(productsProvider);
    // Rebuild money labels when the shop currency changes.
    ref.watch(moneyFormatProvider);
    final colors = Theme.of(context).colorScheme;
    final extras = context.appExtras;

    return Scaffold(
      appBar: AppBar(
        title: const Text(
          'Sales',
          style: TextStyle(fontWeight: FontWeight.w600),
        ),
        centerTitle: false,
        bottom: TabBar(
          controller: _tabController,
          labelColor: colors.primary,
          unselectedLabelColor: extras.muted,
          indicatorColor: colors.primary,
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
                      borderRadius: BorderRadius.circular(AppTokens.radiusS),
                      borderSide: BorderSide(color: context.appExtras.border),
                    ),
                    enabledBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(AppTokens.radiusS),
                      borderSide: BorderSide(color: context.appExtras.border),
                    ),
                    filled: true,
                    fillColor: context.appExtras.panelAlt,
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
                        backgroundColor: context.appExtras.panel,
                        selectedColor: Theme.of(context).colorScheme.primary,
                        labelStyle: TextStyle(
                          color: isSelected ? Theme.of(context).colorScheme.onPrimary : Theme.of(context).colorScheme.onSurface,
                          fontSize: 12,
                        ),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(AppTokens.radiusL),
                          side: BorderSide(
                              color: isSelected
                                  ? Colors.transparent
                                  : context.appExtras.border),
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
                                size: 48, color: context.appExtras.border),
                            const SizedBox(height: 16),
                            Text('No products found',
                                style: TextStyle(color: context.appExtras.muted)),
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
                        final stockCount = isPackageEntry
                            ? pkg.packageCount
                            : isSingleEntry
                                ? product.looseStock
                                : product.stock;

                        return InkWell(
                          onTap: () =>
                              _addToCart(product, package: pkg),
                          onLongPress: () =>
                              _removeEntryFromCart(entry),
                          borderRadius: BorderRadius.circular(AppTokens.radiusS),
                          child: Container(
                            decoration: BoxDecoration(
                              border: Border.all(
                                color: isInCart
                                    ? Theme.of(context).colorScheme.primary
                                    : context.appExtras.border,
                                width: isInCart ? 2 : 1,
                              ),
                              borderRadius: BorderRadius.circular(AppTokens.radiusS),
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
                                                  .withValues(alpha: 0.05)
                                              : context.appExtras.panelAlt,
                                          borderRadius:
                                              const BorderRadius.vertical(
                                                  top: Radius.circular(AppTokens.radiusS)),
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
                                                    : context.appExtras.borderStrong,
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
                                                    ? context.appExtras.border
                                                    : Theme.of(context)
                                                        .colorScheme
                                                        .primary
                                                        .withValues(alpha: 0.1),
                                                borderRadius:
                                                    BorderRadius.circular(AppTokens.radiusS),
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
                                                      ? context.appExtras.muted
                                                      : Theme.of(context)
                                                          .colorScheme
                                                          .primary,
                                                ),
                                              ),
                                            ),
                                          ],
                                          const SizedBox(height: 2),
                                          Text(
                                            formatMoney(displayPrice),
                                            style: const TextStyle(
                                                fontWeight: FontWeight.bold,
                                                fontSize: 11),
                                          ),
                                          Text(
                                            isPackageEntry
                                                ? 'Stock: $stockCount pks'
                                                : 'Stock: $stockCount',
                                            style: TextStyle(
                                                color: context.appExtras.muted,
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
                                        style: TextStyle(
                                          color: Theme.of(context).colorScheme.onPrimary,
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
                                            color: context.appExtras.accentSoft,
                                            borderRadius:
                                                BorderRadius.circular(AppTokens.radiusS),
                                          ),
                                          child: Text(
                                            '$pkgName · ${unitsPerPkg ?? 1}u per pack',
                                            style: TextStyle(
                                                color: Theme.of(context).colorScheme.primary,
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
                                              '${formatMoney((item['price'] as num))}${pkgName != null ? ' / pack' : ' / unit'}',
                                              style: TextStyle(
                                                  color: context.appExtras.muted,
                                                  fontSize: 12),
                                            ),
                                            const SizedBox(width: 4),
                                            Icon(Icons.edit,
                                                size: 12,
                                                color: Theme.of(context).colorScheme.primary),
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
                                              BorderRadius.circular(AppTokens.radiusM),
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
                                              BorderRadius.circular(AppTokens.radiusM),
                                          child: const Icon(
                                              Icons.add_circle_outline,
                                              size: 26),
                                        ),
                                      ],
                                    ),
                                    const SizedBox(height: 4),
                                    Text(
                                      formatMoney(lineTotal),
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
                                            color: context.appExtras.muted,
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
                  color: context.appExtras.panel,
                  border: Border(top: BorderSide(color: context.appExtras.border)),
                ),
                child: SafeArea(
                  child: Column(
                    children: [
                      _buildCustomerTile(),
                      const SizedBox(height: 10),
                      Container(
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: context.appExtras.panelAlt,
                          borderRadius: BorderRadius.circular(AppTokens.radiusS),
                          border: Border.all(color: context.appExtras.border),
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
                                borderRadius:
                                    BorderRadius.circular(AppTokens.radiusS)),
                          ),
                          child: const Text(
                            'Checkout',
                            style: TextStyle(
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
        backgroundColor: colors.primary,
        foregroundColor: colors.onPrimary,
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

