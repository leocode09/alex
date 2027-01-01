import '../utils/search_match.dart';

/// Picker-only sentinel: single-item line uses [Product.price], not package math.
const String productPackageSingleItemId = '__single__';

/// Selling price for one cart line of [pkg] given the product's per-unit price.
double sellingPriceForPackage({
  required double unitPrice,
  required ProductPackage pkg,
}) {
  if (pkg.id == productPackageSingleItemId) return unitPrice;
  return pkg.packagePrice ?? (unitPrice * pkg.unitsPerPackage);
}

/// Base units represented by [packages] using each line's [ProductPackage.packageCount].
int baseUnitsInPackages(List<ProductPackage> packages) {
  var sum = 0;
  for (final p in packages) {
    sum += p.packageCount * p.unitsPerPackage;
  }
  return sum;
}

/// Total sellable base units: loose singles plus units held in named packages.
int totalBaseUnitsStock(Product product) {
  return product.looseStock + baseUnitsInPackages(product.packages);
}

/// A sellable package preset for a product (e.g. 1 item, 1/4 pack, 1/2 pack, full pack).
/// When [packagePrice] is null, selling price is [Product.price] × [unitsPerPackage].
/// [packageCount] is how many of this package are in stock (inventory in package units).
class ProductPackage {
  final String id;
  final String name;
  final int unitsPerPackage;
  final double? packagePrice;
  final double? packageCostPrice;
  final int packageCount;

  ProductPackage({
    required this.id,
    required this.name,
    required this.unitsPerPackage,
    this.packagePrice,
    this.packageCostPrice,
    this.packageCount = 0,
  });

  Map<String, dynamic> toMap() {
    return {
      'id': id,
      'name': name,
      'unitsPerPackage': unitsPerPackage,
      if (packagePrice != null) 'packagePrice': packagePrice,
      if (packageCostPrice != null) 'packageCostPrice': packageCostPrice,
      'packageCount': packageCount,
    };
  }

  factory ProductPackage.fromMap(Map<String, dynamic> map) {
    return ProductPackage(
      id: map['id'] as String,
      name: map['name'] as String,
      unitsPerPackage: (map['unitsPerPackage'] as num).toInt(),
      packagePrice: map['packagePrice'] != null
          ? (map['packagePrice'] as num).toDouble()
          : null,
      packageCostPrice: map['packageCostPrice'] != null
          ? (map['packageCostPrice'] as num).toDouble()
          : null,
      packageCount: (map['packageCount'] as num?)?.toInt() ?? 0,
    );
  }

  ProductPackage copyWith({
    String? id,
    String? name,
    int? unitsPerPackage,
    double? packagePrice,
    double? packageCostPrice,
    int? packageCount,
  }) {
    return ProductPackage(
      id: id ?? this.id,
      name: name ?? this.name,
      unitsPerPackage: unitsPerPackage ?? this.unitsPerPackage,
      packagePrice: packagePrice ?? this.packagePrice,
      packageCostPrice: packageCostPrice ?? this.packageCostPrice,
      packageCount: packageCount ?? this.packageCount,
    );
  }
}

class Product {
  final String id;
  final String name;
  final double price;
  final double? costPrice;
  final int stock;
  /// Base units not attributed to a named package line (singles / unallocated).
  final int looseStock;
  final String? barcode;
  final String? sku;
  final String? description;
  final String? category;
  final String? supplier;
  final List<ProductPackage> packages;
  final DateTime createdAt;
  final DateTime updatedAt;

  Product({
    required this.id,
    required this.name,
    required this.price,
    this.costPrice,
    required this.stock,
    this.looseStock = 0,
    this.barcode,
    this.sku,
    this.description,
    this.category,
    this.supplier,
    List<ProductPackage>? packages,
    DateTime? createdAt,
    DateTime? updatedAt,
  })  : packages = packages ?? [],
        createdAt = createdAt ?? DateTime.now(),
        updatedAt = updatedAt ?? DateTime.now();

  Map<String, dynamic> toMap() {
    return {
      'id': id,
      'name': name,
      'price': price,
      'costPrice': costPrice,
      'stock': stock,
      'looseStock': looseStock,
      'barcode': barcode,
      'sku': sku,
      'description': description,
      'category': category,
      'supplier': supplier,
      'packages': packages.map((p) => p.toMap()).toList(),
      'createdAt': createdAt.toIso8601String(),
      'updatedAt': updatedAt.toIso8601String(),
    };
  }

  factory Product.fromMap(Map<String, dynamic> map) {
    final packages = (map['packages'] as List<dynamic>?)
            ?.map((e) => ProductPackage.fromMap(e as Map<String, dynamic>))
            .toList() ??
        [];
    final stock = (map['stock'] as num?)?.toInt() ?? 0;
    int looseStock;
    if (map['looseStock'] != null) {
      looseStock = (map['looseStock'] as num).toInt();
    } else {
      final inPackages = baseUnitsInPackages(packages);
      looseStock = inPackages > 0 ? (stock - inPackages).clamp(0, stock) : stock;
    }
    return Product(
      id: map['id'] as String,
      name: map['name'] as String,
      price: (map['price'] as num).toDouble(),
      costPrice: map['costPrice'] != null
          ? (map['costPrice'] as num).toDouble()
          : null,
      stock: stock,
      looseStock: looseStock,
      barcode: map['barcode'] as String?,
      sku: map['sku'] as String?,
      description: map['description'] as String?,
      category: map['category'] as String?,
      supplier: map['supplier'] as String?,
      packages: packages,
      createdAt: DateTime.parse(map['createdAt'] as String),
      updatedAt: DateTime.parse(map['updatedAt'] as String),
    );
  }

  Product copyWith({
    String? id,
    String? name,
    double? price,
    double? costPrice,
    int? stock,
    int? looseStock,
    String? barcode,
    String? sku,
    String? description,
    String? category,
    String? supplier,
    List<ProductPackage>? packages,
    DateTime? createdAt,
    DateTime? updatedAt,
  }) {
    return Product(
      id: id ?? this.id,
      name: name ?? this.name,
      price: price ?? this.price,
      costPrice: costPrice ?? this.costPrice,
      stock: stock ?? this.stock,
      looseStock: looseStock ?? this.looseStock,
      barcode: barcode ?? this.barcode,
      sku: sku ?? this.sku,
      description: description ?? this.description,
      category: category ?? this.category,
      supplier: supplier ?? this.supplier,
      packages: packages ?? this.packages,
      createdAt: createdAt ?? this.createdAt,
      updatedAt: updatedAt ?? this.updatedAt,
    );
  }
}

/// Shared stock thresholds: one definition for the inventory pages, the
/// stock sheet, reports and product details.
abstract final class StockLevels {
  /// At or below this many base units (and above zero) stock is "low".
  static const int lowThreshold = 20;

  static bool isOut(int stock) => stock <= 0;

  static bool isLow(int stock) => stock > 0 && stock <= lowThreshold;

  /// Out of stock or low: needs reordering.
  static bool needsReorder(int stock) => stock <= lowThreshold;
}

/// Whether [product] matches a free-text search: its name, barcode, SKU or
/// category contains [query] (trimmed, case-insensitive), or its name holds
/// the letters in order ("dz" finds "DAMP ZM", see [searchRank]). An empty
/// query matches every product. Shared by the inventory catalog, the stock
/// receipts and the sales catalog so search behaves the same everywhere.
bool productMatchesQuery(Product product, String query) =>
    productSearchRank(product, query) != null;

/// [searchRank] of [product]: by name, else by barcode, SKU or category.
int? productSearchRank(Product product, String query) => searchRank(
      query,
      names: [product.name],
      codes: [product.barcode, product.sku, product.category],
    );

/// How many [pkg] packs the product's total stock could make. Display
/// figure for catalog cards: selling a pack draws on [Product.stock] (loose
/// units and other packs are opened as needed), so this is what can be
/// sold, whatever the sealed [ProductPackage.packageCount] says.
int packsAvailable(Product product, ProductPackage pkg) {
  if (pkg.unitsPerPackage <= 0 || product.stock <= 0) return 0;
  return product.stock ~/ pkg.unitsPerPackage;
}
