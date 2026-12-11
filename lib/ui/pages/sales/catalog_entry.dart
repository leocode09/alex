import '../../../models/product.dart';

/// One sellable card: a product without packages, or one of its packages
/// (plus a "Single" card when the product also sells loose units).
class CatalogEntry {
  const CatalogEntry(this.product, [this.package]);

  final Product product;
  final ProductPackage? package;

  String get key => '${product.id}_${package?.id ?? ''}';

  bool get isSingle => package?.id == productPackageSingleItemId;
  bool get isPackage => package != null && !isSingle;

  /// "Rice (5 kg bag)" for a package card.
  String get displayName =>
      package != null ? '${product.name} (${package!.name})' : product.name;

  double get price => package != null
      ? sellingPriceForPackage(unitPrice: product.price, pkg: package!)
      : product.price;

  /// How many of this card can be sold now. The cart and the repository
  /// count stock in base units ([Product.stock]): singles beyond the loose
  /// units open a package, and a package can be sold whenever enough base
  /// units are left. So this reads [Product.stock], never the package
  /// buckets (which are only a split of it, and may never have been
  /// typed in).
  int get sellableCount {
    final stock = product.stock < 0 ? 0 : product.stock;
    if (!isPackage) return stock;
    final units = package!.unitsPerPackage;
    return units <= 0 ? 0 : stock ~/ units;
  }

  /// "Stock: 12 pks" / "Stock: 30".
  String get stockLabel =>
      isPackage ? 'Stock: $sellableCount pks' : 'Stock: $sellableCount';
}

/// Cards for [products]: one per product, or a Single card (when the unit
/// price is set) plus one per package.
List<CatalogEntry> buildCatalogEntries(Iterable<Product> products) {
  final entries = <CatalogEntry>[];
  for (final product in products) {
    if (product.packages.isEmpty) {
      entries.add(CatalogEntry(product));
      continue;
    }
    if (product.price > 0) {
      entries.add(CatalogEntry(
        product,
        ProductPackage(
          id: productPackageSingleItemId,
          name: 'Single',
          unitsPerPackage: 1,
        ),
      ));
    }
    for (final pkg in product.packages) {
      entries.add(CatalogEntry(product, pkg));
    }
  }
  return entries;
}

/// Whether [product] matches a catalog search: name, barcode or SKU
/// contains [query] (case-insensitive). An empty query matches all.
bool productMatchesQuery(Product product, String query) {
  final q = query.trim().toLowerCase();
  if (q.isEmpty) return true;
  return product.name.toLowerCase().contains(q) ||
      (product.barcode?.toLowerCase().contains(q) ?? false) ||
      (product.sku?.toLowerCase().contains(q) ?? false);
}
