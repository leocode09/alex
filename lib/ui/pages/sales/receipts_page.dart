import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import '../../../models/sale.dart';
import '../../../providers/customer_provider.dart';
import '../../../providers/sale_provider.dart';
import '../../../providers/printer_provider.dart';
import '../../../helpers/pin_protection.dart';
import '../../../services/cloud/cloud_history_service.dart';
import '../../../services/pin_service.dart';
import '../customers/widgets/customer_repayment_dialog.dart';
import 'receipt_preview_page.dart';
import 'widgets/customer_picker_sheet.dart';

class ReceiptsTab extends ConsumerStatefulWidget {
  const ReceiptsTab({super.key});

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
    if (pos.pixels >= pos.maxScrollExtent - 400) {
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
            data: (localSales) {
              final sales = _combined(localSales);
              if (sales.isEmpty) {
                return const Center(child: Text('No receipts found'));
              }
              final filteredSales = _filterSales(sales, _searchQuery);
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
                  return Card(
                    margin:
                        const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                    child: InkWell(
                      onTap: () async {
                        final allowed = await PinProtection.requirePinIfNeeded(
                          context,
                          isRequired: () =>
                              PinService().isPinRequired(PinKeys.viewSalesHistory),
                          title: 'Sales History',
                          subtitle: 'Enter PIN to view receipt',
                        );
                        if (!allowed) {
                          return;
                        }
                        if (!context.mounted) {
                          return;
                        }
                        Navigator.push(
                          context,
                          MaterialPageRoute(
                            builder: (context) =>
                                ReceiptPreviewPage(sale: sale),
                          ),
                        );
                      },
                      child: Padding(
                        padding: const EdgeInsets.all(16.0),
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
                                        '\$${sale.total.toStringAsFixed(2)}',
                                        style: const TextStyle(
                                            fontWeight: FontWeight.bold,
                                            fontSize: 16),
                                      ),
                                      if (sale.amountDue > 0.000001)
                                        _DuePill(amount: sale.amountDue),
                                    ],
                                  ),
                                ),
                                if (sale.amountDue > 0.000001 &&
                                    sale.customerId != null)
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
                                      color: Colors.grey[600], fontSize: 12),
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
                                  style: TextStyle(color: Colors.grey[600]),
                                ),
                                Builder(builder: (_) {
                                  final profit = _computeSaleProfit(sale);
                                  if (profit == null) return const SizedBox.shrink();
                                  return Text(
                                    'Profit: \$${profit.toStringAsFixed(2)}',
                                    style: TextStyle(
                                      color: profit >= 0
                                          ? Colors.green[700]
                                          : Colors.red[700],
                                      fontSize: 12,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  );
                                }),
                              ],
                            ),
                            const SizedBox(height: 4),
                            Text(
                              'PIN Reference: #${_shortReceiptRef(sale.id)}',
                              style: TextStyle(
                                color: Colors.grey[700],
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

    return sales
        .where((sale) => _matchesSaleQuery(sale, tokens))
        .toList(growable: false);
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
      '\$${sale.total.toStringAsFixed(2)}',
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
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      decoration: BoxDecoration(
        color: const Color(0xFFFFE5E5),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: const Color(0xFFE57373)),
      ),
      child: Text(
        'DUE \$${amount.toStringAsFixed(2)}',
        style: const TextStyle(
          color: Color(0xFFC62828),
          fontWeight: FontWeight.w800,
          fontSize: 11,
        ),
      ),
    );
  }
}

class PrinterDialog extends ConsumerStatefulWidget {
  const PrinterDialog({super.key});

  @override
  ConsumerState<PrinterDialog> createState() => _PrinterDialogState();
}

class _PrinterDialogState extends ConsumerState<PrinterDialog> {
  bool _isConnecting = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _startScan();
  }

  Future<void> _startScan() async {
    try {
      setState(() => _error = null);
      await ref.read(printerServiceProvider).startScan();
    } catch (e) {
      if (mounted) {
        setState(() => _error = e.toString());
      }
    }
  }

  @override
  void dispose() {
    // Use read to avoid watching in dispose
    ref.read(printerServiceProvider).stopScan();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final printerService = ref.watch(printerServiceProvider);

    return AlertDialog(
      title: const Text('Select Printer'),
      content: SizedBox(
        width: double.maxFinite,
        height: 300,
        child: Column(
          children: [
            if (_error != null)
              Padding(
                padding: const EdgeInsets.all(8.0),
                child: Text(_error!, style: const TextStyle(color: Colors.red)),
              ),
            if (_isConnecting)
              const Expanded(child: Center(child: CircularProgressIndicator()))
            else
              Expanded(
                child: StreamBuilder<BluetoothAdapterState>(
                  stream: printerService.adapterState,
                  initialData: BluetoothAdapterState.unknown,
                  builder: (context, stateSnapshot) {
                    if (stateSnapshot.data != BluetoothAdapterState.on) {
                      return Center(
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            const Icon(Icons.bluetooth_disabled,
                                size: 48, color: Colors.grey),
                            const SizedBox(height: 16),
                            Text(
                                'Bluetooth is ${stateSnapshot.data?.name ?? "unknown"}'),
                            if (stateSnapshot.data == BluetoothAdapterState.off)
                              TextButton(
                                onPressed: _startScan,
                                child: const Text('Turn On & Scan'),
                              ),
                          ],
                        ),
                      );
                    }

                    return StreamBuilder<List<ScanResult>>(
                      stream: printerService.scanResults,
                      builder: (context, snapshot) {
                        if (!snapshot.hasData) {
                          return const Center(
                              child: CircularProgressIndicator());
                        }

                        final results = snapshot.data!
                            .where((r) => r.device.platformName.isNotEmpty)
                            .toList();

                        if (results.isEmpty) {
                          return Center(
                            child: Column(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                const Text('No devices found'),
                                TextButton(
                                  onPressed: _startScan,
                                  child: const Text('Retry Scan'),
                                ),
                              ],
                            ),
                          );
                        }

                        return ListView.builder(
                          itemCount: results.length,
                          itemBuilder: (context, index) {
                            final result = results[index];
                            final device = result.device;
                            return ListTile(
                              leading: const Icon(Icons.print),
                              title: Text(device.platformName),
                              subtitle: Text(device.remoteId.toString()),
                              onTap: () async {
                                final navigator = Navigator.of(context);
                                final messenger =
                                    ScaffoldMessenger.of(context);
                                setState(() => _isConnecting = true);
                                try {
                                  await printerService.connect(device);
                                  if (!mounted) return;
                                  navigator.pop();
                                  messenger.showSnackBar(
                                    SnackBar(
                                        content: Text(
                                            'Connected to ${device.platformName}')),
                                  );
                                } catch (e) {
                                  if (mounted) {
                                    setState(() {
                                      _isConnecting = false;
                                      _error = 'Connection failed: $e';
                                    });
                                  }
                                }
                              },
                            );
                          },
                        );
                      },
                    );
                  },
                ),
              ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Close'),
        ),
      ],
    );
  }
}
