import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:uuid/uuid.dart';

import '../../../helpers/license_gate.dart';
import '../../../models/license_policy.dart';
import '../../../helpers/pin_protection.dart';
import '../../../models/product.dart';
import '../../../models/inventory_movement.dart';
import '../../../models/sale.dart';
import '../../../providers/inventory_movement_provider.dart';
import '../../../providers/product_provider.dart';
import '../../../providers/sale_provider.dart';
import '../../../providers/stock_sheet_provider.dart';
import '../../../services/identity_label.dart';
import '../../../services/pin_service.dart';
import '../../../services/sale_ledger_service.dart';
import '../../../services/stock_sheet.dart';
import '../../../services/stock_sheet_history.dart';
import '../../../services/stock_sheet_sales.dart';
import '../../../utils/money_format.dart';
import '../../design_system/app_theme_extensions.dart';
import '../../design_system/app_tokens.dart';
import '../../design_system/widgets/app_search_field.dart';
import 'day_receipt_page.dart';
import 'widgets/package_quantity.dart';
import 'widgets/stock_entry_dialog.dart';

const double _rowHeight = 52;

/// A package (or the loose units) under its product.
const double _subRowHeight = 34;
const double _headingHeight = 52;
const double _cellWidth = 72;

/// Counts this large are shortened in the day cells ("11.1M", "240K").
const int _shortenFrom = 100000;
final NumberFormat _compact = NumberFormat.compact();

/// A count as it fits a day cell.
String _cellNumber(int value) =>
    value.abs() < _shortenFrom ? '$value' : _compact.format(value);

/// What a product's row is counted in: its biggest package (packages
/// are the default), else single units.
class _Measure {
  const _Measure._(this.size, this.package);

  static const units = _Measure._(1, null);

  factory _Measure.of(Product product) {
    ProductPackage? biggest;
    for (final pkg in sheetPackages(product)) {
      if (biggest == null || pkg.unitsPerPackage > biggest.unitsPerPackage) {
        biggest = pkg;
      }
    }
    return biggest == null
        ? units
        : _Measure._(biggest.unitsPerPackage, biggest);
  }

  /// Units in one; 1 for single units.
  final int size;
  final ProductPackage? package;

  /// Whole packages in [units] (the loose rest shows under the product
  /// once it is picked).
  String count(int units) => _cellNumber(units ~/ size);

  /// What came in or went out, in packages: whole when it is, else to
  /// one decimal.
  String flow(int units) {
    if (units % size == 0) return _cellNumber(units ~/ size);
    final value = units / size;
    if (value < 0.1) return '<0.1';
    return value.toStringAsFixed(1);
  }

  /// "1 Crate + 6", or "30" without packages.
  String short(int units) {
    final pkg = package;
    if (pkg == null) return '$units';
    final rest = units % size;
    return '${units ~/ size} ${pkg.name}${rest == 0 ? '' : ' + $rest'}';
  }

  /// "30 units", plus "= 1 Crate + 6" for a package.
  String describe(int units) =>
      package == null ? '$units units' : '$units units = ${short(units)}';
}

/// Below this body height the header collapses to just the search field.
const double _compactBelowHeight = 480;

/// One line of the table: a product, or one of its packages ("Crate
/// (24)") or its loose units under it.
class _SheetLine {
  const _SheetLine(this.row, this.stripe, [this.package]);

  final StockSheetRow row;

  /// The product's position, so its packages share its stripe.
  final int stripe;

  /// Null for the product itself; [sheetSinglePackage] for loose units.
  final ProductPackage? package;

  bool get isProduct => package == null;
  double get height => isProduct ? _rowHeight : _subRowHeight;

  /// What is on the shelf now: whole packages, or loose units.
  int get now => package!.id == productPackageSingleItemId
      ? row.product.looseStock
      : package!.packageCount;
}

/// Daily stock sheet (ported from Leonidas): one row per product, its
/// packages under it, one column per day. Past days are read from the
/// movement log. Tapping today records a count (the gap is sold), a sale
/// or a delivery; so does tapping an earlier day, for that day (today's
/// stock follows). Tapping a day's date opens that day's receipt.
class StockSheetPage extends ConsumerStatefulWidget {
  const StockSheetPage({super.key});

  @override
  ConsumerState<StockSheetPage> createState() => _StockSheetPageState();
}

class _StockSheetPageState extends ConsumerState<StockSheetPage> {
  String? _selectedProductId;

  /// The earlier day picked for the selected product: Count, Sold and
  /// Delivery record for it. Null for today.
  DateTime? _selectedDay;

  /// The sheet last built, for an earlier day's figures.
  StockSheet? _sheet;

  /// "Sat, Dec 19".
  static String _dayLabel(DateTime day) => DateFormat('EEE, MMM d').format(day);

  /// [day] at the time of day it is now: where an entry for an earlier
  /// day is placed, so entries of one day keep the order they were typed.
  static DateTime _timeOn(DateTime day) {
    final now = DateTime.now();
    return DateTime(day.year, day.month, day.day, now.hour, now.minute,
        now.second, now.millisecond);
  }

  /// [time] when it falls on an earlier day than today, else null.
  static DateTime? _earlier(DateTime time) {
    final now = DateTime.now();
    final today =
        time.year == now.year && time.month == now.month && time.day == now.day;
    return today ? null : time;
  }

  /// The stock of [product] at the end of [day], from the sheet; null when
  /// the sheet does not know it.
  int? _countOn(Product product, DateTime day) {
    final sheet = _sheet;
    if (sheet == null) return null;
    final i = sheet.days.indexOf(StockSheet.dayOf(day));
    if (i < 0) return null;
    for (final row in sheet.rows) {
      if (row.product.id == product.id) return row.cells[i].count;
    }
    return null;
  }

  /// Picks [productId] (and [day], or today).
  void _pick(String productId, [DateTime? day]) => setState(() {
        _selectedProductId = productId;
        _selectedDay = day;
      });

  /// Set once the stock PIN has been entered (or isn't needed) on this
  /// visit.
  bool _unlocked = false;

  /// Set once the sales PIN has been entered (or isn't needed).
  bool _salesUnlocked = false;

  final TextEditingController _searchController = TextEditingController();
  String _query = '';

  // AppSearchField debounces typing itself.
  void _onSearchChanged(String value) {
    setState(() => _query = value.trim());
  }

  /// Show only products that are low or out of stock.
  bool _lowOnly = false;

  // Memoised on (rows, query, low only, selection).
  List<StockSheetRow>? _filterInput;
  String? _filterQuery;
  bool? _filterLowOnly;
  String? _filterSelected;
  List<_SheetLine> _lines = const [];

  /// Lines of the rows whose product matches the search
  /// ([productMatchesQuery]: name, barcode, SKU or category) and, with
  /// [_lowOnly], needs reordering; the selected product's packages under
  /// it (the others stay one line each).
  List<_SheetLine> _filter(List<StockSheetRow> rows) {
    if (identical(rows, _filterInput) &&
        _query == _filterQuery &&
        _lowOnly == _filterLowOnly &&
        _selectedProductId == _filterSelected) {
      return _lines;
    }
    _filterInput = rows;
    _filterQuery = _query;
    _filterLowOnly = _lowOnly;
    _filterSelected = _selectedProductId;
    final lines = <_SheetLine>[];
    var index = 0;
    for (final row in rows) {
      if (_query.isNotEmpty && !productMatchesQuery(row.product, _query)) {
        continue;
      }
      if (_lowOnly && !StockLevels.needsReorder(row.product.stock)) continue;
      lines.add(_SheetLine(row, index));
      final packages = row.product.id == _selectedProductId
          ? sheetPackages(row.product)
          : const <ProductPackage>[];
      if (packages.isNotEmpty) {
        for (final pkg in packages) {
          lines.add(_SheetLine(row, index, pkg));
        }
        // Packages are the default: loose units get a line only when
        // there are some.
        if (row.product.looseStock > 0) {
          lines.add(_SheetLine(row, index, sheetSinglePackage));
        }
      }
      index++;
    }
    return _lines = lines;
  }

  // Memoised per sheet.
  StockSheet? _lowInput;
  List<Product> _low = const [];

  List<Product> _lowStock(StockSheet sheet) {
    if (identical(sheet, _lowInput)) return _low;
    _lowInput = sheet;
    return _low = [
      for (final row in sheet.rows)
        if (StockLevels.needsReorder(row.product.stock)) row.product,
    ];
  }

  /// The frozen name column and the day rows scroll together vertically:
  /// each list builds only the rows on screen.
  final ScrollController _namesScroll = ScrollController();
  final ScrollController _daysScroll = ScrollController();
  bool _syncingScroll = false;

  @override
  void initState() {
    super.initState();
    _namesScroll.addListener(() => _syncScroll(_namesScroll, _daysScroll));
    _daysScroll.addListener(() => _syncScroll(_daysScroll, _namesScroll));
  }

  void _syncScroll(ScrollController from, ScrollController to) {
    if (_syncingScroll || !from.hasClients || !to.hasClients) return;
    if (to.offset == from.offset) return;
    _syncingScroll = true;
    to.jumpTo(from.offset.clamp(0.0, to.position.maxScrollExtent));
    _syncingScroll = false;
  }

  @override
  void dispose() {
    _searchController.dispose();
    _namesScroll.dispose();
    _daysScroll.dispose();
    super.dispose();
  }

  Future<bool> _ensureUnlocked() async {
    if (_unlocked) return true;
    if (!await LicenseGate.ensure(context, FeatureKey.inventoryEdit)) {
      return false;
    }
    if (!mounted) return false;
    final allowed = await PinProtection.requirePinIfNeeded(
      context,
      isRequired: () => PinService().isPinRequired(PinKeys.adjustStock),
      title: 'Stock Sheet',
      subtitle: 'Enter PIN to record counts and deliveries',
    );
    if (allowed && mounted) setState(() => _unlocked = true);
    return allowed;
  }

  Future<bool> _ensureCanSell() async {
    if (_salesUnlocked) return true;
    if (!await LicenseGate.ensure(context, FeatureKey.sales)) return false;
    if (!mounted) return false;
    final allowed = await PinProtection.requirePinIfNeeded(
      context,
      isRequired: () => PinService().isPinRequired(PinKeys.createSale),
      title: 'Stock Sheet',
      subtitle: 'Enter PIN to record sales',
    );
    if (allowed) _salesUnlocked = true;
    return allowed;
  }

  /// Set once the receipt edit / delete PIN has been entered.
  bool _receiptsUnlocked = false;

  /// Changing a receipt recorded earlier: the sales license and the
  /// receipt edit or delete PIN, once per visit.
  Future<bool> _ensureCanChangeSales() async {
    if (_receiptsUnlocked) return true;
    if (!await LicenseGate.ensure(context, FeatureKey.sales)) return false;
    if (!mounted) return false;
    final pins = PinService();
    final allowed = await PinProtection.requirePinIfNeeded(
      context,
      isRequired: () async =>
          await pins.isPinRequired(PinKeys.editReceipt) ||
          await pins.isPinRequired(PinKeys.deleteReceipt),
      title: 'Stock Sheet',
      subtitle: 'Enter PIN to change sales',
    );
    if (allowed) _receiptsUnlocked = true;
    return allowed;
  }

  void _showMessage(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  String _reference() => 'stock_sheet_${DateTime.now().millisecondsSinceEpoch}';

  void _openDayReceipt(DateTime day) {
    Navigator.of(context).push(
      MaterialPageRoute<void>(builder: (_) => DayReceiptPage(day: day)),
    );
  }

  /// Opens the count / sold / delivery dialog for [product] and records
  /// what was typed.
  Future<void> _openEntry(Product product, StockEntryMode mode) async {
    final day = _selectedDay;
    _pick(product.id, day);
    final ready = mode == StockEntryMode.sold
        ? await _ensureCanSell()
        : await _ensureUnlocked();
    if (!ready || !mounted) return;
    if (day != null) {
      await _openEarlierEntry(product, mode, day);
      return;
    }
    final entry =
        await showStockEntryDialog(context, product: product, mode: mode);
    if (entry == null || !mounted) return;
    await _record(product, entry);
  }

  /// The dialog for an earlier [day]: it starts from the stock the sheet
  /// shows at the end of that day, and what is typed is recorded for that
  /// day (today's stock moves by the same amount).
  Future<void> _openEarlierEntry(
      Product product, StockEntryMode mode, DateTime day) async {
    final count = _countOn(product, day);
    if (count == null) {
      _showMessage('No record of ${product.name} on ${_dayLabel(day)}.');
      return;
    }
    final shelf = sheetDayShelf(product, count);
    final entry = await showStockEntryDialog(
      context,
      product: shelf,
      mode: mode,
      dayLabel: _dayLabel(day),
    );
    if (entry == null || !mounted) return;
    await _record(product, entry, at: _timeOn(day), dayProduct: shelf);
  }

  /// Records [entry] of [product]; for an earlier day, [at] is where it is
  /// placed and [dayProduct] the product as it stood at the end of it.
  Future<void> _record(Product product, StockEntry entry,
      {DateTime? at, Product? dayProduct}) async {
    final q = entry.quantity;
    switch (entry.mode) {
      case StockEntryMode.delivery:
        if (!await _ensureUnlocked()) return;
        await _addDelivery(product, q, at: at);
      case StockEntryMode.sold:
        final outcome = StockSheetSales.sold(dayProduct ?? product,
            packages: q.packages, singles: q.singles);
        if (await _sell(product, outcome.lines, createdAt: at)) {
          _showMessage('Sold ${outcome.soldUnits} ${product.name} · '
              '${formatMoney(outcome.amount)}');
        }
      case StockEntryMode.count:
        await _saveCount(product, entry, at: at, dayProduct: dayProduct);
    }
  }

  /// Records a count: the gap to the expected stock as a sale (or as
  /// lost), then the count itself, packages included. For an earlier day
  /// ([at], [dayProduct]) the expected stock is that day's, the sale is
  /// dated that day, and today's stock moves by the difference (its sealed
  /// counts are not set: the count was not of today's shelf).
  Future<void> _saveCount(Product product, StockEntry entry,
      {DateTime? at, Product? dayProduct}) async {
    final q = entry.quantity;
    final notifier = ref.read(productNotifierProvider.notifier);
    if (!await _ensureUnlocked()) return;
    final basis = dayProduct ?? product;
    final outcome =
        StockSheetSales.count(basis, packages: q.packages, singles: q.singles);
    final selling = entry.asSale && outcome.sold;
    // The count points at its sale, so both are edited or undone as one.
    final saleId = const Uuid().v4();
    if (selling &&
        !await _sell(product, outcome.lines, id: saleId, createdAt: at)) {
      return;
    }
    final packages = sheetPackages(product);
    final saved = await notifier.recordProductVariance(
      product.id,
      countedStock: q.units,
      reasonCode: stockSheetCountReason,
      referenceId: selling ? saleId : _reference(),
      note: outcome.sold && !selling
          ? 'Daily stock sheet: lost'
          : 'Daily stock sheet',
      countedPackages: at != null || packages.isEmpty
          ? null
          : {for (final pkg in packages) pkg.id: q.packages[pkg.id] ?? 0},
      expectedStock: dayProduct == null
          ? null
          : basis.stock - (selling ? outcome.soldUnits : 0),
      effectiveAt: at,
    );
    if (!saved) {
      _showMessage('Could not save the count for ${product.name}.');
    } else if (selling) {
      _showMessage('Sold ${outcome.soldUnits} ${product.name} · '
          '${formatMoney(outcome.amount)}');
    } else if (outcome.sold) {
      _showMessage('${product.name}: ${outcome.soldUnits} lost.');
    } else if (outcome.extra > 0) {
      _showMessage('${product.name}: found ${outcome.extra} more.');
    } else {
      _showMessage('${product.name}: counted ${q.units}.');
    }
  }

  /// Records [lines] of [product] as one cash sale, paid in full, dated
  /// [createdAt] (now by default).
  Future<bool> _sell(Product product, List<SaleItem> lines,
      {String? id, DateTime? createdAt}) async {
    if (lines.isEmpty) return true;
    if (!await _ensureCanSell()) return false;
    final ledger = SaleLedgerService(
      productRepository: ref.read(productRepositoryProvider),
      saleRepository: ref.read(saleRepositoryProvider),
    );
    try {
      await IdentityLabel.initialize();
      final total = lines.fold(0.0, (sum, l) => sum + l.subtotal);
      final now = DateTime.now();
      await ledger.commitSale(Sale(
        id: id ?? const Uuid().v4(),
        items: lines,
        total: total,
        paymentMethod: kPaymentCash,
        employeeId: IdentityLabel.current,
        amountPaid: total,
        createdAt: createdAt ?? now,
        // Written now, so every sync sends it even when dated earlier.
        updatedAt: now,
      ));
    } catch (e) {
      _showMessage(e is SaleLedgerException
          ? e.message
          : 'Could not record the sale for ${product.name}.');
      return false;
    }
    if (mounted) {
      ref.invalidate(productsProvider);
      ref.invalidate(salesProvider);
      ref.invalidate(inventoryMovementsProvider);
    }
    return true;
  }

  Future<bool> _addDelivery(Product product, PackageQuantity quantity,
      {DateTime? at}) async {
    if (!await _ensureUnlocked()) return false;
    final what = quantity.packages.isEmpty
        ? '${quantity.units}'
        : quantity.describe(product);
    final saved =
        await ref.read(productNotifierProvider.notifier).applyStockChanges(
      {product.id: quantity.units},
      syncReason: 'product_delivery_recorded',
      movementReason: stockSheetDeliveryReason,
      referenceId: _reference(),
      note: 'Delivery from daily stock sheet',
      sealedPackages: quantity.packages.isEmpty
          ? const {}
          : {product.id: quantity.packages},
      effectiveAt: at,
    );
    _showMessage(saved
        ? 'Added $what to ${product.name}.'
        : 'Could not record the delivery for ${product.name}.');
    return saved;
  }

  void _refreshData() {
    if (!mounted) return;
    ref.invalidate(productsProvider);
    ref.invalidate(salesProvider);
    ref.invalidate(inventoryMovementsProvider);
  }

  // Watched in [build], for today's entries.
  List<InventoryMovement>? _movements;
  List<Sale>? _sales;

  /// What was recorded for [product] on the picked day (counts, sales,
  /// deliveries).
  List<SheetEntry> _entriesFor(Product product) {
    final movements = _movements;
    final sales = _sales;
    if (movements == null || sales == null) return const [];
    return StockSheetHistory.of(
      product: product,
      movements: movements,
      sales: sales,
      day: _selectedDay ?? DateTime.now(),
    );
  }

  /// The picked day's entries of [product], each to edit or undo.
  Future<void> _openHistory(Product product, List<SheetEntry> entries) async {
    final day = _selectedDay;
    final picked = await showModalBottomSheet<(SheetEntry, bool)>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (_) => _HistorySheet(
        product: product,
        entries: entries,
        dayLabel: day == null ? 'Today' : _dayLabel(day),
      ),
    );
    if (picked == null || !mounted) return;
    final (entry, edit) = picked;
    if (edit) {
      await _editEntry(product, entry);
    } else {
      await _undoEntry(product, entry);
    }
  }

  Future<bool> _ensureCanChange(SheetEntry entry) async {
    if (entry.sale != null && !await _ensureCanChangeSales()) return false;
    if (!mounted) return false;
    if (entry.movement != null && !await _ensureUnlocked()) return false;
    return mounted;
  }

  /// Replaces [product]'s lines on [sale] with [newLines] (none: they
  /// are removed, and an empty receipt is deleted). Stock follows.
  Future<bool> _changeSale(
      Sale sale, Product product, List<SaleItem> newLines) async {
    final ledger = SaleLedgerService(
      productRepository: ref.read(productRepositoryProvider),
      saleRepository: ref.read(saleRepositoryProvider),
    );
    final items = StockSheetHistory.replaceLines(sale, product, newLines);
    try {
      if (items.isEmpty) {
        await ledger.deleteSale(sale);
      } else {
        await ledger.updateSaleItems(sale, items);
      }
    } catch (e) {
      _showMessage(e is SaleLedgerException
          ? e.message
          : 'Could not change the sale of ${product.name}.');
      return false;
    } finally {
      _refreshData();
    }
    return true;
  }

  /// Undoes [entry] after asking.
  Future<void> _undoEntry(Product product, SheetEntry entry) async {
    if (!await _ensureCanChange(entry) || !mounted) return;
    final after = StockSheetHistory.without(product, entry);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Undo?'),
        content: Text('${_HistorySheet.title(entry)}\n'
            'Stock ${product.stock} → ${after.stock}'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            key: const ValueKey('sheet-undo-confirm'),
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Undo'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    if (await _reverse(product, entry)) {
      _showMessage('${product.name}: undone.');
    }
  }

  /// Takes [entry] back: its receipt lines, then its stock change.
  Future<bool> _reverse(Product product, SheetEntry entry) async {
    final sale = entry.sale;
    if (sale != null && !await _changeSale(sale, product, const [])) {
      return false;
    }
    final movement = entry.movement;
    if (movement == null) return true;
    final isCount = entry.kind == SheetEntryKind.count;
    final saved =
        await ref.read(productNotifierProvider.notifier).recordStockCorrection(
              product.id,
              delta: isCount ? -movement.delta : -entry.units,
              reason: isCount ? stockSheetUndoCountReason : movement.reason,
              referenceId: '$sheetUndoPrefix${movement.id}',
              note: isCount ? 'Count undone' : 'Delivery undone',
              // An earlier day's entry is undone on that day.
              effectiveAt: _earlier(movement.sheetTime),
            );
    _refreshData();
    if (!saved) {
      _showMessage(isCount
          ? 'Could not undo the count of ${product.name}.'
          : 'Only ${product.stock} ${product.name} in stock: '
              'the delivery cannot be undone.');
    }
    return saved;
  }

  /// Opens [entry] in the dialog, against the product as it was before
  /// it, and records the change.
  Future<void> _editEntry(Product product, SheetEntry entry) async {
    if (!await _ensureCanChange(entry) || !mounted) return;
    final before = StockSheetHistory.without(product, entry);
    // An earlier day's entry is edited against that day's stock without it.
    final past = _earlier(entry.time);
    var shown = before;
    if (past != null) {
      final count = _countOn(product, past);
      if (count == null) {
        _showMessage('No record of ${product.name} on ${_dayLabel(past)}.');
        return;
      }
      shown = sheetDayShelf(product, count + before.stock - product.stock);
    }
    final (packages, singles) = StockSheetHistory.initialFor(shown, entry);
    final mode = switch (entry.kind) {
      SheetEntryKind.count => StockEntryMode.count,
      SheetEntryKind.sale => StockEntryMode.sold,
      SheetEntryKind.delivery => StockEntryMode.delivery,
    };
    final edited = await showStockEntryDialog(
      context,
      product: shown,
      mode: mode,
      editing: true,
      initialPackages: packages,
      initialSingles: singles,
      initialAsSale: !(entry.sale == null && entry.countChange < 0),
      dayLabel: past == null ? null : _dayLabel(past),
    );
    if (edited == null || !mounted) return;
    final q = edited.quantity;
    switch (entry.kind) {
      case SheetEntryKind.sale:
        final lines = StockSheetSales.sold(shown,
                packages: q.packages, singles: q.singles)
            .lines;
        if (await _changeSale(entry.sale!, product, lines)) {
          _showMessage('${product.name}: sale changed.');
        }
      case SheetEntryKind.delivery:
        final movement = entry.movement!;
        final delta = q.units - entry.units;
        if (delta == 0) return;
        final saved = await ref
            .read(productNotifierProvider.notifier)
            .recordStockCorrection(
              product.id,
              delta: delta,
              reason: movement.reason,
              referenceId: '$sheetEditPrefix${movement.id}',
              note: 'Delivery changed from ${entry.units} to ${q.units}',
              effectiveAt: _earlier(movement.sheetTime),
            );
        _refreshData();
        _showMessage(saved
            ? '${product.name}: delivery is now ${q.units}.'
            : 'Only ${product.stock} ${product.name} in stock: '
                'the delivery cannot go below ${entry.units - product.stock}.');
      case SheetEntryKind.count:
        // A count is redone: the old one undone, the new one recorded.
        if (!await _reverse(product, entry)) return;
        final fresh = await ref
            .read(productRepositoryProvider)
            .getProductById(product.id);
        if (fresh == null || !mounted) return;
        await _saveCount(fresh, edited,
            at: past, dayProduct: past == null ? null : shown);
    }
  }

  @override
  Widget build(BuildContext context) {
    final sheetAsync = ref.watch(stockSheetProvider);
    _movements = ref.watch(inventoryMovementsProvider).valueOrNull;
    _sales = ref.watch(salesProvider).valueOrNull;
    final dayCount = ref.watch(stockSheetDayCountProvider);

    return Scaffold(
      appBar: AppBar(
        title: const Text('Daily Stock Sheet',
            style: TextStyle(fontWeight: FontWeight.w600)),
        centerTitle: false,
        actions: [
          IconButton(
            key: const ValueKey('stock-sheet-day-receipt'),
            tooltip: "Today's receipt",
            icon: const Icon(Icons.receipt_long_outlined),
            onPressed: () => _openDayReceipt(DateTime.now()),
          ),
          IconButton(
            tooltip: 'How it works',
            icon: const Icon(Icons.help_outline),
            onPressed: () => showDialog<void>(
              context: context,
              builder: (_) => const _HowItWorksDialog(),
            ),
          ),
          PopupMenuButton<int>(
            tooltip: 'Days shown',
            initialValue: dayCount,
            onSelected: (value) =>
                ref.read(stockSheetDayCountProvider.notifier).state = value,
            itemBuilder: (context) => const [
              PopupMenuItem(value: 7, child: Text('Last 7 days')),
              PopupMenuItem(value: 14, child: Text('Last 14 days')),
              PopupMenuItem(value: 30, child: Text('Last 30 days')),
            ],
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: AppTokens.space2),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text('${dayCount}d'),
                  const Icon(Icons.arrow_drop_down),
                ],
              ),
            ),
          ),
        ],
      ),
      body: sheetAsync.when(
        data: _buildBody,
        loading: () => const Center(child: CircularProgressIndicator()),
        error: (error, _) => Center(child: Text('Error: $error')),
        skipLoadingOnReload: true,
        skipLoadingOnRefresh: true,
      ),
    );
  }

  StockSheet? _shelfInput;
  List<StockSheetRow> _shelf = const [];

  /// The sheet's rows with each product as the sheet counts it
  /// ([sheetShelf]: loose units that make whole packages are packages).
  List<StockSheetRow> _shelfRows(StockSheet sheet) {
    if (identical(sheet, _shelfInput)) return _shelf;
    _shelfInput = sheet;
    return _shelf = [
      for (final row in sheet.rows)
        if (sheetShelf(row.product) case final p
            when !identical(p, row.product))
          StockSheetRow(product: p, cells: row.cells)
        else
          row,
    ];
  }

  Widget _buildBody(StockSheet sheet) {
    _sheet = sheet;
    // A picked day that left the sheet (fewer days shown, or midnight
    // passed and it became today) falls back to today.
    final day = _selectedDay;
    if (day != null && (day == sheet.today || !sheet.days.contains(day))) {
      _selectedDay = null;
    }
    final rows = _shelfRows(sheet);
    StockSheetRow? selected;
    for (final row in rows) {
      if (row.product.id == _selectedProductId) selected = row;
    }

    if (sheet.rows.isEmpty) {
      return const _EmptyMessage(
        icon: Icons.inventory_2_outlined,
        message: 'No products yet. Add products to start counting stock.',
      );
    }

    final lines = _filter(rows);
    final low = _lowStock(sheet);
    final extras = context.appExtras;
    // With the keyboard open (searching) or on a short screen, the figures
    // line gives its room to the table.
    final keyboardOpen = MediaQuery.viewInsetsOf(context).bottom > 0;

    return LayoutBuilder(
      builder: (context, constraints) {
        final compact =
            keyboardOpen || constraints.maxHeight < _compactBelowHeight;
        return _buildColumn(sheet, lines, low, selected, extras, compact);
      },
    );
  }

  Widget _buildColumn(
    StockSheet sheet,
    List<_SheetLine> lines,
    List<Product> low,
    StockSheetRow? selected,
    AppThemeExtras extras,
    bool compact,
  ) {
    final searchText = _searchController.text.trim();
    final String noMatch;
    if (_lowOnly && searchText.isEmpty) {
      noMatch = 'No products are low or out of stock.';
    } else if (_lowOnly) {
      noMatch = 'No low or out of stock products match "$searchText".';
    } else {
      noMatch = 'No products match "$searchText".';
    }
    // The children are keyed: the search field must stay the same element
    // when the figures line disappears (the keyboard opening), or it loses
    // focus and the keyboard closes again at once.
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!compact)
          Padding(
            key: const ValueKey('stock-sheet-figures'),
            padding: const EdgeInsets.fromLTRB(
                AppTokens.space3, AppTokens.space2, AppTokens.space3, 0),
            child: Wrap(
              spacing: AppTokens.space4,
              runSpacing: AppTokens.space1,
              children: [
                _InlineStat(label: 'Sold today', value: sheet.soldToday),
                _InlineStat(
                    label: 'Delivered today', value: sheet.deliveredToday),
              ],
            ),
          ),
        Padding(
          key: const ValueKey('stock-sheet-search'),
          padding: const EdgeInsets.fromLTRB(AppTokens.space3, AppTokens.space2,
              AppTokens.space3, AppTokens.space2),
          child: Row(
            children: [
              Expanded(
                child: AppSearchField(
                  controller: _searchController,
                  hintText: 'Search products…',
                  onChanged: _onSearchChanged,
                ),
              ),
              if (low.isNotEmpty || _lowOnly) ...[
                const SizedBox(width: AppTokens.space2),
                FilterChip(
                  key: const ValueKey('stock-sheet-low-only'),
                  avatar: Icon(
                    Icons.warning_amber_rounded,
                    size: 18,
                    color: extras.warning,
                  ),
                  label: Text('Low or out ${low.length}'),
                  tooltip: 'Show only products that are low or out of stock',
                  selected: _lowOnly,
                  showCheckmark: false,
                  onSelected: (value) => setState(() => _lowOnly = value),
                ),
              ],
            ],
          ),
        ),
        Expanded(
          key: const ValueKey('stock-sheet-table'),
          child: lines.isEmpty
              ? Padding(
                  padding: const EdgeInsets.all(AppTokens.space3),
                  child: Text(
                    noMatch,
                    textAlign: TextAlign.center,
                    style: TextStyle(color: extras.muted),
                  ),
                )
              : _buildTable(sheet, lines),
        ),
        _ActionBar(
          key: const ValueKey('stock-sheet-delivery'),
          product: selected?.product,
          day: _selectedDay,
          dayStock: selected == null || _selectedDay == null
              ? null
              : _countOn(selected.product, _selectedDay!),
          entries: selected == null ? const [] : _entriesFor(selected.product),
          onEntry: (mode) => _openEntry(selected!.product, mode),
          onHistory: (entries) => _openHistory(selected!.product, entries),
          onClose: () => setState(() {
            _selectedProductId = null;
            _selectedDay = null;
          }),
        ),
      ],
    );
  }

  /// Frozen product names on the left, days scrolling sideways on the
  /// right; both columns are lazy lists with the same row heights, scrolled
  /// together (see [_syncScroll]), so only the visible rows are built.
  Widget _buildTable(StockSheet sheet, List<_SheetLine> lines) {
    final extras = context.appExtras;
    final nameWidth = MediaQuery.sizeOf(context).width >= 600 ? 240.0 : 130.0;
    final daysWidth = sheet.days.length * _cellWidth;

    Color? stripe(_SheetLine line) =>
        line.stripe.isEven ? extras.panelAlt : null;
    void select(String productId) => _pick(productId);
    double? extent(int index, Object? _) =>
        index < lines.length ? lines[index].height : null;

    return DecoratedBox(
      decoration: BoxDecoration(
        border: Border(
          top: BorderSide(color: extras.border, width: AppTokens.border),
        ),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SizedBox(
            width: nameWidth,
            child: Column(
              children: [
                SizedBox(
                  height: _headingHeight,
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                          horizontal: AppTokens.space3),
                      child: Text(
                        'Product',
                        style: TextStyle(
                          color: extras.muted,
                          fontWeight: FontWeight.w600,
                          fontSize: 13,
                        ),
                      ),
                    ),
                  ),
                ),
                Expanded(
                  child: ListView.builder(
                    controller: _namesScroll,
                    itemExtentBuilder: extent,
                    itemCount: lines.length,
                    itemBuilder: (context, i) {
                      final line = lines[i];
                      final product = line.row.product;
                      final pkg = line.package;
                      if (pkg != null) {
                        return _PackageNameCell(
                          package: pkg,
                          background: stripe(line),
                          onTap: () => select(product.id),
                        );
                      }
                      return _ProductNameCell(
                        product: product,
                        measure: _Measure.of(product),
                        background: stripe(line),
                        selected: product.id == _selectedProductId,
                        onTap: () => select(product.id),
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
          Container(width: AppTokens.border, color: extras.border),
          Expanded(
            child: LayoutBuilder(
              builder: (context, constraints) => SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                // Opens on today, at the right-hand end.
                reverse: true,
                child: SizedBox(
                  width: daysWidth > constraints.maxWidth
                      ? daysWidth
                      : constraints.maxWidth,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      SizedBox(
                        height: _headingHeight,
                        child: Row(
                          children: [
                            for (final day in sheet.days)
                              _DayHeading(
                                day: day,
                                today: sheet.today,
                                onTap: () => _openDayReceipt(day),
                              ),
                          ],
                        ),
                      ),
                      Expanded(
                        child: ListView.builder(
                          controller: _daysScroll,
                          itemExtentBuilder: extent,
                          itemCount: lines.length,
                          itemBuilder: (context, i) =>
                              _buildDays(sheet, lines[i]),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildDays(StockSheet sheet, _SheetLine line) {
    final extras = context.appExtras;
    final product = line.row.product;
    final selected = product.id == _selectedProductId;
    final measure = _Measure.of(product);
    void select() => _pick(product.id);
    // The first tap only picks the product and the day, so its bar
    // (Count, Sold, Delivery) decides what is recorded; tapping the picked
    // cell again opens its count.
    void count() => selected && _selectedDay == null
        ? _openEntry(product, StockEntryMode.count)
        : select();
    void countOn(DateTime day, StockSheetCell cell) {
      if (cell.count == null) return select();
      if (selected && _selectedDay == day) {
        _openEntry(product, StockEntryMode.count);
      } else {
        _pick(product.id, day);
      }
    }

    final last = sheet.days.length - 1;

    return Container(
      color: line.stripe.isEven ? extras.panelAlt : null,
      child: Row(
        children: [
          for (var d = 0; d < sheet.days.length; d++)
            if (!line.isProduct)
              d == last
                  ? _PackageTodayCell(
                      key: ValueKey('today|${product.id}|${line.package!.id}'),
                      value: line.now,
                      onTap: count,
                    )
                  : _BlankCell(onTap: select)
            else if (d == last)
              _TodayCell(
                key: ValueKey('today|${product.id}'),
                cell: line.row.cells.last,
                measure: measure,
                selected: selected,
                label: '${product.name}, today',
                onTap: count,
              )
            else
              _PastCell(
                key: ValueKey('day|${product.id}|$d'),
                cell: line.row.cells[d],
                measure: measure,
                selected: selected && _selectedDay == sheet.days[d],
                onTap: () => countOn(sheet.days[d], line.row.cells[d]),
              ),
        ],
      ),
    );
  }
}

/// "Sold today 9831" on the figures line.
class _InlineStat extends StatelessWidget {
  const _InlineStat({required this.label, required this.value});

  final String label;
  final int value;

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          label,
          style: TextStyle(fontSize: 13, color: context.appExtras.muted),
        ),
        const SizedBox(width: AppTokens.space1),
        Text(
          '$value',
          style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
        ),
      ],
    );
  }
}

/// What the columns, small figures and taps mean.
class _HowItWorksDialog extends StatelessWidget {
  const _HowItWorksDialog();

  @override
  Widget build(BuildContext context) {
    final extras = context.appExtras;
    Widget line(Widget leading, String text) => Padding(
          padding: const EdgeInsets.only(bottom: AppTokens.space2),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SizedBox(width: 36, child: Center(child: leading)),
              const SizedBox(width: AppTokens.space2),
              Expanded(child: Text(text)),
            ],
          ),
        );
    const small = TextStyle(fontSize: 13, fontWeight: FontWeight.w600);
    return AlertDialog(
      title: const Text('How the stock sheet works'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            line(
                Icon(Icons.touch_app_outlined, color: extras.muted),
                'Tap a product, then Count, Sold or Delivery. Tap an earlier '
                'day first to record it for that day: the days after it, '
                'today included, follow.'),
            line(Icon(Icons.fact_check_outlined, color: extras.muted),
                'Count what is on the shelf: the difference is sold.'),
            line(Icon(Icons.history, color: extras.muted),
                'Earlier days show the stock left at the end of each day.'),
            line(Text('+12', style: small.copyWith(color: extras.success)),
                'Delivered that day.'),
            line(Text('−8', style: small.copyWith(color: extras.muted)),
                'Sold that day.'),
            line(Icon(Icons.check, size: 16, color: extras.success),
                'Counted that day.'),
            line(Icon(Icons.receipt_long_outlined, color: extras.muted),
                "Tap a day's date for its receipt."),
            line(Icon(Icons.history, color: extras.muted),
                'Edit or undo what was recorded on the day picked.'),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('OK'),
        ),
      ],
    );
  }
}

/// A package ("Crate (24)") or the loose units ("Single") under its
/// product.
class _PackageNameCell extends StatelessWidget {
  const _PackageNameCell({
    required this.package,
    required this.background,
    required this.onTap,
  });

  final ProductPackage package;
  final Color? background;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final single = package.id == productPackageSingleItemId;
    return Material(
      color: background ?? Colors.transparent,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.only(
              left: AppTokens.space3 + 12, right: AppTokens.space2),
          child: Align(
            alignment: Alignment.centerLeft,
            child: Text(
              single
                  ? package.name
                  : '${package.name} (${package.unitsPerPackage})',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 12, color: context.appExtras.muted),
            ),
          ),
        ),
      ),
    );
  }
}

class _ProductNameCell extends StatelessWidget {
  const _ProductNameCell({
    required this.product,
    required this.measure,
    required this.background,
    required this.selected,
    required this.onTap,
  });

  final Product product;

  /// What its cells count in; its packages open under it when selected.
  final _Measure measure;
  final Color? background;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final extras = context.appExtras;
    final isOut = product.stock <= 0;
    final isLow = StockLevels.isLow(product.stock);
    final color = isOut
        ? extras.danger
        : isLow
            ? extras.warning
            : null;

    return Material(
      color: background ?? Colors.transparent,
      child: InkWell(
        onTap: onTap,
        child: Container(
          height: _rowHeight,
          padding: const EdgeInsets.symmetric(horizontal: AppTokens.space3),
          decoration: BoxDecoration(
            border: Border(
              left: BorderSide(
                color: selected
                    ? Theme.of(context).colorScheme.primary
                    : Colors.transparent,
                width: 3,
              ),
            ),
          ),
          child: Row(
            children: [
              if (isOut || isLow) ...[
                Icon(
                  isOut ? Icons.error_outline : Icons.warning_amber_rounded,
                  size: 14,
                  color: color,
                ),
                const SizedBox(width: 4),
              ],
              Expanded(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      product.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 14,
                        color: color,
                        fontWeight: selected ? FontWeight.w600 : null,
                      ),
                    ),
                    // Picked, its package lines say it under it.
                    if (measure.package case final pkg? when !selected)
                      Text(
                        '${pkg.name} (${pkg.unitsPerPackage})',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 11, color: extras.muted),
                      ),
                  ],
                ),
              ),
              if (measure.package != null)
                Icon(
                  selected ? Icons.expand_less : Icons.expand_more,
                  size: 16,
                  color: extras.muted,
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _DayHeading extends StatelessWidget {
  const _DayHeading({
    required this.day,
    required this.today,
    required this.onTap,
  });

  final DateTime day;
  final DateTime today;

  /// Opens the day's receipt.
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final isToday = day == today;
    final extras = context.appExtras;
    final primary = Theme.of(context).colorScheme.primary;
    return SizedBox(
      width: _cellWidth,
      child: InkWell(
        key: ValueKey('stock-sheet-day-${day.month}-${day.day}'),
        onTap: onTap,
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Text(
              isToday ? 'Today' : DateFormat('EEE').format(day),
              style: TextStyle(
                color: isToday ? primary : extras.muted,
                fontWeight: FontWeight.w600,
                fontSize: 13,
              ),
            ),
            Text(
              DateFormat('MMM d').format(day),
              style: TextStyle(color: isToday ? primary : null, fontSize: 12),
            ),
          ],
        ),
      ),
    );
  }
}

/// The small line under a cell's count: counted (✓), delivered (+) and
/// sold (−) that day, shortened so it never runs past the cell.
class _CellFigures extends StatelessWidget {
  const _CellFigures({required this.cell, required this.measure});

  final StockSheetCell cell;
  final _Measure measure;

  @override
  Widget build(BuildContext context) {
    final extras = context.appExtras;
    if (!cell.counted && cell.delivered <= 0 && cell.sold <= 0) {
      return const SizedBox(height: 14);
    }
    return SizedBox(
      height: 14,
      child: FittedBox(
        fit: BoxFit.scaleDown,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (cell.counted)
              Icon(Icons.check, size: 11, color: extras.success),
            if (cell.delivered > 0)
              Padding(
                padding: const EdgeInsets.only(left: 2),
                child: Text(
                  '+${measure.flow(cell.delivered)}',
                  style: TextStyle(color: extras.success, fontSize: 11),
                ),
              ),
            if (cell.sold > 0)
              Padding(
                padding: const EdgeInsets.only(left: 3),
                child: Text(
                  '−${measure.flow(cell.sold)}',
                  style: TextStyle(color: extras.muted, fontSize: 11),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _PastCell extends StatelessWidget {
  const _PastCell({
    super.key,
    required this.cell,
    required this.measure,
    required this.selected,
    required this.onTap,
  });

  final StockSheetCell cell;
  final _Measure measure;

  /// The day picked for the selected product.
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final extras = context.appExtras;
    final count = cell.count;
    final primary = Theme.of(context).colorScheme.primary;
    return SizedBox(
      width: _cellWidth,
      height: _rowHeight,
      child: InkWell(
        onTap: onTap,
        child: Container(
          decoration: selected
              ? BoxDecoration(
                  border:
                      Border.all(color: primary, width: AppTokens.borderStrong),
                  borderRadius: BorderRadius.circular(AppTokens.radiusS),
                )
              : null,
          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 5),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              FittedBox(
                fit: BoxFit.scaleDown,
                child: Tooltip(
                  message:
                      count == null ? 'No record' : measure.describe(count),
                  child: Text(
                    count == null ? '–' : measure.count(count),
                    maxLines: 1,
                    style: TextStyle(
                      color: count == null ? extras.muted : null,
                      fontSize: 14,
                    ),
                  ),
                ),
              ),
              _CellFigures(cell: cell, measure: measure),
            ],
          ),
        ),
      ),
    );
  }
}

/// An earlier day of a package line: packages are only known today.
class _BlankCell extends StatelessWidget {
  const _BlankCell({required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: _cellWidth,
      height: _subRowHeight,
      child: InkWell(onTap: onTap),
    );
  }
}

/// Today's stock of a product: tap to count, sell or add stock.
class _TodayCell extends StatelessWidget {
  const _TodayCell({
    super.key,
    required this.cell,
    required this.measure,
    required this.selected,
    required this.label,
    required this.onTap,
  });

  final StockSheetCell cell;
  final _Measure measure;
  final bool selected;
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final primary = Theme.of(context).colorScheme.primary;
    final count = cell.count;
    return SizedBox(
      width: _cellWidth,
      height: _rowHeight,
      child: Padding(
        padding: const EdgeInsets.all(3),
        child: Semantics(
          button: true,
          label: label,
          child: Material(
            color: primary.withValues(alpha: 0.08),
            shape: RoundedRectangleBorder(
              side: BorderSide(
                color: selected ? primary : Colors.transparent,
                width: AppTokens.borderStrong,
              ),
              borderRadius: BorderRadius.circular(AppTokens.radiusS),
            ),
            child: InkWell(
              onTap: onTap,
              borderRadius: BorderRadius.circular(AppTokens.radiusS),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 3),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text(
                        count == null ? '–' : measure.count(count),
                        maxLines: 1,
                        style: const TextStyle(
                            fontSize: 14, fontWeight: FontWeight.w600),
                      ),
                    ),
                    _CellFigures(cell: cell, measure: measure),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Today's whole packages (or loose units) of one package line.
class _PackageTodayCell extends StatelessWidget {
  const _PackageTodayCell({
    super.key,
    required this.value,
    required this.onTap,
  });

  final int value;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: _cellWidth,
      height: _subRowHeight,
      child: InkWell(
        onTap: onTap,
        child: Center(
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(
              _cellNumber(value),
              maxLines: 1,
              style: TextStyle(
                fontSize: 13,
                color: value > 0 ? null : context.appExtras.muted,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// The selected product's actions: count, sold, delivery, and the picked
/// day's entries to edit or undo.
class _ActionBar extends StatelessWidget {
  const _ActionBar({
    super.key,
    required this.product,
    this.day,
    this.dayStock,
    required this.entries,
    required this.onEntry,
    required this.onHistory,
    required this.onClose,
  });

  final Product? product;

  /// The earlier day picked, and [product]'s stock at its end; null for
  /// today.
  final DateTime? day;
  final int? dayStock;

  /// What was recorded on the picked day for [product].
  final List<SheetEntry> entries;
  final void Function(StockEntryMode mode) onEntry;
  final void Function(List<SheetEntry> entries) onHistory;

  /// Puts the product down (the bar goes back to its hint).
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final extras = context.appExtras;
    final product = this.product;
    final border = BoxDecoration(
      border: Border(
        top: BorderSide(color: extras.border, width: AppTokens.border),
      ),
    );

    if (product == null) {
      // Nothing picked: one quiet line instead of disabled buttons.
      return Material(
        color: extras.panel,
        child: SafeArea(
          top: false,
          child: Container(
            decoration: border,
            padding: const EdgeInsets.symmetric(
                horizontal: AppTokens.space3, vertical: AppTokens.space2),
            child: Row(
              children: [
                Icon(Icons.touch_app_outlined, size: 18, color: extras.muted),
                const SizedBox(width: AppTokens.space2),
                Expanded(
                  child: Text(
                    'Tap a product to count, sell or add stock',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 13, color: extras.muted),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }

    const compact = EdgeInsets.symmetric(horizontal: AppTokens.space2);
    return Material(
      color: extras.panel,
      child: SafeArea(
        top: false,
        child: Container(
          decoration: border,
          padding: const EdgeInsets.fromLTRB(AppTokens.space1, AppTokens.space1,
              AppTokens.space2, AppTokens.space2),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  IconButton(
                    tooltip: 'Close',
                    icon: const Icon(Icons.close),
                    onPressed: onClose,
                  ),
                  Expanded(
                    child: Text(
                      product.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                          fontSize: 14, fontWeight: FontWeight.w600),
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.symmetric(
                        horizontal: AppTokens.space2),
                    child: day == null
                        ? Text(
                            _Measure.of(product).short(product.stock),
                            key: const ValueKey('stock-sheet-bar-stock'),
                            style: TextStyle(color: extras.muted),
                          )
                        : Text(
                            '${DateFormat('MMM d').format(day!)}: '
                            '${_Measure.of(product).short(dayStock ?? 0)}',
                            key: const ValueKey('stock-sheet-bar-stock'),
                            style: TextStyle(
                              color: Theme.of(context).colorScheme.primary,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                  ),
                  if (entries.isNotEmpty)
                    OutlinedButton.icon(
                      key: const ValueKey('stock-sheet-history'),
                      onPressed: () => onHistory(entries),
                      icon: const Icon(Icons.history, size: 16),
                      label: Text(day == null
                          ? 'Today ${entries.length}'
                          : '${entries.length}'),
                    ),
                ],
              ),
              Padding(
                padding: const EdgeInsets.only(left: AppTokens.space2),
                child: Row(
                  children: [
                    Expanded(
                      child: OutlinedButton.icon(
                        key: const ValueKey('stock-sheet-count'),
                        style: OutlinedButton.styleFrom(padding: compact),
                        onPressed: () => onEntry(StockEntryMode.count),
                        icon: const Icon(Icons.fact_check_outlined, size: 18),
                        label: oneLine('Count'),
                      ),
                    ),
                    const SizedBox(width: AppTokens.space2),
                    Expanded(
                      child: FilledButton.icon(
                        key: const ValueKey('stock-sheet-sell'),
                        style: FilledButton.styleFrom(padding: compact),
                        onPressed: () => onEntry(StockEntryMode.sold),
                        icon:
                            const Icon(Icons.point_of_sale_outlined, size: 18),
                        label: oneLine('Sold'),
                      ),
                    ),
                    const SizedBox(width: AppTokens.space2),
                    Expanded(
                      child: OutlinedButton.icon(
                        key: const ValueKey('stock-sheet-add-delivery'),
                        style: OutlinedButton.styleFrom(padding: compact),
                        onPressed: () => onEntry(StockEntryMode.delivery),
                        icon:
                            const Icon(Icons.local_shipping_outlined, size: 18),
                        label: oneLine('Delivery'),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// One day's entries of one product, newest first: tap one to edit it, or
/// undo it. Pops `(entry, edit)`.
class _HistorySheet extends StatelessWidget {
  const _HistorySheet({
    required this.product,
    required this.entries,
    required this.dayLabel,
  });

  final Product product;
  final List<SheetEntry> entries;

  /// "Today", or the earlier day's "Sat, Dec 19".
  final String dayLabel;

  /// "Counted 150", "Sold 2 case, 6 single", "Delivery +24".
  static String title(SheetEntry entry) => switch (entry.kind) {
        SheetEntryKind.count => 'Counted ${entry.units}',
        SheetEntryKind.sale => 'Sold ${_describe(entry.lines)}',
        SheetEntryKind.delivery => 'Delivery +${entry.units}',
      };

  static String _describe(List<SaleItem> lines) => lines
      .map((l) => l.packageName == null || l.packageName!.isEmpty
          ? '${l.quantity}'
          : '${l.quantity} ${l.packageName!.toLowerCase()}')
      .join(', ');

  static String _detail(SheetEntry entry) {
    final parts = <String>[
      if (entry.lines.isNotEmpty && entry.kind == SheetEntryKind.count)
        'sold ${entry.soldUnits}',
      if (entry.lines.isNotEmpty) formatMoney(entry.amount),
      if (entry.kind == SheetEntryKind.count && entry.lines.isEmpty)
        entry.countChange < 0
            ? 'lost ${-entry.countChange}'
            : entry.countChange > 0
                ? 'found ${entry.countChange}'
                : 'matched',
      DateFormat('HH:mm').format(entry.time),
    ];
    return parts.join(' · ');
  }

  @override
  Widget build(BuildContext context) {
    final extras = context.appExtras;
    return SafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(context).height * 0.7,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(
                  AppTokens.space4, 0, AppTokens.space4, AppTokens.space2),
              child: Text(
                '${product.name} · $dayLabel',
                style:
                    const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
              ),
            ),
            Flexible(
              child: ListView.builder(
                shrinkWrap: true,
                itemCount: entries.length,
                itemBuilder: (context, i) {
                  final entry = entries[i];
                  return ListTile(
                    key: ValueKey('sheet-entry-$i'),
                    leading: Icon(
                      switch (entry.kind) {
                        SheetEntryKind.count => Icons.fact_check_outlined,
                        SheetEntryKind.sale => Icons.point_of_sale_outlined,
                        SheetEntryKind.delivery =>
                          Icons.local_shipping_outlined,
                      },
                      color: extras.muted,
                    ),
                    title: Text(title(entry),
                        maxLines: 1, overflow: TextOverflow.ellipsis),
                    subtitle: Text(_detail(entry),
                        maxLines: 1, overflow: TextOverflow.ellipsis),
                    onTap: () => Navigator.of(context).pop((entry, true)),
                    trailing: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        IconButton(
                          key: ValueKey('sheet-entry-edit-$i'),
                          tooltip: 'Edit',
                          icon: const Icon(Icons.edit_outlined),
                          onPressed: () =>
                              Navigator.of(context).pop((entry, true)),
                        ),
                        IconButton(
                          key: ValueKey('sheet-entry-undo-$i'),
                          tooltip: 'Undo',
                          icon: const Icon(Icons.undo),
                          onPressed: () =>
                              Navigator.of(context).pop((entry, false)),
                        ),
                      ],
                    ),
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _EmptyMessage extends StatelessWidget {
  const _EmptyMessage({required this.icon, required this.message});

  final IconData icon;
  final String message;

  @override
  Widget build(BuildContext context) {
    final extras = context.appExtras;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(AppTokens.space5),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 40, color: extras.muted),
            const SizedBox(height: AppTokens.space2),
            Text(
              message,
              textAlign: TextAlign.center,
              style: TextStyle(color: extras.muted),
            ),
          ],
        ),
      ),
    );
  }
}
