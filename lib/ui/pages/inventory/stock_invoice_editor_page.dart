import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../../models/product.dart';
import '../../../models/stock_invoice.dart';
import '../../../providers/product_provider.dart';
import '../../../providers/receipt_provider.dart';
import '../../../providers/stock_invoice_provider.dart';
import '../../../services/data_slot.dart';
import '../../../services/identity_label.dart';
import '../../../services/stock_invoice_service.dart';
import '../../../utils/money_format.dart';
import '../../design_system/app_theme_extensions.dart';
import '../../design_system/app_tokens.dart';
import '../../design_system/widgets/app_search_field.dart';
import 'widgets/package_quantity.dart';
import 'widgets/stock_invoice_access.dart';

/// Writes an in-store or came-in invoice: every product with a box next to
/// it, and only the ones filled in go on the invoice. Pops the invoice it
/// made. What is typed is kept as a draft, so leaving the page (or Android
/// closing the app in the middle of a long count) loses nothing.
class StockInvoiceEditorPage extends ConsumerStatefulWidget {
  const StockInvoiceEditorPage(
      {super.key, required this.kind, this.editing, this.sold});

  final StockInvoiceKind kind;

  /// The invoice being changed; null for a new one.
  final StockInvoice? editing;

  /// The sold invoice of [editing], to change what sold instead of what is
  /// left: the boxes hold what sold, and saving works out the rest.
  final StockInvoice? sold;

  @override
  ConsumerState<StockInvoiceEditorPage> createState() =>
      _StockInvoiceEditorPageState();
}

class _StockInvoiceEditorPageState
    extends ConsumerState<StockInvoiceEditorPage> {
  final Map<String, PackageQuantityController> _boxes = {};

  /// Quantities to put in boxes not built yet (the draft, or the invoice
  /// being changed).
  final Map<String, StockQuantity> _initial = {};

  /// Products filled in when the page opened: listed first, so what is
  /// being changed is on screen and not somewhere down a long list.
  final Set<String> _first = {};

  /// Products of the invoice being changed that no longer exist.
  final List<String> _gone = [];

  /// Bumped on every keystroke: the bottom bar listens, not the page.
  final ValueNotifier<int> _typed = ValueNotifier<int>(0);

  final TextEditingController _search = TextEditingController();
  String _query = '';
  bool _ready = false;
  bool _saving = false;
  Timer? _draftTimer;

  /// Null once the invoice being changed is gone (its replacement could
  /// not be saved): the next save makes a new one.
  late StockInvoice? _editing = widget.editing;

  bool get _isCount => widget.kind == StockInvoiceKind.inStore;
  bool get _isSold => widget.sold != null;

  /// What sold and what is left of each product on the sold invoice being
  /// changed, in units.
  final Map<String, int> _there = {};

  /// Read once: the last save runs from dispose.
  late final String _draftKey;

  @override
  void initState() {
    super.initState();
    _draftKey = DataSlot.key('stock_invoice_draft_${widget.kind.code}');
    unawaited(_load());
  }

  Future<void> _load() async {
    final editing = _editing;
    if (editing != null) {
      try {
        final products = await ref.read(productsProvider.future);
        final find = StockInvoiceService.finder(products);
        final sold = widget.sold;
        for (final line in [...editing.lines, ...?sold?.lines]) {
          final id = find(line)?.id;
          if (sold != null && id != null) {
            _there[id] = (_there[id] ?? 0) + line.units;
          }
        }
        for (final line in (sold ?? editing).lines) {
          final product = find(line);
          if (product == null) {
            _gone.add(line.name);
          } else {
            _initial[product.id] =
                StockInvoiceService.quantityOf(line, product);
          }
        }
      } catch (_) {
        // The page shows why the products could not be read.
      }
    } else {
      try {
        final prefs = await SharedPreferences.getInstance();
        final raw = prefs.getString(_draftKey);
        if (raw != null) {
          (jsonDecode(raw) as Map<String, dynamic>).forEach((id, value) {
            final map = value as Map<String, dynamic>;
            _initial[id] = StockQuantity(
              singles: (map['s'] as num?)?.toInt() ?? 0,
              packages: {
                for (final e in (map['p'] as Map? ?? const {}).entries)
                  '${e.key}': (e.value as num).toInt(),
              },
            );
          });
        }
      } catch (_) {
        // An unreadable draft is an empty one.
        _initial.clear();
      }
    }
    _first.addAll(_initial.keys);
    if (mounted) setState(() => _ready = true);
  }

  @override
  void dispose() {
    if (_draftTimer?.isActive ?? false) {
      _draftTimer!.cancel();
      unawaited(_saveDraft());
    }
    for (final box in _boxes.values) {
      box.dispose();
    }
    _typed.dispose();
    _search.dispose();
    super.dispose();
  }

  void _onTyped() {
    _typed.value++;
    if (_editing != null) return;
    _draftTimer?.cancel();
    _draftTimer =
        Timer(const Duration(milliseconds: 500), () => unawaited(_saveDraft()));
  }

  Future<void> _saveDraft() async {
    final draft = {
      for (final MapEntry(key: id, value: q) in _entries().entries)
        id: {
          's': q.singles,
          if (q.packages.isNotEmpty) 'p': q.packages,
        },
    };
    final prefs = await SharedPreferences.getInstance();
    if (draft.isEmpty) {
      await prefs.remove(_draftKey);
    } else {
      await prefs.setString(_draftKey, jsonEncode(draft));
    }
  }

  PackageQuantityController _boxFor(Product product) =>
      _boxes.putIfAbsent(product.id, () {
        final box = PackageQuantityController(product);
        final initial = _initial.remove(product.id);
        if (initial != null) {
          for (final pkg in box.packages) {
            final n = initial.packages[pkg.id] ?? 0;
            if (n > 0) box.boxFor(pkg).text = '$n';
          }
          if (initial.singles > 0) {
            box.singles.text = '${initial.singles}';
          } else if (initial.packages.values.every((n) => n == 0)) {
            // None: in a box that shows (packages hide the single units).
            (box.hasPackages ? box.boxFor(box.packages.first) : box.singles)
                .text = '0';
          }
        }
        box.addListener(_onTyped);
        return box;
      });

  /// What is filled in, by product id. A zero counts in the store ("none
  /// left"), not among goods that came in.
  Map<String, StockQuantity> _entries() {
    final entries = <String, StockQuantity>{..._initial};
    _boxes.forEach((id, box) {
      if (!box.typedAnything) return;
      final value = box.value;
      if (!_isCount && value.units == 0) return;
      entries[id] =
          StockQuantity(packages: value.packages, singles: value.singles);
    });
    return entries;
  }

  void _clear() {
    setState(() {
      _initial.clear();
      for (final box in _boxes.values) {
        box.reset();
      }
    });
    _onTyped();
  }

  void _message(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text)));
  }

  /// The till's own sales cannot be typed away here.
  void _checkSold(StockCountPlan plan) {
    for (final line in plan.soldLines) {
      final asked = _boxes[line.productId]?.total;
      if (asked != null && line.units > asked) {
        throw StockInvoiceException('${line.name}: the till already sold '
            '${line.units}. Change that receipt in Sales.');
      }
    }
  }

  /// Says what the count will do before it does it.
  Future<bool> _confirm(StockCountPlan plan) async {
    if (plan.soldLines.isEmpty && plan.soldOut.isEmpty) return true;
    final sold = plan.soldLines.length;
    final empty = plan.soldOut.length;
    final names = plan.soldOut.take(8).join(', ');
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(sold == 0
            ? 'Nothing sold'
            : 'Sold ${formatMoney(plan.soldTotal)}'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (sold > 0)
              Text('$sold product${sold == 1 ? '' : 's'} sold since the '
                  'last count. The Sold invoice is made now.'),
            if (sold > 0 && empty > 0)
              const SizedBox(height: AppTokens.space2),
            if (empty > 0)
              Text(
                'Left empty, so counted as all sold: '
                '$names${empty > 8 ? '…' : ''}.\n'
                'If some are left, go back and type how many.',
                key: const ValueKey('stock-count-sold-out'),
              ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Back'),
          ),
          FilledButton(
            key: const ValueKey('stock-count-confirm'),
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Save'),
          ),
        ],
      ),
    );
    return confirmed ?? false;
  }

  Future<void> _save() async {
    if (_saving) return;
    final typed = _entries();
    if (typed.isEmpty) {
      _message('Type a number next to at least one product.');
      return;
    }
    setState(() => _saving = true);
    final service = ref.read(stockInvoiceServiceProvider);
    final navigator = Navigator.of(context);
    final editing = _editing;
    var removed = false;
    try {
      // A record-only invoice changes neither the stock nor the sales.
      final list = editing != null && editing.isListOnly;
      var sells = false;
      // What is counted: typed, or what sold taken off what was there.
      final sold = widget.sold;
      final entries = sold == null
          ? typed
          : StockInvoiceService.leftWhenSold(
              count: widget.editing!,
              sold: sold,
              typed: typed,
              products: await ref.read(productsProvider.future),
            );
      if (!mounted) return;
      if (_isCount && !list) {
        final plan = await service.planCount(entries, replacing: editing);
        if (!mounted) return;
        if (sold != null) _checkSold(plan);
        if (!await _confirm(plan) || !mounted) return;
        sells = plan.saleItems.isNotEmpty;
      }
      // The PIN was asked when this page was opened.
      if (!await StockInvoiceAccess.ensureLicensed(context,
              sales: sells || (editing != null && _isCount && !list)) ||
          !mounted) {
        return;
      }
      await IdentityLabel.initialize();
      final author = IdentityLabel.current;
      if (editing != null && !list) {
        await service.delete(editing);
        removed = true;
      }
      final made = list
          ? await service.replaceList(editing, entries, author: author)
          : _isCount
          ? await service.saveInStore(entries, author: author)
          : await service.saveCameIn(entries, author: author);
      _draftTimer?.cancel();
      if (editing == null) {
        final prefs = await SharedPreferences.getInstance();
        await prefs.remove(_draftKey);
      }
      if (!mounted) return;
      refreshStock(ref);
      navigator.pop(made);
    } catch (e) {
      if (!mounted) return;
      refreshStock(ref);
      if (removed) _editing = null;
      _message(removed
          ? 'Not saved yet: ${stockErrorText(e)} Tap Save again.'
          : stockErrorText(e));
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    ref.watch(moneyFormatProvider);
    final productsAsync = ref.watch(productsProvider);
    final positions = _isCount
        ? ref
                .watch(stockPositionsWithoutProvider(widget.editing?.id))
                .valueOrNull ??
            const <String, StockPosition>{}
        : const <String, StockPosition>{};

    return Scaffold(
      appBar: AppBar(
        title: Text(
          _isSold
              ? 'Sold'
              : _isCount
                  ? 'In store now'
                  : 'Came in',
          style: const TextStyle(fontWeight: FontWeight.w600),
        ),
        centerTitle: false,
        actions: [
          ValueListenableBuilder<int>(
            valueListenable: _typed,
            builder: (context, _, __) => TextButton(
              key: const ValueKey('stock-editor-clear'),
              onPressed: _saving || _entries().isEmpty ? null : _clear,
              child: const Text('Clear'),
            ),
          ),
        ],
      ),
      body: !_ready
          ? const Center(child: CircularProgressIndicator())
          : productsAsync.when(
              skipLoadingOnReload: true,
              skipLoadingOnRefresh: true,
              loading: () => const Center(child: CircularProgressIndicator()),
              error: (error, _) => Center(child: Text('Error: $error')),
              data: (products) => _body(context, products, positions),
            ),
    );
  }

  Widget _body(BuildContext context, List<Product> products,
      Map<String, StockPosition> positions) {
    final extras = context.appExtras;
    final byId = {for (final p in products) p.id: p};
    // Deleted since the draft was typed.
    _initial.removeWhere((id, _) => !byId.containsKey(id));
    final ranks = {
      for (final p in products)
        // Only what was in the store can have sold.
        if (!_isSold || _there.containsKey(p.id))
          p.id: productSearchRank(p, _query),
    };
    final shown = [
      for (final p in products)
        if (ranks[p.id] != null) p,
    ]..sort((a, b) {
        // As typed in the search first, then by letters.
        final byRank = ranks[a.id]!.compareTo(ranks[b.id]!);
        if (byRank != 0) return byRank;
        // Filled in on opening first, then products already on invoices,
        // then by name.
        final filled =
            (_first.contains(b.id) ? 1 : 0) - (_first.contains(a.id) ? 1 : 0);
        if (filled != 0) return filled;
        final known = (positions.containsKey(b.id) ? 1 : 0) -
            (positions.containsKey(a.id) ? 1 : 0);
        return known != 0 ? known : StockInvoiceService.byName(a, b);
      });

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(AppTokens.space3,
              AppTokens.space2, AppTokens.space3, AppTokens.space2),
          child: AppSearchField(
            key: const ValueKey('stock-editor-search'),
            controller: _search,
            hintText: 'Search products…',
            onChanged: (q) => setState(() => _query = q.trim()),
          ),
        ),
        if (_gone.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(
                AppTokens.space3, 0, AppTokens.space3, AppTokens.space2),
            child: Text(
              'No longer in Inventory, left out when you save: '
              '${_gone.join(', ')}',
              key: const ValueKey('stock-editor-gone'),
              style: TextStyle(fontSize: 13, color: extras.danger),
            ),
          ),
        Expanded(
          child: shown.isEmpty
              ? Center(
                  child: Text(
                    products.isEmpty
                        ? 'Add products in Inventory first.'
                        : 'No products match "$_query"',
                    style: TextStyle(color: extras.muted),
                  ),
                )
              : ListView.separated(
                  keyboardDismissBehavior:
                      ScrollViewKeyboardDismissBehavior.onDrag,
                  itemCount: shown.length,
                  separatorBuilder: (_, __) => const Divider(height: 1),
                  itemBuilder: (context, index) {
                    final product = shown[index];
                    return _ProductRow(
                      key: ValueKey('stock-row-${product.id}'),
                      product: product,
                      box: _boxFor(product),
                      position: positions[product.id],
                      there: _there[product.id],
                    );
                  },
                ),
        ),
        ValueListenableBuilder<int>(
          valueListenable: _typed,
          builder: (context, _, __) {
            final entries = _entries();
            var total = 0.0;
            for (final MapEntry(key: id, value: q) in entries.entries) {
              final product = byId[id];
              if (product != null) {
                total += StockInvoiceService.lineOf(product, q).amount;
              }
            }
            return Material(
              color: extras.panel,
              child: SafeArea(
                top: false,
                child: Container(
                  decoration: BoxDecoration(
                    border: Border(
                      top: BorderSide(
                          color: extras.border, width: AppTokens.border),
                    ),
                  ),
                  padding: const EdgeInsets.symmetric(
                      horizontal: AppTokens.space3, vertical: AppTokens.space2),
                  child: Row(
                    children: [
                      Expanded(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              '${entries.length} product'
                              '${entries.length == 1 ? '' : 's'}',
                              style: TextStyle(
                                  fontSize: 13, color: extras.muted),
                            ),
                            Text(
                              formatMoney(total),
                              key: const ValueKey('stock-editor-total'),
                              style: const TextStyle(
                                  fontSize: 16, fontWeight: FontWeight.w600),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: AppTokens.space2),
                      FilledButton(
                        key: const ValueKey('stock-editor-save'),
                        onPressed: _saving ? null : _save,
                        child: Text(_saving ? 'Saving…' : 'Save'),
                      ),
                    ],
                  ),
                ),
              ),
            );
          },
        ),
      ],
    );
  }
}

/// A product and its box (or boxes, one per package).
class _ProductRow extends StatelessWidget {
  const _ProductRow({
    super.key,
    required this.product,
    required this.box,
    required this.position,
    this.there,
  });

  final Product product;
  final PackageQuantityController box;
  final StockPosition? position;

  /// Changing what sold: the units there were to sell.
  final int? there;

  @override
  Widget build(BuildContext context) {
    final extras = context.appExtras;
    final position = this.position;
    final name = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(product.name,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontWeight: FontWeight.w600)),
        if (there case final there?)
          ListenableBuilder(
            listenable: box,
            builder: (context, _) => Text(
              'There were $there, ${there - box.total} left',
              key: ValueKey('stock-left-${product.id}'),
              style: TextStyle(
                  fontSize: 12,
                  color: box.total > there ? extras.danger : extras.muted),
            ),
          )
        else if (position != null)
          Text(
            'Before ${position.before}'
            '${position.cameIn == 0 ? '' : ', came in ${position.cameIn}'}',
            style: TextStyle(fontSize: 12, color: extras.muted),
          ),
      ],
    );
    return Padding(
      padding: const EdgeInsets.symmetric(
          horizontal: AppTokens.space3, vertical: AppTokens.space2),
      child: box.hasPackages
          ? Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                name,
                const SizedBox(height: AppTokens.space2),
                PackageQuantityFields(
                  controller: box,
                  keyPrefix: 'stock-qty-${product.id}',
                  unitsLabel: 'Units',
                  totalText: (total) => '$total units',
                  autofocus: false,
                  dense: true,
                ),
              ],
            )
          : Row(
              children: [
                Expanded(child: name),
                const SizedBox(width: AppTokens.space2),
                SizedBox(
                  width: 96,
                  child: TextField(
                    key: ValueKey('stock-qty-${product.id}-value'),
                    controller: box.singles,
                    keyboardType: TextInputType.number,
                    inputFormatters: [
                      FilteringTextInputFormatter.digitsOnly,
                      LengthLimitingTextInputFormatter(9),
                    ],
                    textInputAction: TextInputAction.next,
                    textAlign: TextAlign.center,
                    decoration:
                        const InputDecoration(isDense: true, hintText: '–'),
                  ),
                ),
              ],
            ),
    );
  }
}
