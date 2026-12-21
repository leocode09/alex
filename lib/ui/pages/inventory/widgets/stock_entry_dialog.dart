import 'package:flutter/material.dart';

import '../../../../models/product.dart';
import '../../../../models/sale.dart';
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
/// profit, stock left) and its sums as it is typed. Null when cancelled.
///
/// To edit an earlier entry pass [editing]: the dialog keeps to [mode],
/// starts from [initialPackages] and [initialSingles], and [product] is the
/// product as it was before that entry.
///
/// For an earlier day pass [dayLabel] ("Sat, Dec 19"): [product] is the
/// product as it stood at the end of that day, and the title says so.
Future<StockEntry?> showStockEntryDialog(
  BuildContext context, {
  required Product product,
  StockEntryMode mode = StockEntryMode.count,
  bool editing = false,
  Map<String, int>? initialPackages,
  int? initialSingles,
  bool initialAsSale = true,
  String? dayLabel,
}) {
  return showDialog<StockEntry>(
    context: context,
    builder: (_) => StockEntryDialog(
      product: product,
      initialMode: mode,
      editing: editing,
      initialPackages: initialPackages,
      initialSingles: initialSingles,
      initialAsSale: initialAsSale,
      dayLabel: dayLabel,
    ),
  );
}

class StockEntryDialog extends StatefulWidget {
  const StockEntryDialog({
    super.key,
    required this.product,
    this.initialMode = StockEntryMode.count,
    this.editing = false,
    this.initialPackages,
    this.initialSingles,
    this.initialAsSale = true,
    this.dayLabel,
  });

  final Product product;
  final StockEntryMode initialMode;

  /// The earlier day the entry is for; null for today.
  final String? dayLabel;

  /// Changing an earlier entry: the mode is fixed.
  final bool editing;
  final Map<String, int>? initialPackages;
  final int? initialSingles;
  final bool initialAsSale;

  @override
  State<StockEntryDialog> createState() => _StockEntryDialogState();
}

class _StockEntryDialogState extends State<StockEntryDialog> {
  late StockEntryMode _mode = widget.initialMode;
  late bool _asSale = widget.initialAsSale;

  late final Map<StockEntryMode, PackageQuantityController> _boxes = {
    for (final mode in StockEntryMode.values) mode: _boxesFor(mode),
  };

  /// Each box selected, so typing replaces it. A count starts from the
  /// expected stock, so untouched boxes keep what is there; an edit starts
  /// from what was typed before.
  PackageQuantityController _boxesFor(StockEntryMode mode) {
    final product = widget.product;
    final c = PackageQuantityController(product);
    void fill(TextEditingController box, int value) {
      final text = '$value';
      box.value = TextEditingValue(
        text: text,
        selection: TextSelection(baseOffset: 0, extentOffset: text.length),
      );
    }

    if (widget.editing && mode == widget.initialMode) {
      final packages = widget.initialPackages ?? const <String, int>{};
      for (final pkg in c.packages) {
        fill(c.boxFor(pkg), packages[pkg.id] ?? 0);
      }
      fill(c.singles, widget.initialSingles ?? 0);
    } else if (mode == StockEntryMode.count) {
      for (final pkg in c.packages) {
        fill(c.boxFor(pkg), pkg.packageCount);
      }
      fill(c.singles, c.hasPackages ? product.looseStock : product.stock);
    }
    return c;
  }

  PackageQuantityController get _current => _boxes[_mode]!;

  /// The sums are in the product's biggest package, as the stock sheet
  /// counts it; null without packages (plain units).
  late final ProductPackage? _measure = () {
    ProductPackage? biggest;
    for (final pkg in sheetPackages(widget.product)) {
      if (biggest == null || pkg.unitsPerPackage > biggest.unitsPerPackage) {
        biggest = pkg;
      }
    }
    return biggest;
  }();

  /// "49 case + 6", "50 case", or "600" without packages.
  String _amount(int units) {
    final pkg = _measure;
    if (pkg == null) return '$units';
    final sign = units < 0 ? '−' : '';
    final n = units.abs();
    final whole = n ~/ pkg.unitsPerPackage;
    final rest = n % pkg.unitsPerPackage;
    if (whole == 0 && rest > 0) return '$sign$rest single';
    return '$sign$whole ${pkg.name}${rest == 0 ? '' : ' + $rest'}';
  }

  /// [_amount] as a term of a sum: bracketed when it has a loose part.
  String _term(int units) {
    final text = _amount(units);
    return text.contains(' + ') ? '($text)' : text;
  }

  /// "Sold: 1 case (12 units)", or "Sold: 12 units" without packages.
  String _total(String label, int units) => _measure == null
      ? '$label: $units units'
      : '$label: ${_amount(units)} ($units units)';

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
        // An edit may take a sale or a delivery down to nothing.
        StockEntryMode.sold =>
          (widget.editing || q.units > 0) && outcome.stockAfter >= 0,
        StockEntryMode.delivery => widget.editing || q.units > 0,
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
      StockEntryMode.count => ('Stock now', (int t) => _total('Stock now', t)),
      StockEntryMode.sold => ('Units sold', (int t) => _total('Sold', t)),
      StockEntryMode.delivery => (
          'Units delivered',
          (int t) => _total('Delivered', t)
        ),
    };

    return AlertDialog(
      insetPadding: const EdgeInsets.symmetric(
          horizontal: AppTokens.space3, vertical: AppTokens.space4),
      titlePadding: const EdgeInsets.fromLTRB(
          AppTokens.space4, AppTokens.space4, AppTokens.space4, 0),
      contentPadding: const EdgeInsets.fromLTRB(
          AppTokens.space4, AppTokens.space3, AppTokens.space4, 0),
      title: Row(
        children: [
          Expanded(
            child: Text(
              widget.editing ? 'Edit ${product.name}' : product.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          Text(
            widget.dayLabel == null
                ? 'In stock ${_amount(product.stock)}'
                : '${widget.dayLabel}: ${_amount(product.stock)}',
            key: const ValueKey('stock-entry-in-stock'),
            style: TextStyle(fontSize: 13, color: extras.muted),
          ),
        ],
      ),
      content: SizedBox(
        width: 380,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (!widget.editing) ...[
                SegmentedButton<StockEntryMode>(
                  key: const ValueKey('stock-entry-mode'),
                  showSelectedIcon: false,
                  style: _segmentStyle(context),
                  segments: [
                    ButtonSegment(
                      value: StockEntryMode.count,
                      label: oneLine('Count',
                          key: const ValueKey('stock-entry-count')),
                    ),
                    ButtonSegment(
                      value: StockEntryMode.sold,
                      label: oneLine('Sold',
                          key: const ValueKey('stock-entry-sold')),
                    ),
                    ButtonSegment(
                      value: StockEntryMode.delivery,
                      label: oneLine('Delivery',
                          key: const ValueKey('stock-entry-delivery')),
                    ),
                  ],
                  selected: {_mode},
                  onSelectionChanged: (s) => setState(() => _mode = s.first),
                ),
                const SizedBox(height: AppTokens.space3),
              ],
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
    final stock = widget.product.stock;
    final rows = <Widget>[];
    void figure(String label, String value,
        {Color? color, Key? key, bool strong = true}) {
      rows.add(_Figure(
        label: label,
        value: value,
        color: color,
        strong: strong,
        key: key,
      ));
    }

    // The sums behind the money: each line, the total, the cost, the
    // profit.
    void money() {
      for (final line in outcome.lines) {
        figure(
            '${line.quantity} ${_unitName(line)} × ${formatMoney(line.price)}',
            formatMoney(line.subtotal),
            strong: false);
      }
      figure('Amount', formatMoney(outcome.amount),
          key: const ValueKey('stock-entry-amount'));
      final profit = outcome.profit;
      if (profit != null) {
        figure('Cost', '−${formatMoney(outcome.amount - profit)}',
            strong: false);
        figure('Profit', formatMoney(profit),
            color: profit < 0 ? extras.danger : extras.success,
            key: const ValueKey('stock-entry-profit'));
      }
    }

    switch (_mode) {
      case StockEntryMode.count:
        if (outcome.sold) {
          figure('${_term(stock)} − ${_term(q.units)}',
              '${_amount(outcome.soldUnits)} ${_asSale ? 'sold' : 'lost'}',
              color: _asSale ? null : extras.danger,
              key: const ValueKey('stock-entry-sold-units'));
          if (_asSale) money();
        } else if (outcome.extra > 0) {
          figure('${_term(q.units)} − ${_term(stock)}',
              '+${_amount(outcome.extra)} found',
              color: extras.success);
        } else {
          figure('Matches stock', '✓', color: extras.success);
        }
      case StockEntryMode.sold:
        if (outcome.stockAfter < 0) {
          figure('Only in stock', _amount(stock), color: extras.danger);
        } else {
          figure('${_term(stock)} − ${_term(q.units)}',
              '${_amount(outcome.stockAfter)} left',
              key: const ValueKey('stock-entry-left'));
          if (outcome.sold) money();
        }
      case StockEntryMode.delivery:
        figure('${_term(stock)} + ${_term(q.units)}',
            '${_amount(outcome.stockAfter)} in stock',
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
                style: _segmentStyle(context),
                segments: [
                  ButtonSegment(
                    value: true,
                    icon: const Icon(Icons.point_of_sale_outlined, size: 18),
                    label: oneLine('Sold',
                        key: const ValueKey('stock-entry-as-sale')),
                  ),
                  ButtonSegment(
                    value: false,
                    icon: const Icon(Icons.remove_circle_outline, size: 18),
                    label: oneLine('Lost',
                        key: const ValueKey('stock-entry-as-lost')),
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

/// "case", "single" or "unit": what one of [line]'s quantity is.
String _unitName(SaleItem line) {
  final name = line.packageName;
  if (name == null || name.isEmpty) return 'unit';
  return name.toLowerCase();
}

/// The chosen segment filled with the primary colour, so it is plain
/// which one is on.
ButtonStyle _segmentStyle(BuildContext context) {
  final scheme = Theme.of(context).colorScheme;
  return SegmentedButton.styleFrom(
    selectedBackgroundColor: scheme.primary,
    selectedForegroundColor: scheme.onPrimary,
    padding: const EdgeInsets.symmetric(horizontal: AppTokens.space1),
    textStyle: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
  );
}

/// [text] on one line, shrunk to fit rather than wrapped.
Widget oneLine(String text, {Key? key}) => FittedBox(
      fit: BoxFit.scaleDown,
      child: Text(text, key: key, maxLines: 1, softWrap: false),
    );

/// "Label ........ value" in the preview; [strong] values are bold.
class _Figure extends StatelessWidget {
  const _Figure({
    super.key,
    required this.label,
    required this.value,
    this.color,
    this.strong = true,
  });

  final String label;
  final String value;
  final Color? color;
  final bool strong;

  @override
  Widget build(BuildContext context) {
    final muted = context.appExtras.muted;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        children: [
          Expanded(
            child: Text(
              label,
              style: TextStyle(color: muted, fontSize: strong ? 14 : 13),
            ),
          ),
          const SizedBox(width: AppTokens.space2),
          Text(
            value,
            style: TextStyle(
              fontWeight: strong ? FontWeight.w700 : FontWeight.w400,
              fontSize: strong ? 14 : 13,
              color: color ?? (strong ? null : muted),
            ),
          ),
        ],
      ),
    );
  }
}
