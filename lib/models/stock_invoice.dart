/// What a stock invoice lists.
enum StockInvoiceKind {
  /// What is in the store: a count of the shelf.
  inStore('in_store', 'In store'),

  /// Goods that came in.
  cameIn('came_in', 'Came in'),

  /// What sold between two [inStore] invoices, made by the app.
  sold('sold', 'Sold');

  const StockInvoiceKind(this.code, this.label);

  /// Stored value.
  final String code;
  final String label;

  static StockInvoiceKind fromCode(Object? code) =>
      values.firstWhere((k) => k.code == code,
          orElse: () => throw FormatException('Unknown stock invoice: $code'));
}

/// One product on a stock invoice. Quantities are in single units.
class StockInvoiceLine {
  const StockInvoiceLine({
    required this.productId,
    required this.name,
    required this.units,
    required this.amount,
    this.text,
    this.packages = const {},
    this.singles = 0,
    this.before = 0,
    this.cameIn = 0,
    this.left = 0,
    this.change = 0,
    this.profit,
  });

  final String productId;

  /// Starts the [productId] of a line kept for the record only: a paper
  /// list copied into the shop. It never counts, moves or sells stock, so
  /// the app must not take it for a count of that product.
  static const String listPrefix = 'list-';

  bool get isListOnly => productId.startsWith(listPrefix);

  /// The product this line is about, record-only or not.
  String get realProductId =>
      isListOnly ? productId.substring(listPrefix.length) : productId;
  final String name;

  /// Units in the store, that came in, or that sold.
  final int units;

  /// [units] at the selling price (for a sold line: what they sold for).
  final double amount;

  /// [units] in packages ("3 Crate + 5"); null when sold by the unit.
  final String? text;

  /// What was typed: whole packages by package id, and loose units.
  final Map<String, int> packages;
  final int singles;

  /// Units before this invoice: on a sold line, the last count.
  final int before;

  /// Sold lines: units that came in since [before], and units left.
  final int cameIn;
  final int left;

  /// In-store lines: what the count itself added to (or took from) the
  /// stock, not counting the sale it made. Deleting the invoice takes it
  /// back.
  final int change;

  /// Sold lines; null when a cost price is missing.
  final double? profit;

  /// Units that moved for another reason than a delivery or a sale
  /// (damage, a corrected stock): what is left differs from
  /// before + came in - sold by this much.
  int get other => left - (before + cameIn - units);

  String get quantityText => text ?? '$units';

  StockInvoiceLine copyWith(
          {String? productId, double? amount, double? profit}) =>
      StockInvoiceLine(
        productId: productId ?? this.productId,
        name: name,
        units: units,
        amount: amount ?? this.amount,
        text: text,
        packages: packages,
        singles: singles,
        before: before,
        cameIn: cameIn,
        left: left,
        change: change,
        profit: profit ?? this.profit,
      );

  Map<String, dynamic> toMap() => {
        'productId': productId,
        'name': name,
        'units': units,
        'amount': amount,
        if (text != null) 'text': text,
        if (packages.isNotEmpty) 'packages': packages,
        if (singles != 0) 'singles': singles,
        if (before != 0) 'before': before,
        if (cameIn != 0) 'cameIn': cameIn,
        if (left != 0) 'left': left,
        if (change != 0) 'change': change,
        if (profit != null) 'profit': profit,
      };

  factory StockInvoiceLine.fromMap(Map<String, dynamic> map) {
    int number(String key) => (map[key] as num?)?.toInt() ?? 0;
    final packages = map['packages'];
    return StockInvoiceLine(
      productId: map['productId'] as String,
      name: map['name'] as String? ?? '',
      units: number('units'),
      amount: (map['amount'] as num?)?.toDouble() ?? 0,
      text: map['text'] as String?,
      packages: packages is Map
          ? {
              for (final e in packages.entries)
                if (e.value is num) '${e.key}': (e.value as num).toInt(),
            }
          : const {},
      singles: number('singles'),
      before: number('before'),
      cameIn: number('cameIn'),
      left: number('left'),
      change: number('change'),
      profit: (map['profit'] as num?)?.toDouble(),
    );
  }
}

/// A list of products with their quantities: what is in the store, what
/// came in, or what sold in between. Written once; changing one deletes it
/// and writes a new one. Synced as its own collection (`stockInvoices`),
/// which older versions ignore.
class StockInvoice {
  StockInvoice({
    required this.id,
    required this.kind,
    required this.lines,
    required this.createdAt,
    this.author = '',
    this.countId,
    this.saleId,
    this.since,
  });

  final String id;
  final StockInvoiceKind kind;
  final List<StockInvoiceLine> lines;
  final DateTime createdAt;

  /// Who made it.
  final String author;

  /// Sold invoices: the in-store invoice that made it.
  final String? countId;

  /// Sold invoices: the receipt booked for what was missing (null when the
  /// till had already sold all of it).
  final String? saleId;

  /// Sold invoices: when the store was last counted.
  final DateTime? since;

  /// An in-store or came-in invoice kept for the record only (see
  /// [StockInvoiceLine.listPrefix]).
  bool get isListOnly =>
      kind != StockInvoiceKind.sold &&
      lines.isNotEmpty &&
      lines.every((l) => l.isListOnly);

  double get total => lines.fold(0.0, (sum, l) => sum + l.amount);
  int get units => lines.fold(0, (sum, l) => sum + l.units);

  /// Null when a line has no cost price.
  double? get profit {
    var total = 0.0;
    for (final line in lines) {
      final p = line.profit;
      if (p == null) return null;
      total += p;
    }
    return total;
  }

  Map<String, dynamic> toMap() => {
        'id': id,
        'kind': kind.code,
        'lines': [for (final l in lines) l.toMap()],
        'createdAt': createdAt.toIso8601String(),
        'author': author,
        if (countId != null) 'countId': countId,
        if (saleId != null) 'saleId': saleId,
        if (since != null) 'since': since!.toIso8601String(),
      };

  factory StockInvoice.fromMap(Map<String, dynamic> map) {
    final since = map['since'];
    return StockInvoice(
      id: map['id'] as String,
      kind: StockInvoiceKind.fromCode(map['kind']),
      lines: [
        for (final item in (map['lines'] as List? ?? const []))
          if (item is Map)
            StockInvoiceLine.fromMap(Map<String, dynamic>.from(item)),
      ],
      createdAt: DateTime.parse(map['createdAt'] as String),
      author: map['author'] as String? ?? '',
      countId: map['countId'] as String?,
      saleId: map['saleId'] as String?,
      since: since is String ? DateTime.tryParse(since) : null,
    );
  }
}
