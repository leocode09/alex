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

const double _rowHeight = 48;
const double _headingHeight = 52;
const double _cellWidth = 68;

/// Same threshold as the Inventory page's low-stock alerts.
const int _lowStockThreshold = StockLevels.lowThreshold;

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
    setState(() => _query = value.trim().toLowerCase());
  }

  /// Rows whose product name, barcode, SKU or category matches the search.
  List<StockSheetRow> _filter(List<StockSheetRow> rows) {
    if (_query.isEmpty) return rows;
    bool has(String? value) =>
        value != null && value.toLowerCase().contains(_query);
    return rows.where((row) {
      final p = row.product;
      return has(p.name) || has(p.barcode) || has(p.sku) || has(p.category);
    }).toList();
  }

  /// One per product in today's column, so Enter can move down a row.
  final Map<String, FocusNode> _focusNodes = {};

  FocusNode _focusFor(String productId) =>
      _focusNodes.putIfAbsent(productId, FocusNode.new);

  @override
  void dispose() {
    _searchController.dispose();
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
    if (!await _ensureUnlocked()) return false;
    final previous = product.stock;
    final saved = await ref
        .read(productNotifierProvider.notifier)
        .recordProductVariance(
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

  Future<bool> _addDelivery(Product product, int quantity) async {
    if (!await _ensureUnlocked()) return false;
    final saved =
        await ref.read(productNotifierProvider.notifier).applyStockChanges(
      {product.id: quantity},
      syncReason: 'product_delivery_recorded',
      movementReason: stockSheetDeliveryReason,
      referenceId: 'stock_sheet_${DateTime.now().millisecondsSinceEpoch}',
      note: 'Delivery from daily stock sheet',
    );
    _showMessage(saved
        ? 'Added $quantity to ${product.name}.'
        : 'Could not record the delivery for ${product.name}.');
    return saved;
  }

  /// Corrects today's delivered quantity for [product] (currently
  /// [current]) by recording the difference as another delivery movement,
  /// so the change syncs like any other stock change.
  Future<void> _editDelivery(Product product, int current) async {
    if (!await _ensureUnlocked() || !mounted) return;
    final total = await showDialog<int>(
      context: context,
      builder: (_) => _EditDeliveryDialog(product: product, current: current),
    );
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
    final low = sheet.rows
        .map((row) => row.product)
        .where((product) => product.stock <= _lowStockThreshold)
        .toList();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          child: SingleChildScrollView(
            padding: const EdgeInsets.only(bottom: AppTokens.space3),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.all(AppTokens.space3),
                  child: Row(
                    children: [
                      _StatPanel(
                        icon: Icons.sell_outlined,
                        label: 'Sold today',
                        value: '${sheet.soldToday}',
                      ),
                      const SizedBox(width: AppTokens.space2),
                      _StatPanel(
                        icon: Icons.local_shipping_outlined,
                        label: 'Delivered today',
                        value: '${sheet.deliveredToday}',
                      ),
                      const SizedBox(width: AppTokens.space2),
                      _StatPanel(
                        icon: Icons.warning_amber_rounded,
                        label: 'Low or out',
                        value: '${low.length}',
                        isWarning: low.isNotEmpty,
                      ),
                    ],
                  ),
                ),
                if (low.isNotEmpty) _LowStockNotice(products: low),
                Padding(
                  padding: const EdgeInsets.fromLTRB(AppTokens.space3, 0,
                      AppTokens.space3, AppTokens.space3),
                  child: AppSearchField(
                    controller: _searchController,
                    hintText: 'Search products…',
                    onChanged: _onSearchChanged,
                  ),
                ),
                if (rows.isEmpty)
                  Padding(
                    padding: const EdgeInsets.all(AppTokens.space3),
                    child: Text(
                      'No products match "${_searchController.text.trim()}".',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: context.appExtras.muted),
                    ),
                  )
                else
                  _buildTable(sheet, rows),
                Padding(
                  padding: const EdgeInsets.fromLTRB(
                      AppTokens.space3, AppTokens.space3, AppTokens.space3, 0),
                  child: Text(
                    'Type into Today to record a physical count. '
                    'Earlier days show end-of-day stock from sales, '
                    'deliveries and counts.',
                    style:
                        TextStyle(color: context.appExtras.muted, fontSize: 12),
                  ),
                ),
              ],
            ),
          ),
        ),
        _DeliveryBar(
          product: selected?.product,
          deliveredToday: selected?.cells.last.delivered ?? 0,
          onAdd: (quantity) => _addDelivery(selected!.product, quantity),
          onEdit: (current) => _editDelivery(selected!.product, current),
        ),
      ],
    );
  }

  Widget _buildTable(StockSheet sheet, List<StockSheetRow> rows) {
    final extras = context.appExtras;
    final nameWidth = MediaQuery.sizeOf(context).width >= 600 ? 240.0 : 130.0;

    Color? stripe(int index) => index.isEven ? extras.panelAlt : null;

    return DecoratedBox(
      decoration: BoxDecoration(
        border: Border.symmetric(
          horizontal: BorderSide(color: extras.border, width: AppTokens.border),
        ),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Product names stay put while the days scroll sideways.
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
                for (var i = 0; i < rows.length; i++)
                  _ProductNameCell(
                    product: rows[i].product,
                    background: stripe(i),
                    selected: rows[i].product.id == _selectedProductId,
                    onTap: () =>
                        setState(() => _selectedProductId = rows[i].product.id),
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
                child: ConstrainedBox(
                  constraints: BoxConstraints(minWidth: constraints.maxWidth),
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
                      for (var i = 0; i < rows.length; i++)
                        Container(
                          height: _rowHeight,
                          color: stripe(i),
                          child: Row(
                            children: [
                              for (var d = 0; d < sheet.days.length; d++)
                                d == sheet.days.length - 1
                                    ? _buildTodayCell(rows, i)
                                    : _PastCell(
                                        cell: rows[i].cells[d],
                                        onTap: () => setState(() =>
                                            _selectedProductId =
                                                rows[i].product.id),
                                      ),
                            ],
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
    final next =
        index + 1 < rows.length ? _focusFor(rows[index + 1].product.id) : null;

    return _TodayCell(
      key: ValueKey('today|${product.id}'),
      cell: row.cells.last,
      focusNode: focusNode,
      selected: product.id == _selectedProductId,
      hasNext: next != null,
      label: '${product.name}, today',
      onFocused: () {
        setState(() => _selectedProductId = product.id);
        if (!_unlocked) _unlockFor(product.id);
      },
      onCountChanged: (count) => _saveCount(product, count),
      // Counting goes down the column, so Enter moves to the next product.
      onSubmitted: () =>
          next == null ? focusNode.unfocus() : next.requestFocus(),
    );
  }
}

class _StatPanel extends StatelessWidget {
  const _StatPanel({
    required this.icon,
    required this.label,
    required this.value,
    this.isWarning = false,
  });

  final IconData icon;
  final String label;
  final String value;
  final bool isWarning;

  @override
  Widget build(BuildContext context) {
    final extras = context.appExtras;
    final color = isWarning ? extras.warning : null;
    return Expanded(
      child: Container(
        padding: const EdgeInsets.all(AppTokens.space2),
        decoration: BoxDecoration(
          color: extras.panel,
          border: Border.all(color: extras.border, width: AppTokens.border),
          borderRadius: BorderRadius.circular(AppTokens.radiusM),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(icon, size: 18, color: color ?? extras.muted),
            const SizedBox(height: AppTokens.space1),
            Text(
              value,
              style: TextStyle(
                fontSize: 18,
                fontWeight: FontWeight.w600,
                color: color,
              ),
            ),
            Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 12, color: extras.muted),
            ),
          ],
        ),
      ),
    );
  }
}

class _LowStockNotice extends StatelessWidget {
  const _LowStockNotice({required this.products});

  final List<Product> products;

  @override
  Widget build(BuildContext context) {
    final extras = context.appExtras;
    final out = products.where((product) => product.stock <= 0).toList();
    final lowOnly = products.where((product) => product.stock > 0).toList();
    final counts = [
      if (out.isNotEmpty) '${out.length} out of stock',
      if (lowOnly.isNotEmpty) '${lowOnly.length} low',
    ].join(', ');
    // Empty shelves first, since those are losing sales right now.
    final names =
        [...out, ...lowOnly].map((product) => product.name).join(', ');

    return Padding(
      padding: const EdgeInsets.fromLTRB(
          AppTokens.space3, 0, AppTokens.space3, AppTokens.space2),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.warning_amber_rounded, color: extras.warning, size: 18),
          const SizedBox(width: AppTokens.space1),
          Expanded(
            child: Text(
              '$counts: $names',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: extras.warning, fontSize: 13),
            ),
          ),
        ],
      ),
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
    final isLow = !isOut && product.stock <= _lowStockThreshold;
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

/// Small delivered (+) and sold (−) figures around a cell's count.
class _CellBadges extends StatelessWidget {
  const _CellBadges({required this.cell});

  final StockSheetCell cell;

  @override
  Widget build(BuildContext context) {
    final extras = context.appExtras;
    return IgnorePointer(
      child: Stack(
        children: [
          if (cell.delivered > 0)
            Positioned(
              right: 4,
              top: 2,
              child: Text(
                '+${cell.delivered}',
                style: TextStyle(color: extras.success, fontSize: 10),
              ),
            ),
          if (cell.sold > 0)
            Positioned(
              right: 4,
              bottom: 2,
              child: Text(
                '−${cell.sold}',
                style: TextStyle(color: extras.muted, fontSize: 10),
              ),
            ),
          if (cell.counted)
            Positioned(
              left: 4,
              top: 3,
              child: Icon(Icons.check, size: 10, color: extras.success),
            ),
        ],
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
    return SizedBox(
      width: _cellWidth,
      height: _rowHeight,
      child: InkWell(
        onTap: onTap,
        child: Stack(
          children: [
            Center(
              child: Text(
                cell.count?.toString() ?? '–',
                style: TextStyle(
                  color: cell.count == null ? extras.muted : null,
                  fontSize: 14,
                ),
              ),
            ),
            Positioned.fill(child: _CellBadges(cell: cell)),
          ],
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
          child: Stack(
            children: [
              Positioned.fill(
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
                    onChanged: (_) => _edited = true,
                    onSubmitted: (_) => widget.onSubmitted(),
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                        fontSize: 14, fontWeight: FontWeight.w600),
                    decoration: const InputDecoration(
                      hintText: '–',
                      filled: false,
                      border: InputBorder.none,
                      enabledBorder: InputBorder.none,
                      focusedBorder: InputBorder.none,
                      isDense: true,
                      contentPadding: EdgeInsets.fromLTRB(6, 12, 6, 8),
                    ),
                  ),
                ),
              ),
              Positioned.fill(child: _CellBadges(cell: widget.cell)),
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
    required this.product,
    required this.deliveredToday,
    required this.onAdd,
    required this.onEdit,
  });

  final Product? product;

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

    return Material(
      color: extras.panel,
      child: SafeArea(
        top: false,
        child: Container(
          decoration: BoxDecoration(
            border: Border(
              top: BorderSide(color: extras.border, width: AppTokens.border),
            ),
          ),
          padding: const EdgeInsets.all(AppTokens.space2),
          child: Row(
            children: [
              Icon(Icons.local_shipping_outlined, color: extras.muted),
              const SizedBox(width: AppTokens.space2),
              Expanded(
                child: Text(
                  product == null
                      ? 'Tap a product to record a delivery'
                      : 'Delivery for ${product.name}',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13,
                    color: product == null ? extras.muted : null,
                  ),
                ),
              ),
              const SizedBox(width: AppTokens.space2),
              SizedBox(
                width: 76,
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
              if (product != null && widget.deliveredToday > 0) ...[
                const SizedBox(width: AppTokens.space1),
                OutlinedButton.icon(
                  onPressed: _saving
                      ? null
                      : () => widget.onEdit(widget.deliveredToday),
                  icon: const Icon(Icons.edit_outlined, size: 16),
                  label: Text('+${widget.deliveredToday}'),
                ),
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
