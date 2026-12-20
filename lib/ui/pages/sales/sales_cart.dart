import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../../models/customer.dart';
import '../../../models/product.dart';
import '../../../models/sale.dart';
import '../../../services/data_slot.dart';

/// One line in the Sales cart: a product, or one package of it.
class CartLine {
  CartLine({
    required this.productId,
    required this.name,
    required this.price,
    required this.quantity,
    this.stock = 0,
    this.packageId,
    this.packageName,
    this.unitsPerPackage,
    this.costPrice,
  });

  final String productId;

  /// "Rice (5 kg bag)" for a package line.
  final String name;

  /// Price per unit, or per package for a package line.
  double price;

  /// Units, or packages for a package line.
  int quantity;

  /// Product stock when the line was added (kept for the saved cart).
  final int stock;
  final String? packageId;
  final String? packageName;

  /// Base units in one [quantity]; null on lines saved by older versions
  /// (one unit).
  final int? unitsPerPackage;

  /// Cost per base unit at the time of adding.
  final double? costPrice;

  int get units => unitsPerPackage ?? 1;
  int get baseUnits => quantity * units;
  double get lineTotal => price * quantity;

  /// The product name without the "(package)" suffix.
  String get displayName {
    final pkg = packageName;
    if (pkg != null && name.endsWith('($pkg)')) {
      return name.substring(0, name.length - pkg.length - 2).trim();
    }
    return name;
  }

  bool matches(String productId, String? packageId) =>
      this.productId == productId && this.packageId == packageId;

  SaleItem toSaleItem() => SaleItem(
        productId: productId,
        productName: name,
        quantity: quantity,
        price: price,
        packageId: packageId,
        packageName: packageName,
        unitsPerPackage: unitsPerPackage,
        costPrice: costPrice,
      );

  /// Same keys the cart has always been saved with.
  Map<String, dynamic> toJson() => {
        'id': productId,
        'name': name,
        'price': price,
        'quantity': quantity,
        'stock': stock,
        'packageId': packageId,
        'packageName': packageName,
        'unitsPerPackage': unitsPerPackage,
        'costPrice': costPrice,
      };

  static CartLine? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final id = raw['id'];
    final name = raw['name'];
    final price = raw['price'];
    final quantity = raw['quantity'];
    if (id is! String || name is! String || price is! num || quantity is! num) {
      return null;
    }
    return CartLine(
      productId: id,
      name: name,
      price: price.toDouble(),
      quantity: quantity.toInt(),
      stock: (raw['stock'] as num?)?.toInt() ?? 0,
      packageId: raw['packageId'] as String?,
      packageName: raw['packageName'] as String?,
      unitsPerPackage: (raw['unitsPerPackage'] as num?)?.toInt(),
      costPrice: (raw['costPrice'] as num?)?.toDouble(),
    );
  }
}

/// Result of [SalesCart.setQuantity].
enum CartQuantityResult { updated, capped, removed }

/// The Sales page order: cart lines (saved on the device so a restart
/// keeps them), the picked customer and the store credit asked for.
/// Stock caps count base units across every line of a product.
class SalesCart extends ChangeNotifier {
  SalesCart({bool persist = true}) : _persist = persist {
    if (persist) DataSlot.changes.addListener(_onSlotChanged);
  }

  static const String prefsKey = 'cart';

  final bool _persist;
  final List<CartLine> _lines = [];
  Customer? _customer;
  double _creditRequested = 0.0;

  List<CartLine> get lines => List.unmodifiable(_lines);
  int get length => _lines.length;
  bool get isEmpty => _lines.isEmpty;
  Customer? get customer => _customer;

  double get subtotal => _lines.fold(0.0, (sum, line) => sum + line.lineTotal);

  /// Credit that may be applied: the customer's balance, at most the
  /// subtotal.
  double get maxApplicableCredit {
    final c = _customer;
    if (c == null || c.creditBalance <= 0) return 0.0;
    return c.creditBalance < subtotal ? c.creditBalance : subtotal;
  }

  /// Credit actually applied: what was asked for, capped by the balance
  /// and the current subtotal (the cart may have shrunk since).
  double get effectiveCredit {
    final max = maxApplicableCredit;
    if (_creditRequested <= 0) return 0.0;
    return _creditRequested > max ? max : _creditRequested;
  }

  double get total {
    final t = subtotal - effectiveCredit;
    return t < 0 ? 0.0 : t;
  }

  void setCustomer(Customer? customer) {
    _customer = customer;
    _creditRequested = 0.0;
    notifyListeners();
  }

  void requestCredit(double amount) {
    _creditRequested = amount < 0 ? 0.0 : amount;
    notifyListeners();
  }

  /// Base units of [productId] across every line.
  int baseUnitsInCart(String productId) => _lines.fold(
      0, (sum, l) => l.productId == productId ? sum + l.baseUnits : sum);

  /// Quantity on the line for [productId] / [packageId] (0 when none).
  int quantityOf(String productId, String? packageId) {
    for (final l in _lines) {
      if (l.matches(productId, packageId)) return l.quantity;
    }
    return 0;
  }

  /// Adds one of [product] (or one [package] of it). False, and nothing
  /// added, when the stock does not cover it.
  bool add(Product product, {ProductPackage? package}) {
    final units = package?.unitsPerPackage ?? 1;
    if (baseUnitsInCart(product.id) + units > product.stock) return false;
    final packageId = package?.id;
    final index = _lines.indexWhere((l) => l.matches(product.id, packageId));
    if (index >= 0) {
      _lines[index].quantity++;
    } else {
      _lines.add(CartLine(
        productId: product.id,
        name: package != null
            ? '${product.name} (${package.name})'
            : product.name,
        price: package != null
            ? sellingPriceForPackage(unitPrice: product.price, pkg: package)
            : product.price,
        quantity: 1,
        stock: product.stock,
        packageId: packageId,
        packageName: package?.name,
        unitsPerPackage: units,
        costPrice: package?.packageCostPrice != null
            ? package!.packageCostPrice! / package.unitsPerPackage
            : product.costPrice,
      ));
    }
    _changed();
    return true;
  }

  /// One fewer on line [index]; the line goes at zero.
  void decrement(int index) {
    if (index < 0 || index >= _lines.length) return;
    if (_lines[index].quantity > 1) {
      _lines[index].quantity--;
    } else {
      _lines.removeAt(index);
    }
    _changed();
  }

  void removeAt(int index) {
    if (index < 0 || index >= _lines.length) return;
    _lines.removeAt(index);
    _changed();
  }

  /// Removes the line for [productId] / [packageId].
  void removeEntry(String productId, String? packageId) {
    final before = _lines.length;
    _lines.removeWhere((l) => l.matches(productId, packageId));
    if (_lines.length != before) _changed();
  }

  /// Most line [index] may hold given [product]'s stock and the other
  /// lines for it.
  int maxLineQuantity(int index, Product product) {
    final line = _lines[index];
    final others = baseUnitsInCart(product.id) - line.baseUnits;
    final maxBase = product.stock - others;
    if (maxBase < line.units) return 0;
    return maxBase ~/ line.units;
  }

  /// Sets line [index] to [requested], capped by stock; 0 or less (or no
  /// stock left) removes it.
  CartQuantityResult setQuantity(int index, int requested, Product product) {
    if (requested <= 0) {
      removeAt(index);
      return CartQuantityResult.removed;
    }
    final max = maxLineQuantity(index, product);
    final next = requested > max ? max : requested;
    if (next < 1) {
      removeAt(index);
      return CartQuantityResult.removed;
    }
    _lines[index].quantity = next;
    _changed();
    return next < requested
        ? CartQuantityResult.capped
        : CartQuantityResult.updated;
  }

  void setPrice(int index, double price) {
    if (index < 0 || index >= _lines.length || price <= 0) return;
    _lines[index].price = price;
    _changed();
  }

  /// Empties the cart and forgets the customer and credit.
  void clear() {
    _lines.clear();
    _customer = null;
    _creditRequested = 0.0;
    _changed();
  }

  List<SaleItem> toSaleItems() => [for (final l in _lines) l.toSaleItem()];

  /// The phone switched shops: this shop's saved cart replaces the lines.
  void _onSlotChanged() {
    _lines.clear();
    _customer = null;
    _creditRequested = 0.0;
    notifyListeners();
    unawaited(restore());
  }

  @override
  void dispose() {
    if (_persist) DataSlot.changes.removeListener(_onSlotChanged);
    super.dispose();
  }

  /// Loads the saved cart (an unreadable one is dropped).
  Future<void> restore() async {
    if (!_persist) return;
    final key = DataSlot.key(prefsKey);
    final prefs = await SharedPreferences.getInstance();
    if (key != DataSlot.key(prefsKey)) return;
    final raw = prefs.getString(key);
    if (raw == null || raw.isEmpty) return;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return;
      _lines
        ..clear()
        ..addAll(decoded.map(CartLine.fromJson).whereType<CartLine>());
      notifyListeners();
    } catch (e) {
      debugPrint('SalesCart: saved cart unreadable: $e');
    }
  }

  void _changed() {
    notifyListeners();
    if (_persist) _save();
  }

  Future<void> _save() async {
    // Named before any await: a save never lands in another shop's slot.
    final key = DataSlot.key(prefsKey);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        key,
        jsonEncode([for (final l in _lines) l.toJson()]),
      );
    } catch (e) {
      debugPrint('SalesCart: save failed: $e');
    }
  }
}
