import 'package:flutter/material.dart';

import '../../../../models/product.dart';
import '../../../../services/stock_sheet_sales.dart';
import '../../../../utils/money_format.dart';
import '../../../design_system/app_theme_extensions.dart';
import '../../../design_system/app_tokens.dart';
import 'package_quantity.dart';

/// What a stock-sheet entry records.
enum StockEntryMode {
  /// The stock on the shelf now; the gap is sold (or lost).
  count,

  /// What was sold; the stock left follows.
  sold,

  /// What arrived.
  delivery,
}

/// An entry typed on the stock sheet.
@immutable
class StockEntry {
  const StockEntry({
    required this.mode,
    required this.quantity,
    this.asSale = true,
  });

  final StockEntryMode mode;
  final PackageQuantity quantity;

  /// A count below the expected stock: record the gap as a sale (true) or
  /// as stock lost (false).
  final bool asSale;
}

/// Asks for a count, a sale or a delivery of [product], typed in its
/// packages and single units, and shows what it means (sold, money,
/// profit, stock left) as it is typed. Null when cancelled.
Future<StockEntry?> showStockEntryDialog(
  BuildContext context, {
  required Product product,
  StockEntryMode mode = StockEntryMode.count,
}) {
  return showDialog<StockEntry>(
    context: context,
    builder: (_) => StockEntryDialog(product: product, initialMode: mode),
  );
}

class StockEntryDialog extends StatefulWidget {
  const StockEntryDialog({
    super.key,
    required this.product,
    this.initialMode = StockEntryMode.count,
  });

  final Product product;
  final StockEntryMode initialMode;

  @override
  State<StockEntryDialog> createState() => _StockEntryDialogState();
}

class _StockEntryDialogState extends State<StockEntryDialog> {
  late StockEntryMode _mode = widget.initialMode;
  bool _asSale = true;

  late final Map<StockEntryMode, PackageQuantityController> _boxes = {
    StockEntryMode.count: _countBoxes(),
    StockEntryMode.sold: PackageQuantityController(widget.product),
    StockEntryMode.delivery: PackageQuantityController(widget.product),
  };

  /// The count starts from the expected stock, each box selected, so
  /// typing replaces it and untouched boxes keep what is there.
  PackageQuantityController _countBoxes() {
    final product = widget.product;
    final c = PackageQuantityController(product);
    void fill(TextEditingController box, int value) {
      final text = '$value';
      box.value = TextEditingValue(
        text: text,
        selection: TextSelection(baseOffset: 0, extentOffset: text.length),
      );
    }

    for (final pkg in c.packages) {
      fill(c.boxFor(pkg), pkg.packageCount);
    }
    fill(c.singles, c.hasPackages ? product.looseStock : product.stock);
    return c;
  }

  PackageQuantityController get _current => _boxes[_mode]!;

  @override
  void dispose() {
    for (final c in _boxes.values) {
      c.dispose();
    }
    super.dispose();
  }

  SheetOutcome _outcome(PackageQuantity q) => switch (_mode) {
        StockEntryMode.count => StockSheetSales.count(widget.product,
            packages: q.packages, singles: q.singles),
        StockEntryMode.sold => StockSheetSales.sold(widget.product,
            packages: q.packages, singles: q.singles),
        StockEntryMode.delivery => SheetOutcome(
            lines: const [], stockAfter: widget.product.stock + q.units),
      };

  bool _canSave(PackageQuantity q, SheetOutcome outcome) => switch (_mode) {
        StockEntryMode.count => true,
        StockEntryMode.sold => q.units > 0 && outcome.stockAfter >= 0,
        StockEntryMode.delivery => q.units > 0,
      };

  void _save() {
    final q = _current.value;
    if (!_canSave(q, _outcome(q))) return;
    Navigator.of(context).pop(StockEntry(
      mode: _mode,
      quantity: q,
      asSale: _mode != StockEntryMode.count || _asSale,
    ));
  }

  @override
  Widget build(BuildContext context) {
    final product = widget.product;
    final extras = context.appExtras;
    final c = _current;
    final (unitsLabel, totalText) = switch (_mode) {
      StockEntryMode.count => ('Stock now', (int t) => 'Stock now: $t units'),
      StockEntryMode.sold => ('Units sold', (int t) => 'Sold: $t units'),
      StockEntryMode.delivery => (
          'Units delivered',
          (int t) => 'Delivered: $t units'
        ),
    };

    return AlertDialog(
      titlePadding: const EdgeInsets.fromLTRB(
          AppTokens.space4, AppTokens.space4, AppTokens.space4, 0),
      title: Row(
        children: [
          Expanded(
            child: Text(
              product.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          Text(
            'In stock ${product.stock}',
            style: TextStyle(fontSize: 13, color: extras.muted),
          ),
        ],
      ),
      content: SizedBox(
        width: 360,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SegmentedButton<StockEntryMode>(
                key: const ValueKey('stock-entry-mode'),
                showSelectedIcon: false,
                segments: const [
                  ButtonSegment(
                    value: StockEntryMode.count,
                    label: Text('Count', key: ValueKey('stock-entry-count')),
                  ),
                  ButtonSegment(
                    value: StockEntryMode.sold,
                    label: Text('Sold', key: ValueKey('stock-entry-sold')),
                  ),
                  ButtonSegment(
                    value: StockEntryMode.delivery,
                    label:
                        Text('Delivery', key: ValueKey('stock-entry-delivery')),
                  ),
                ],
                selected: {_mode},
                onSelectionChanged: (s) => setState(() => _mode = s.first),
              ),
              const SizedBox(height: AppTokens.space3),
              PackageQuantityFields(
                // One set of boxes per mode, each keeping what was typed.
                key: ValueKey('stock-entry-boxes-${_mode.name}'),
                controller: c,
                unitsLabel: unitsLabel,
                totalText: totalText,
                keyPrefix: 'stock-entry',
                onSubmitted: _save,
              ),
              ListenableBuilder(
                listenable: c,
                builder: (context, _) => _preview(context, c.value),
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        ListenableBuilder(
          listenable: c,
          builder: (context, _) {
            final q = c.value;
            return FilledButton(
              key: const ValueKey('stock-entry-save'),
              onPressed: _canSave(q, _outcome(q)) ? _save : null,
              child: const Text('Save'),
            );
          },
        ),
      ],
    );
  }

  Widget _preview(BuildContext context, PackageQuantity q) {
    final extras = context.appExtras;
    final outcome = _outcome(q);
    final rows = <Widget>[];
    void figure(String label, String value, {Color? color, Key? key}) {
      rows.add(_Figure(label: label, value: value, color: color, key: key));
    }

    void money() {
      figure('Amount', formatMoney(outcome.amount),
          key: const ValueKey('stock-entry-amount'));
      final profit = outcome.profit;
      if (profit != null) {
        figure('Profit', formatMoney(profit),
            color: profit < 0 ? extras.danger : extras.success,
            key: const ValueKey('stock-entry-profit'));
      }
    }

    switch (_mode) {
      case StockEntryMode.count:
        if (outcome.sold) {
          figure('Sold', '${outcome.soldUnits}',
              key: const ValueKey('stock-entry-sold-units'));
          if (_asSale) money();
        } else if (outcome.extra > 0) {
          figure('Found', '+${outcome.extra}', color: extras.success);
        } else {
          figure('Matches stock', '✓', color: extras.success);
        }
      case StockEntryMode.sold:
        if (outcome.stockAfter < 0) {
          figure('Only in stock', '${widget.product.stock}',
              color: extras.danger);
        } else {
          figure('Left', '${outcome.stockAfter}',
              key: const ValueKey('stock-entry-left'));
          if (outcome.sold) money();
        }
      case StockEntryMode.delivery:
        figure('New stock', '${outcome.stockAfter}',
            key: const ValueKey('stock-entry-new-stock'));
    }

    return Padding(
      padding: const EdgeInsets.only(top: AppTokens.space2),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          DecoratedBox(
            decoration: BoxDecoration(
              color: extras.panelAlt,
              borderRadius: BorderRadius.circular(AppTokens.radiusS),
              border: Border.all(color: extras.border, width: AppTokens.border),
            ),
            child: Padding(
              padding: const EdgeInsets.symmetric(
                  horizontal: AppTokens.space3, vertical: AppTokens.space2),
              child: Column(children: rows),
            ),
          ),
          if (_mode == StockEntryMode.count && outcome.sold)
            Padding(
              padding: const EdgeInsets.only(top: AppTokens.space2),
              child: SegmentedButton<bool>(
                key: const ValueKey('stock-entry-gap'),
                showSelectedIcon: false,
                segments: const [
                  ButtonSegment(
                    value: true,
                    icon: Icon(Icons.point_of_sale_outlined, size: 18),
                    label: Text('Sold', key: ValueKey('stock-entry-as-sale')),
                  ),
                  ButtonSegment(
                    value: false,
                    icon: Icon(Icons.remove_circle_outline, size: 18),
                    label: Text('Lost', key: ValueKey('stock-entry-as-lost')),
                  ),
                ],
                selected: {_asSale},
                onSelectionChanged: (s) => setState(() => _asSale = s.first),
              ),
            ),
        ],
      ),
    );
  }
}

/// "Label ........ value" in the preview.
class _Figure extends StatelessWidget {
  const _Figure({
    super.key,
    required this.label,
    required this.value,
    this.color,
  });

  final String label;
  final String value;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        children: [
          Expanded(
            child: Text(
              label,
              style: TextStyle(color: context.appExtras.muted),
            ),
          ),
          Text(
            value,
            style: TextStyle(fontWeight: FontWeight.w700, color: color),
          ),
        ],
      ),
    );
  }
}
