import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import '../../../models/sale.dart';
import '../../../providers/customer_provider.dart';
import '../../../providers/sale_provider.dart';
import '../../../helpers/pin_protection.dart';
import '../../../services/cloud/cloud_history_service.dart';
import '../../../services/pin_service.dart';
import '../../../providers/receipt_provider.dart';
import '../../../utils/money_format.dart';
import '../../../utils/search_match.dart';
import '../../design_system/app_theme_extensions.dart';
import '../../design_system/app_tokens.dart';
import '../customers/widgets/customer_repayment_dialog.dart';
import '../../widgets/printer_picker_dialog.dart';
import 'receipt_preview_page.dart';
import 'widgets/customer_picker_sheet.dart';

class ReceiptsTab extends ConsumerStatefulWidget {
  const ReceiptsTab({super.key, this.pinVerified = false});

  /// The Sales page already asked the sales-history PIN for this visit to
  /// the tab, so opening a receipt does not ask again.
  final bool pinVerified;

  @override
  ConsumerState<ReceiptsTab> createState() => _ReceiptsTabState();
}

class _ReceiptsTabState extends ConsumerState<ReceiptsTab> {
  final TextEditingController _searchController = TextEditingController();
  final ScrollController _scrollController = ScrollController();
  String _searchQuery = '';
  Timer? _searchDebounce;

  // DateFormat construction is expensive; reuse shared instances.
  static final DateFormat _fmtMonthDayTime = DateFormat('MMM d, HH:mm');
  static final DateFormat _fmtMonthDayYearTime = DateFormat('MMM d, yyyy HH:mm');
  static final DateFormat _fmtIsoDate = DateFormat('yyyy-MM-dd');
  static final DateFormat _fmtDayMonthYear = DateFormat('dd/MM/yyyy');
  static final DateFormat _fmtTime = DateFormat('HH:mm');
  static final DateFormat _fmtMonthDay = DateFormat('MMM d');
  static final RegExp _whitespaceRe = RegExp(r'\s+');
  static final RegExp _nonAlnumRe = RegExp(r'[^a-z0-9]');

  // Cached searchable text per sale, keyed by '<id>:<updatedAt ms>' so an
  // edited receipt invalidates its stale entry automatically.
  final Map<String, String> _searchableCache = <String, String>{};
  static const int _searchableCacheLimit = 3000;

  // Incremental reveal so the list never builds thousands of rows at once.
  static const int _pageSize = 30;
  int _visibleLimit = _pageSize;

  /// Receipts matching the search at the last build: the list stops
  /// growing once all are shown.
  int _lastFilteredCount = 0;

  // On-demand cloud history for receipts older than the local window.
  bool _cloudAvailable = false;
  DateTimeRange? _cloudRange;
  List<Sale> _cloudResults = const [];
  bool _cloudLoading = false;

  @override
  void initState() {
    super.initState();
    _scrollController.addListener(_onScroll);
    _checkCloudAvailability();
  }

  @override
  void dispose() {
    _searchDebounce?.cancel();
    _scrollController.removeListener(_onScroll);
    _scrollController.dispose();
    _searchController.dispose();
    super.dispose();
  }

  Future<void> _checkCloudAvailability() async {
    final available = await CloudHistoryService.instance.isAvailable();
    if (mounted && available != _cloudAvailable) {
      setState(() => _cloudAvailable = available);
    }
  }

  void _onScroll() {
    if (!_scrollController.hasClients) return;
    final pos = _scrollController.position;
    if (pos.pixels >= pos.maxScrollExtent - 400 &&
        _visibleLimit < _lastFilteredCount) {
      setState(() => _visibleLimit += _pageSize);
    }
  }

  /// Merge local + cloud results, de-duplicated by id (local wins).
  List<Sale> _combined(List<Sale> local) {
    if (_cloudResults.isEmpty) return local;
    final byId = <String, Sale>{for (final s in local) s.id: s};
    for (final s in _cloudResults) {
      byId.putIfAbsent(s.id, () => s);
    }
    final merged = byId.values.toList()
      ..sort((a, b) => b.createdAt.compareTo(a.createdAt));
    return merged;
  }

  Future<void> _pickCloudRange() async {
    final now = DateTime.now();
    final picked = await showDateRangePicker(
      context: context,
      firstDate: DateTime(now.year - 5),
      lastDate: now,
      initialDateRange: _cloudRange ??
          DateTimeRange(
            start: now.subtract(const Duration(days: 90)),
            end: now,
          ),
    );
    if (picked == null || !mounted) return;
    setState(() {
      _cloudLoading = true;
      _cloudRange = picked;
    });
    final start =
        DateTime(picked.start.year, picked.start.month, picked.start.day);
    final end = DateTime(
        picked.end.year, picked.end.month, picked.end.day, 23, 59, 59, 999);
    final results =
        await CloudHistoryService.instance.fetchSalesByDateRange(start, end);
    if (!mounted) return;
    setState(() {
      _cloudResults = results;
      _cloudLoading = false;
      _visibleLimit = _pageSize;
    });
    if (results.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('No cloud receipts found for that date range.'),
        ),
      );
    }
  }

  void _clearCloudRange() {
    setState(() {
      _cloudRange = null;
      _cloudResults = const [];
    });
  }

  @override
  Widget build(BuildContext context) {
    final salesAsync = ref.watch(salesProvider);
    ref.watch(moneyFormatProvider);
    final extras = context.appExtras;

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.all(8.0),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              if (_cloudAvailable)
                TextButton.icon(
                  onPressed: _cloudLoading ? null : _pickCloudRange,
                  icon: _cloudLoading
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.cloud_download_outlined),
                  label: const Text('Older (cloud)'),
                ),
              TextButton.icon(
                onPressed: _collectCustomerPayment,
                icon: const Icon(Icons.payments_outlined),
                label: const Text('Receive Payment'),
              ),
              const SizedBox(width: 8),
              TextButton.icon(
                onPressed: () => _showPrinterDialog(context),
                icon: const Icon(Icons.print),
                label: const Text('Connect Printer'),
              ),
            ],
          ),
        ),
        if (_cloudRange != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: Align(
              alignment: Alignment.centerLeft,
              child: InputChip(
                avatar: const Icon(Icons.cloud_done_outlined, size: 18),
                label: Text(
                  'Cloud ${_fmtMonthDay.format(_cloudRange!.start)} – '
                  '${_fmtMonthDay.format(_cloudRange!.end)} '
                  '(${_cloudResults.length})',
                ),
                onDeleted: _clearCloudRange,
              ),
            ),
          ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
          child: TextField(
            controller: _searchController,
            onChanged: (value) {
              _searchDebounce?.cancel();
              _searchDebounce =
                  Timer(const Duration(milliseconds: 220), () {
                if (!mounted) return;
                setState(() {
                  _searchQuery = value;
                  _visibleLimit = _pageSize;
                });
              });
            },
            textInputAction: TextInputAction.search,
            decoration: InputDecoration(
              hintText: 'Search receipts, IDs, items, totals, dates',
              prefixIcon: const Icon(Icons.search),
              suffixIcon: _searchQuery.trim().isEmpty
                  ? null
                  : IconButton(
                      icon: const Icon(Icons.close),
                      onPressed: () {
                        _searchDebounce?.cancel();
                        _searchController.clear();
                        setState(() {
                          _searchQuery = '';
                          _visibleLimit = _pageSize;
                        });
                      },
                    ),
            ),
          ),
        ),
        Expanded(
          child: salesAsync.when(
            skipLoadingOnReload: true,
            skipLoadingOnRefresh: true,
            data: (localSales) {
              final localIds = {for (final s in localSales) s.id};
              final sales = _combined(localSales);
              if (sales.isEmpty) {
                return const Center(child: Text('No receipts found'));
              }
              final filteredSales = _filterSales(sales, _searchQuery);
              _lastFilteredCount = filteredSales.length;
              if (filteredSales.isEmpty) {
                return Center(
                  child: Text(
                    'No receipts match "${_searchQuery.trim()}"',
                  ),
                );
              }
              final visible = filteredSales.length > _visibleLimit
                  ? filteredSales.sublist(0, _visibleLimit)
                  : filteredSales;
              return ListView.builder(
                controller: _scrollController,
                itemCount: visible.length,
                itemBuilder: (context, index) {
                  final sale = visible[index];
                  // A receipt fetched from the cloud archive that this
                  // phone does not hold: view and reprint only.
                  final cloudOnly = !localIds.contains(sale.id);
                  return Card(
                    margin: const EdgeInsets.symmetric(
                        horizontal: AppTokens.space3,
                        vertical: AppTokens.space1),
                    child: InkWell(
                      onTap: () async {
                        if (!widget.pinVerified) {
                          final allowed =
                              await PinProtection.requirePinIfNeeded(
                            context,
                            isRequired: () => PinService()
                                .isPinRequired(PinKeys.viewSalesHistory),
                            title: 'Sales History',
                            subtitle: 'Enter PIN to view receipt',
                          );
                          if (!allowed || !context.mounted) return;
                        }
                        Navigator.push(
                          context,
                          MaterialPageRoute(
                            builder: (context) => ReceiptPreviewPage(
                              sale: sale,
                              readOnly: cloudOnly,
                            ),
                          ),
                        );
                      },
                      child: Padding(
                        padding: const EdgeInsets.all(AppTokens.space3),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                Expanded(
                                  child: Wrap(
                                    spacing: 8,
                                    runSpacing: 4,
                                    crossAxisAlignment:
                                        WrapCrossAlignment.center,
                                    children: [
                                      Text(
                                        formatMoney(sale.total),
                                        style: const TextStyle(
                                            fontWeight: FontWeight.w700,
                                            fontSize: 16),
                                      ),
                                      if (sale.amountDue > 0.000001)
                                        _DuePill(amount: sale.amountDue),
                                    ],
                                  ),
                                ),
                                // Not on cloud-archive copies: this phone
                                // has nothing due on them to settle.
                                if (sale.amountDue > 0.000001 &&
                                    sale.customerId != null &&
                                    !cloudOnly)
                                  IconButton(
                                    visualDensity: VisualDensity.compact,
                                    tooltip: 'Receive payment',
                                    icon: const Icon(
                                        Icons.payments_outlined),
                                    onPressed: () =>
                                        _collectPaymentForSale(sale),
                                  ),
                                Text(
                                  _fmtMonthDayTime.format(sale.createdAt),
                                  style: TextStyle(
                                      color: extras.muted, fontSize: 12),
                                ),
                              ],
                            ),
                            const SizedBox(height: 4),
                            Row(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                Text(
                                  '${sale.items.length} items, '
                                  '${sale.totalProducts} '
                                  '${sale.totalProducts == 1 ? 'product' : 'products'}'
                                  ' \u00B7 ${sale.paymentMethod}',
                                  style: TextStyle(color: extras.muted),
                                ),
                                Builder(builder: (_) {
                                  final profit = _computeSaleProfit(sale);
                                  if (profit == null) return const SizedBox.shrink();
                                  return Text(
                                    'Profit: ${formatMoney(profit)}',
                                    style: TextStyle(
                                      color: profit >= 0
                                          ? extras.success
                                          : extras.danger,
                                      fontSize: 12,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  );
                                }),
                              ],
                            ),
                            const SizedBox(height: 4),
                            Text(
                              'Receipt #${_shortReceiptRef(sale.id)}'
                              '${cloudOnly ? ' \u00B7 cloud archive' : ''}',
                              style: TextStyle(
                                color: extras.muted,
                                fontSize: 12,
                                fontWeight: FontWeight.w500,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  );
                },
              );
            },
            loading: () => const Center(child: CircularProgressIndicator()),
            error: (err, stack) => Center(child: Text('Error: $err')),
          ),
        ),
      ],
    );
  }

  double? _computeSaleProfit(Sale sale) {
    double totalProfit = 0;
    bool hasCost = false;
    for (final item in sale.items) {
      final p = item.profit;
      if (p != null) {
        totalProfit += p;
        hasCost = true;
      }
    }
    return hasCost ? totalProfit : null;
  }

  List<Sale> _filterSales(List<Sale> sales, String query) {
    final trimmed = query.trim();
    if (trimmed.isEmpty) {
      return sales;
    }

    final tokens = trimmed
        .split(_whitespaceRe)
        .map(_normalize)
        .where((token) => token.isNotEmpty)
        .toList();

    if (tokens.isEmpty) {
      return sales;
    }

    return searchOrLetters(
      sales,
      trimmed,
      exact: (sale) => _matchesSaleQuery(sale, tokens),
      names: (sale) => [
        sale.customerNameSnapshot,
        for (final item in sale.items) item.productName,
      ],
    );
  }

  bool _matchesSaleQuery(Sale sale, List<String> queryTokens) {
    final searchable = _searchableTextFor(sale);
    return queryTokens.every(searchable.contains);
  }

  /// Cached wrapper around [_buildSearchableText]: building the string runs
  /// several DateFormat passes per sale, so it must not happen per keystroke.
  String _searchableTextFor(Sale sale) {
    final key = '${sale.id}:${sale.updatedAt.millisecondsSinceEpoch}';
    final cached = _searchableCache[key];
    if (cached != null) return cached;
    if (_searchableCache.length >= _searchableCacheLimit) {
      _searchableCache.clear();
    }
    final text = _buildSearchableText(sale);
    _searchableCache[key] = text;
    return text;
  }

  String _buildSearchableText(Sale sale) {
    final itemNames = sale.items.map((item) => item.productName).join(' ');
    final itemIds = sale.items.map((item) => item.productId).join(' ');
    final totalQuantity =
        sale.items.fold<int>(0, (sum, item) => sum + item.quantity);
    final totalProducts = sale.totalProducts;
    final dateA = _fmtMonthDayTime.format(sale.createdAt);
    final dateB = _fmtMonthDayYearTime.format(sale.createdAt);
    final dateC = _fmtIsoDate.format(sale.createdAt);
    final dateD = _fmtDayMonthYear.format(sale.createdAt);
    final dateE = _fmtTime.format(sale.createdAt);
    final fullRef = sale.id.toUpperCase();
    final shortRef = _shortReceiptRef(sale.id);

    final source = [
      sale.id,
      fullRef,
      shortRef,
      '#$shortRef',
      sale.paymentMethod,
      sale.total.toStringAsFixed(2),
      sale.total.toStringAsFixed(0),
      formatMoney(sale.total),
      sale.customerId ?? '',
      sale.employeeId,
      itemNames,
      itemIds,
      sale.items.length.toString(),
      totalQuantity.toString(),
      totalProducts.toString(),
      dateA,
      dateB,
      dateC,
      dateD,
      dateE,
      sale.cashReceived?.toStringAsFixed(2) ?? '',
      sale.change?.toStringAsFixed(2) ?? '',
    ].join(' ');

    return _normalize(source);
  }

  String _normalize(String value) {
    return value.toLowerCase().replaceAll(_nonAlnumRe, '');
  }

  String _shortReceiptRef(String saleId) {
    if (saleId.length <= 6) {
      return saleId.toUpperCase();
    }
    return saleId.substring(0, 6).toUpperCase();
  }

  void _showPrinterDialog(BuildContext context) {
    showDialog(
      context: context,
      builder: (context) => const PrinterDialog(),
    );
  }

  /// Top-level "Receive Payment" flow: cashier picks any customer with
  /// outstanding balance, then enters the amount. Repayment clears unpaid
  /// receipts FIFO across the customer's whole ledger.
  Future<void> _collectCustomerPayment() async {
    final allowed = await PinProtection.requirePinIfNeeded(
      context,
      isRequired: () => PinService().isPinRequired(PinKeys.editCustomer),
      title: 'Receive Payment',
      subtitle: 'Enter PIN to record customer payment',
    );
    if (!allowed || !mounted) return;
    final picked = await showCustomerPickerSheet(context);
    if (picked == null || !mounted) return;
    final due = await ref
        .read(saleRepositoryProvider)
        .getCustomerAmountDue(picked.id);
    if (!mounted) return;
    if (due <= 0.000001) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('${picked.name} has no outstanding balance.')),
      );
      return;
    }
    await showCustomerRepaymentDialog(
      context,
      ref: ref,
      customer: picked,
      defaultAmount: due,
    );
  }

  /// Per-receipt repayment: cashier collects payment for one specific
  /// unpaid sale (no FIFO across the rest of the customer's ledger).
  Future<void> _collectPaymentForSale(Sale sale) async {
    final customerId = sale.customerId;
    if (customerId == null) return;
    final allowed = await PinProtection.requirePinIfNeeded(
      context,
      isRequired: () => PinService().isPinRequired(PinKeys.editCustomer),
      title: 'Receive Payment',
      subtitle: 'Enter PIN to record customer payment',
    );
    if (!allowed || !mounted) return;
    final customer =
        await ref.read(customerByIdProvider(customerId).future);
    if (!mounted) return;
    if (customer == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
              'Receipt is not linked to a saved customer. Open the customer profile to record payment.'),
        ),
      );
      return;
    }
    await showCustomerRepaymentDialog(
      context,
      ref: ref,
      customer: customer,
      defaultAmount: sale.amountDue,
      saleId: sale.id,
    );
  }
}

class _DuePill extends StatelessWidget {
  final double amount;
  const _DuePill({required this.amount});

  @override
  Widget build(BuildContext context) {
    final danger = context.appExtras.danger;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      decoration: BoxDecoration(
        color: danger.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(AppTokens.radiusS),
        border: Border.all(
            color: danger.withValues(alpha: 0.5), width: AppTokens.border),
      ),
      child: Text(
        'DUE ${formatMoney(amount)}',
        style: TextStyle(
          color: danger,
          fontWeight: FontWeight.w700,
          fontSize: 11,
        ),
      ),
    );
  }
}
