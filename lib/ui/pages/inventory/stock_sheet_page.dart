import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';

import '../../../helpers/license_gate.dart';
import '../../../models/license_policy.dart';
import '../../../helpers/pin_protection.dart';
import '../../../models/product.dart';
import '../../../providers/product_provider.dart';
import '../../../providers/stock_sheet_provider.dart';
import '../../../services/pin_service.dart';
import '../../../services/stock_sheet.dart';
import '../../design_system/app_theme_extensions.dart';
import '../../design_system/app_tokens.dart';
import '../../design_system/widgets/app_search_field.dart';
import 'widgets/package_quantity.dart';

const double _rowHeight = 52;
const double _headingHeight = 52;
const double _cellWidth = 72;

/// Counts this large are shortened in the day cells ("11.1M", "240K").
const int _shortenFrom = 100000;
final NumberFormat _compact = NumberFormat.compact();

/// A count as it fits a day cell.
String _cellNumber(int value) =>
    value.abs() < _shortenFrom ? '$value' : _compact.format(value);

/// Below this body height the header collapses to just the search field.
const double _compactBelowHeight = 480;

/// Daily stock sheet (ported from Leonidas): one row per product, one column
/// per day. Past days are read from the movement log; today's column can be
/// typed into to record a physical count, and the bar at the bottom records
/// deliveries for the selected product.
class StockSheetPage extends ConsumerStatefulWidget {
  const StockSheetPage({super.key});

  @override
  ConsumerState<StockSheetPage> createState() => _StockSheetPageState();
}

class _StockSheetPageState extends ConsumerState<StockSheetPage> {
  String? _selectedProductId;

  /// Set once the PIN has been entered (or isn't needed) on this visit.
  bool _unlocked = false;

  final TextEditingController _searchController = TextEditingController();
  String _query = '';

  // AppSearchField debounces typing itself.
  void _onSearchChanged(String value) {
    setState(() => _query = value.trim());
  }

  /// Show only products that are low or out of stock.
  bool _lowOnly = false;

  // Memoised on (rows, query, low only) so a selection tap doesn't refilter.
  List<StockSheetRow>? _filterInput;
  String? _filterQuery;
  bool? _filterLowOnly;
  List<StockSheetRow> _filtered = const [];

  /// Rows whose product matches the search ([productMatchesQuery]: name,
  /// barcode, SKU or category) and, with [_lowOnly], needs reordering.
  List<StockSheetRow> _filter(List<StockSheetRow> rows) {
    if (identical(rows, _filterInput) &&
        _query == _filterQuery &&
        _lowOnly == _filterLowOnly) {
      return _filtered;
    }
    _filterInput = rows;
    _filterQuery = _query;
    _filterLowOnly = _lowOnly;
    return _filtered = _query.isEmpty && !_lowOnly
        ? rows
        : [
            for (final row in rows)
              if ((_query.isEmpty ||
                      productMatchesQuery(row.product, _query)) &&
                  (!_lowOnly || StockLevels.needsReorder(row.product.stock)))
                row,
          ];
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

  /// One per product in today's column, so Enter can move down a row.
  final Map<String, FocusNode> _focusNodes = {};

  FocusNode _focusFor(String productId) =>
      _focusNodes.putIfAbsent(productId, FocusNode.new);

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

  /// Moves focus to today's cell of row [index], scrolling it into view
  /// first when it is not built yet (rows are built lazily).
  void _focusRow(List<StockSheetRow> rows, int index) {
    final node = _focusFor(rows[index].product.id);
    if (node.context != null) {
      node.requestFocus();
      return;
    }
    if (_daysScroll.hasClients) {
      final position = _daysScroll.position;
      final top = index * _rowHeight;
      final target = (top - position.viewportDimension + _rowHeight * 2)
          .clamp(0.0, position.maxScrollExtent);
      _daysScroll.jumpTo(target);
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) node.requestFocus();
    });
  }

  @override
  void dispose() {
    _searchController.dispose();
    _namesScroll.dispose();
    _daysScroll.dispose();
    for (final node in _focusNodes.values) {
      node.dispose();
    }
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

  /// Called when a today cell gains focus while still locked.
  Future<void> _unlockFor(String productId) async {
    _focusFor(productId).unfocus();
    if (await _ensureUnlocked() && mounted) {
      _focusFor(productId).requestFocus();
    }
  }

  void _showMessage(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  Future<bool> _saveCount(Product product, int count) async {
    // Read before any await: a cell that leaves the tree mid-edit (lazy
    // rows, or the page closing) still saves its count.
    final notifier = ref.read(productNotifierProvider.notifier);
    if (!_unlocked && !await _ensureUnlocked()) return false;
    final previous = product.stock;
    final saved = await notifier.recordProductVariance(
      product.id,
      countedStock: count,
      reasonCode: stockSheetCountReason,
      referenceId: 'stock_sheet_${DateTime.now().millisecondsSinceEpoch}',
      note: 'Daily stock sheet',
    );
    if (!saved) {
      _showMessage('Could not save the count for ${product.name}.');
    } else if (count != previous) {
      final delta = count - previous;
      _showMessage(
        '${product.name}: counted $count '
        '(${delta > 0 ? '+' : ''}$delta from expected $previous).',
      );
    }
    return saved;
  }

  Future<bool> _addDelivery(Product product, PackageQuantity quantity) async {
    if (!await _ensureUnlocked()) return false;
    final what = quantity.packages.isEmpty
        ? '${quantity.units}'
        : quantity.describe(product);
    final saved =
        await ref.read(productNotifierProvider.notifier).applyStockChanges(
      {product.id: quantity.units},
      syncReason: 'product_delivery_recorded',
      movementReason: stockSheetDeliveryReason,
      referenceId: 'stock_sheet_${DateTime.now().millisecondsSinceEpoch}',
      note: 'Delivery from daily stock sheet',
      sealedPackages: quantity.packages.isEmpty
          ? const {}
          : {product.id: quantity.packages},
    );
    _showMessage(saved
        ? 'Added $what to ${product.name}.'
        : 'Could not record the delivery for ${product.name}.');
    return saved;
  }

  /// A delivery of [product] typed in its packages and single units.
  Future<void> _addDeliveryInPackages(Product product) async {
    if (!await _ensureUnlocked() || !mounted) return;
    final quantity = await showPackageQuantityDialog(
      context,
      product: product,
      title: 'Delivery for ${product.name}',
      message: 'Type the packages and loose units received.',
      unitsLabel: 'Units delivered',
      totalText: (total) =>
          'Adds $total units. New stock: ${product.stock + total}',
      confirmLabel: 'Add',
    );
    if (quantity == null || !mounted) return;
    await _addDelivery(product, quantity);
  }

  /// Today's count of [product] typed in its packages and single units.
  Future<void> _countInPackages(Product product) async {
    if (!await _ensureUnlocked() || !mounted) return;
    final quantity = await showPackageQuantityDialog(
      context,
      product: product,
      title: 'Count ${product.name}',
      message: 'Expected stock: ${product.stock}. Type the packages and loose '
          'units you counted.',
      unitsLabel: 'Counted stock',
      totalText: (total) => 'Counted: $total units',
      confirmLabel: 'Save',
      allowZero: true,
    );
    if (quantity == null || !mounted) return;
    await _saveCount(product, quantity.units);
  }

  /// Corrects today's delivered quantity for [product] (currently
  /// [current]) by recording the difference as another delivery movement,
  /// so the change syncs like any other stock change.
  Future<void> _editDelivery(Product product, int current) async {
    if (!await _ensureUnlocked() || !mounted) return;
    final int? total;
    if (countablePackages(product).isEmpty) {
      total = await showDialog<int>(
        context: context,
        builder: (_) => _EditDeliveryDialog(product: product, current: current),
      );
    } else {
      final quantity = await showPackageQuantityDialog(
        context,
        product: product,
        title: 'Edit delivery',
        message: 'Delivered today: $current units. Type the whole of '
            "today's delivery; stock changes by the difference.",
        unitsLabel: 'Delivered today',
        totalText: (t) => 'Delivered today: $t units',
        confirmLabel: 'Save',
        allowZero: true,
      );
      total = quantity?.units;
    }
    if (total == null || total == current || !mounted) return;
    final delta = total - current;
    if (product.stock + delta < 0) {
      _showMessage('Only ${product.stock} ${product.name} left in stock, '
          "so today's delivery can't go below ${current - product.stock}.");
      return;
    }
    final saved =
        await ref.read(productNotifierProvider.notifier).applyStockChanges(
      {product.id: delta},
      syncReason: 'product_delivery_edited',
      movementReason: stockSheetDeliveryReason,
      referenceId: 'stock_sheet_${DateTime.now().millisecondsSinceEpoch}',
      note: 'Delivery corrected from $current to $total',
    );
    _showMessage(saved
        ? "${product.name}: today's delivery is now $total."
        : 'Could not change the delivery for ${product.name}.');
  }

  @override
  Widget build(BuildContext context) {
    final sheetAsync = ref.watch(stockSheetProvider);
    final dayCount = ref.watch(stockSheetDayCountProvider);

    return Scaffold(
      appBar: AppBar(
        title: const Text('Daily Stock Sheet',
            style: TextStyle(fontWeight: FontWeight.w600)),
        centerTitle: false,
        actions: [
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
              padding: const EdgeInsets.symmetric(horizontal: AppTokens.space3),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text('$dayCount days'),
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

  Widget _buildBody(StockSheet sheet) {
    StockSheetRow? selected;
    for (final row in sheet.rows) {
      if (row.product.id == _selectedProductId) selected = row;
    }

    if (sheet.rows.isEmpty) {
      return const _EmptyMessage(
        icon: Icons.inventory_2_outlined,
        message: 'No products yet. Add products to start counting stock.',
      );
    }

    final rows = _filter(sheet.rows);
    final low = _lowStock(sheet);
    final extras = context.appExtras;
    // With the keyboard open (typing a count or a delivery) or on a short
    // screen, the stats, low-stock notice and hint give their room to the
    // table so the row being edited stays visible.
    final keyboardOpen = MediaQuery.viewInsetsOf(context).bottom > 0;

    return LayoutBuilder(
      builder: (context, constraints) {
        final compact =
            keyboardOpen || constraints.maxHeight < _compactBelowHeight;
        return _buildColumn(sheet, rows, low, selected, extras, compact);
      },
    );
  }

  Widget _buildColumn(
    StockSheet sheet,
    List<StockSheetRow> rows,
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
          child: rows.isEmpty
              ? Padding(
                  padding: const EdgeInsets.all(AppTokens.space3),
                  child: Text(
                    noMatch,
                    textAlign: TextAlign.center,
                    style: TextStyle(color: extras.muted),
                  ),
                )
              : _buildTable(sheet, rows),
        ),
        _DeliveryBar(
          key: const ValueKey('stock-sheet-delivery'),
          product: selected?.product,
          deliveredToday: selected?.cells.last.delivered ?? 0,
          onAdd: (quantity) => _addDelivery(
            selected!.product,
            PackageQuantity(units: quantity, singles: quantity),
          ),
          onAddPackages: () => _addDeliveryInPackages(selected!.product),
          onCount: () => _countInPackages(selected!.product),
          onEdit: (current) => _editDelivery(selected!.product, current),
          onClose: () => setState(() => _selectedProductId = null),
        ),
      ],
    );
  }

  /// Frozen product names on the left, days scrolling sideways on the
  /// right; both columns are lazy lists with a fixed row height, scrolled
  /// together (see [_syncScroll]), so only the visible rows are built.
  Widget _buildTable(StockSheet sheet, List<StockSheetRow> rows) {
    final extras = context.appExtras;
    final nameWidth = MediaQuery.sizeOf(context).width >= 600 ? 240.0 : 130.0;
    final daysWidth = sheet.days.length * _cellWidth;

    Color? stripe(int index) => index.isEven ? extras.panelAlt : null;
    void select(String productId) =>
        setState(() => _selectedProductId = productId);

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
                    itemExtent: _rowHeight,
                    itemCount: rows.length,
                    itemBuilder: (context, i) {
                      final product = rows[i].product;
                      return _ProductNameCell(
                        product: product,
                        background: stripe(i),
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
                              _DayHeading(day: day, today: sheet.today),
                          ],
                        ),
                      ),
                      Expanded(
                        child: ListView.builder(
                          controller: _daysScroll,
                          itemExtent: _rowHeight,
                          itemCount: rows.length,
                          itemBuilder: (context, i) {
                            final row = rows[i];
                            return Container(
                              color: stripe(i),
                              child: Row(
                                children: [
                                  for (var d = 0; d < sheet.days.length; d++)
                                    d == sheet.days.length - 1
                                        ? _buildTodayCell(rows, i)
                                        : _PastCell(
                                            cell: row.cells[d],
                                            onTap: () => select(row.product.id),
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
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildTodayCell(List<StockSheetRow> rows, int index) {
    final row = rows[index];
    final product = row.product;
    final focusNode = _focusFor(product.id);
    final hasNext = index + 1 < rows.length;

    return _TodayCell(
      key: ValueKey('today|${product.id}'),
      cell: row.cells.last,
      focusNode: focusNode,
      selected: product.id == _selectedProductId,
      hasNext: hasNext,
      label: '${product.name}, today',
      onFocused: () {
        setState(() => _selectedProductId = product.id);
        if (!_unlocked) _unlockFor(product.id);
      },
      onCountChanged: (count) => _saveCount(product, count),
      // Counting goes down the column, so Enter moves to the next product.
      onSubmitted: () =>
          hasNext ? _focusRow(rows, index + 1) : focusNode.unfocus(),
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

/// What the columns and small figures mean (they used to be explained in
/// a line above the table).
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
            line(Icon(Icons.edit_outlined, color: extras.muted),
                'Type into the Today column to record what you counted.'),
            line(Icon(Icons.history, color: extras.muted),
                'Earlier days show the stock left at the end of each day.'),
            line(Text('+12', style: small.copyWith(color: extras.success)),
                'Delivered that day.'),
            line(Text('−8', style: small.copyWith(color: extras.muted)),
                'Sold that day.'),
            line(Icon(Icons.check, size: 16, color: extras.success),
                'Counted that day.'),
            line(Icon(Icons.local_shipping_outlined, color: extras.muted),
                'Tap a product to record a delivery for it.'),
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

class _ProductNameCell extends StatelessWidget {
  const _ProductNameCell({
    required this.product,
    required this.background,
    required this.selected,
    required this.onTap,
  });

  final Product product;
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
                child: Text(
                  product.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 14,
                    color: color,
                    fontWeight: selected ? FontWeight.w600 : null,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _DayHeading extends StatelessWidget {
  const _DayHeading({required this.day, required this.today});

  final DateTime day;
  final DateTime today;

  @override
  Widget build(BuildContext context) {
    final isToday = day == today;
    final extras = context.appExtras;
    final primary = Theme.of(context).colorScheme.primary;
    return SizedBox(
      width: _cellWidth,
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
    );
  }
}

/// The small line under a cell's count: counted (✓), delivered (+) and
/// sold (−) that day, shortened so it never runs past the cell.
class _CellFigures extends StatelessWidget {
  const _CellFigures({required this.cell});

  final StockSheetCell cell;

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
                  '+${_cellNumber(cell.delivered)}',
                  style: TextStyle(color: extras.success, fontSize: 11),
                ),
              ),
            if (cell.sold > 0)
              Padding(
                padding: const EdgeInsets.only(left: 3),
                child: Text(
                  '−${_cellNumber(cell.sold)}',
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
  const _PastCell({required this.cell, required this.onTap});

  final StockSheetCell cell;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final extras = context.appExtras;
    final count = cell.count;
    return SizedBox(
      width: _cellWidth,
      height: _rowHeight,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 5),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              FittedBox(
                fit: BoxFit.scaleDown,
                child: Tooltip(
                  message: count == null ? 'No record' : '$count',
                  child: Text(
                    count == null ? '–' : _cellNumber(count),
                    maxLines: 1,
                    style: TextStyle(
                      color: count == null ? extras.muted : null,
                      fontSize: 14,
                    ),
                  ),
                ),
              ),
              _CellFigures(cell: cell),
            ],
          ),
        ),
      ),
    );
  }
}

/// Today's editable count. Saves when editing finishes, not per keystroke.
class _TodayCell extends StatefulWidget {
  const _TodayCell({
    super.key,
    required this.cell,
    required this.focusNode,
    required this.selected,
    required this.hasNext,
    required this.label,
    required this.onFocused,
    required this.onCountChanged,
    required this.onSubmitted,
  });

  final StockSheetCell cell;
  final FocusNode focusNode;
  final bool selected;
  final bool hasNext;
  final String label;
  final VoidCallback onFocused;

  /// Completes with whether the count was saved.
  final Future<bool> Function(int count) onCountChanged;
  final VoidCallback onSubmitted;

  @override
  State<_TodayCell> createState() => _TodayCellState();
}

class _TodayCellState extends State<_TodayCell> {
  late final TextEditingController _controller;

  /// True once the person has typed, so tabbing through doesn't log counts.
  bool _edited = false;

  String get _countText => widget.cell.count?.toString() ?? '';

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: _countText);
    widget.focusNode.addListener(_onFocusChange);
  }

  @override
  void didUpdateWidget(_TodayCell oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.focusNode != widget.focusNode) {
      oldWidget.focusNode.removeListener(_onFocusChange);
      widget.focusNode.addListener(_onFocusChange);
    }
    // Show new values (sales, sync), but never over what someone is typing.
    if (!widget.focusNode.hasFocus &&
        widget.cell.count != oldWidget.cell.count) {
      _controller.text = _countText;
    }
  }

  void _onFocusChange() {
    if (widget.focusNode.hasFocus) {
      _controller.selection =
          TextSelection(baseOffset: 0, extentOffset: _controller.text.length);
      widget.onFocused();
    } else {
      _commit();
    }
  }

  Future<void> _commit() async {
    if (!_edited) return;
    _edited = false;
    final value = int.tryParse(_controller.text);
    if (value == null) {
      // An empty box keeps the old number instead of wiping the count.
      _controller.text = _countText;
      return;
    }
    final saved = await widget.onCountChanged(value);
    // A number that didn't save must not stay on screen looking as if it did.
    if (!saved && mounted && !widget.focusNode.hasFocus) {
      _controller.text = _countText;
    }
  }

  @override
  void dispose() {
    widget.focusNode.removeListener(_onFocusChange);
    // Rows are built lazily: a cell scrolled away mid-edit still saves.
    if (_edited) {
      final value = int.tryParse(_controller.text);
      if (value != null) widget.onCountChanged(value);
    }
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final primary = Theme.of(context).colorScheme.primary;
    return SizedBox(
      width: _cellWidth,
      height: _rowHeight,
      child: Padding(
        padding: const EdgeInsets.all(3),
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: primary.withValues(alpha: 0.08),
            border: Border.all(
              color: widget.selected ? primary : Colors.transparent,
              width: AppTokens.borderStrong,
            ),
            borderRadius: BorderRadius.circular(AppTokens.radiusS),
          ),
          child: Column(
            children: [
              Expanded(
                child: Semantics(
                  label: widget.label,
                  child: TextField(
                    controller: _controller,
                    focusNode: widget.focusNode,
                    keyboardType: TextInputType.number,
                    inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                    textInputAction: widget.hasNext
                        ? TextInputAction.next
                        : TextInputAction.done,
                    // The sheet decides where focus goes next (down a row),
                    // not the default traversal order.
                    onEditingComplete: () {},
                    // Rebuilds so a long count shrinks as it is typed.
                    onChanged: (_) => setState(() => _edited = true),
                    onSubmitted: (_) => widget.onSubmitted(),
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      // Long counts shrink to stay inside the cell.
                      fontSize: _controller.text.length > 6 ? 11 : 14,
                      fontWeight: FontWeight.w600,
                    ),
                    decoration: const InputDecoration(
                      hintText: '–',
                      filled: false,
                      border: InputBorder.none,
                      enabledBorder: InputBorder.none,
                      focusedBorder: InputBorder.none,
                      isDense: true,
                      contentPadding: EdgeInsets.fromLTRB(2, 7, 2, 0),
                    ),
                  ),
                ),
              ),
              _CellFigures(cell: widget.cell),
              const SizedBox(height: 2),
            ],
          ),
        ),
      ),
    );
  }
}

/// Records a delivery for the selected product, dated now.
class _DeliveryBar extends StatefulWidget {
  const _DeliveryBar({
    super.key,
    required this.product,
    required this.deliveredToday,
    required this.onAdd,
    required this.onEdit,
    required this.onClose,
    required this.onAddPackages,
    required this.onCount,
  });

  final Product? product;

  /// A product with packages: the delivery and the count are typed in a
  /// dialog with one box per package.
  final VoidCallback onAddPackages;
  final VoidCallback onCount;

  /// Puts the product down (the bar goes back to its hint).
  final VoidCallback onClose;

  /// Units delivered today for [product]; when positive it can be edited.
  final int deliveredToday;

  /// Opens the editor for today's delivered quantity.
  final Future<void> Function(int current) onEdit;

  /// Completes with whether the delivery was saved.
  final Future<bool> Function(int quantity) onAdd;

  @override
  State<_DeliveryBar> createState() => _DeliveryBarState();
}

class _DeliveryBarState extends State<_DeliveryBar> {
  final _controller = TextEditingController();
  bool _saving = false;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final quantity = int.tryParse(_controller.text);
    if (widget.product == null || quantity == null || quantity <= 0) return;
    setState(() => _saving = true);
    final saved = await widget.onAdd(quantity);
    if (!mounted) return;
    setState(() => _saving = false);
    // Keep the quantity on failure so it can be retried.
    if (saved) _controller.clear();
  }

  @override
  Widget build(BuildContext context) {
    final extras = context.appExtras;
    final product = widget.product;
    final enabled = product != null && !_saving;
    final border = BoxDecoration(
      border: Border(
        top: BorderSide(color: extras.border, width: AppTokens.border),
      ),
    );

    if (product == null) {
      // Nothing picked: one quiet line instead of a disabled form.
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
                Icon(Icons.local_shipping_outlined,
                    size: 18, color: extras.muted),
                const SizedBox(width: AppTokens.space2),
                Expanded(
                  child: Text(
                    'Tap a product to record a delivery',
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

    final editButton = widget.deliveredToday > 0
        ? OutlinedButton.icon(
            onPressed:
                _saving ? null : () => widget.onEdit(widget.deliveredToday),
            icon: const Icon(Icons.edit_outlined, size: 16),
            label: Text('+${widget.deliveredToday}'),
          )
        : null;

    if (countablePackages(product).isNotEmpty) {
      // Packages: name on top, then Count and Add delivery, each opening
      // a dialog with one box per package.
      return Material(
        color: extras.panel,
        child: SafeArea(
          top: false,
          child: Container(
            decoration: border,
            padding: const EdgeInsets.fromLTRB(AppTokens.space1,
                AppTokens.space1, AppTokens.space2, AppTokens.space2),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    IconButton(
                      tooltip: 'Close',
                      icon: const Icon(Icons.close),
                      onPressed: widget.onClose,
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
                    if (editButton != null) editButton,
                  ],
                ),
                Padding(
                  padding: const EdgeInsets.only(left: AppTokens.space2),
                  child: Row(
                    children: [
                      Expanded(
                        child: OutlinedButton.icon(
                          key: const ValueKey('stock-sheet-count'),
                          onPressed: widget.onCount,
                          icon: const Icon(Icons.fact_check_outlined, size: 18),
                          label: const Text('Count'),
                        ),
                      ),
                      const SizedBox(width: AppTokens.space2),
                      Expanded(
                        child: FilledButton.icon(
                          key: const ValueKey('stock-sheet-add-delivery'),
                          onPressed: widget.onAddPackages,
                          icon: const Icon(Icons.local_shipping_outlined,
                              size: 18),
                          label: const Text('Add delivery'),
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

    return Material(
      color: extras.panel,
      child: SafeArea(
        top: false,
        child: Container(
          decoration: border,
          padding: const EdgeInsets.fromLTRB(AppTokens.space1, AppTokens.space2,
              AppTokens.space2, AppTokens.space2),
          child: Row(
            children: [
              IconButton(
                tooltip: 'Close',
                icon: const Icon(Icons.close),
                onPressed: _saving ? null : widget.onClose,
              ),
              Expanded(
                child: Text(
                  'Delivery for ${product.name}',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 13),
                ),
              ),
              const SizedBox(width: AppTokens.space2),
              SizedBox(
                width: 72,
                child: TextField(
                  controller: _controller,
                  enabled: enabled,
                  keyboardType: TextInputType.number,
                  inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                  textAlign: TextAlign.center,
                  onSubmitted: (_) => _submit(),
                  decoration: const InputDecoration(
                    hintText: 'Qty',
                    isDense: true,
                  ),
                ),
              ),
              const SizedBox(width: AppTokens.space2),
              FilledButton(
                onPressed: enabled ? _submit : null,
                child: _saving
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Text('Add'),
              ),
              if (editButton != null) ...[
                const SizedBox(width: AppTokens.space1),
                editButton,
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _EditDeliveryDialog extends StatefulWidget {
  const _EditDeliveryDialog({required this.product, required this.current});

  final Product product;
  final int current;

  @override
  State<_EditDeliveryDialog> createState() => _EditDeliveryDialogState();
}

class _EditDeliveryDialogState extends State<_EditDeliveryDialog> {
  late final TextEditingController _controller =
      TextEditingController(text: '${widget.current}');

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _save() {
    final value = int.tryParse(_controller.text.trim());
    if (value == null || value < 0) return;
    Navigator.of(context).pop(value);
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Edit delivery'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Total ${widget.product.name} delivered today. '
            'Stock changes by the difference.',
            style: TextStyle(color: context.appExtras.muted, fontSize: 13),
          ),
          const SizedBox(height: AppTokens.space3),
          TextField(
            controller: _controller,
            autofocus: true,
            keyboardType: TextInputType.number,
            inputFormatters: [FilteringTextInputFormatter.digitsOnly],
            onSubmitted: (_) => _save(),
            decoration: const InputDecoration(
              labelText: 'Delivered today',
              border: OutlineInputBorder(),
            ),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(onPressed: _save, child: const Text('Save')),
      ],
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
