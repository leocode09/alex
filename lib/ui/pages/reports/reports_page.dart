import 'package:flutter/material.dart';
import 'package:fl_chart/fl_chart.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:uuid/uuid.dart';
import '../../design_system/app_theme_extensions.dart';
import '../../design_system/app_tokens.dart';
import '../../design_system/widgets/app_search_field.dart';
import '../../../models/expense.dart';
import '../../../models/inventory_movement.dart';
import '../../../models/product.dart';
import '../../../models/sale.dart';
import '../../../providers/expense_provider.dart';
import '../../../providers/inventory_movement_provider.dart';
import '../../../providers/product_provider.dart';
import '../../../providers/sale_provider.dart';
import '../../../helpers/pin_protection.dart';
import '../../../services/cloud/cloud_history_service.dart';
import '../../../services/data_sync_triggers.dart';
import '../../../services/lan_sync_service.dart';
import '../../../services/pin_service.dart';
import '../../../services/retention/local_retention_service.dart';
import '../sales/receipt_preview_page.dart';

enum SyncActionTimeRange {
  today,
  thisWeek,
  thisMonth,
  thisYear,
  allTime,
}

enum _StockState { all, low, outOfStock }

class ReportsPage extends ConsumerStatefulWidget {
  const ReportsPage({super.key});

  @override
  ConsumerState<ReportsPage> createState() => _ReportsPageState();
}

class _ReportsPageState extends ConsumerState<ReportsPage>
    with TickerProviderStateMixin {
  static const String _allDevicesFilter = '__all_devices__';
  static const int _tabSales = 0;
  static const int _tabInvoices = 1;
  static const int _tabInventory = 2;
  static const int _tabStaff = 3;
  static const int _tabSync = 4;
  late TabController _tabController;
  late AnimationController _chartController;
  late Animation<double> _chartAnimation;
  final LanSyncService _lanSyncService = LanSyncService();
  String _selectedPeriod = 'Today';
  DateTimeRange? _customDateTimeRange;
  String _selectedSyncDeviceFilter = _allDevicesFilter;
  SyncActionTimeRange _selectedSyncTimeRange = SyncActionTimeRange.today;
  final NumberFormat _currencyFormat =
      NumberFormat.currency(symbol: '\$', decimalDigits: 2);
  final NumberFormat _countFormat = NumberFormat.decimalPattern();
  final Uuid _uuid = const Uuid();

  bool _isSearching = false;
  final TextEditingController _searchController = TextEditingController();
  String _searchQuery = '';

  String? _salesPaymentFilter;
  String? _salesCategoryFilter;

  String? _invCategoryFilter;
  _StockState _invStockState = _StockState.all;
  String? _invVarianceReasonFilter;

  // On-demand cloud history for periods that reach earlier than the local
  // retention window (older paid sales live only in the cloud backup).
  bool _cloudHistoryAvailable = false;
  bool _cloudHistoryLoading = false;
  List<Sale> _cloudHistorySales = const [];
  bool _cloudHistoryTruncated = false;
  String? _cloudHistoryRangeKey;

  @override
  void initState() {
    super.initState();
    _tabController = TabController(length: 5, vsync: this);
    _tabController.addListener(_handleTabChanged);
    _checkCloudHistory();
    _chartController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1200),
    );
    _chartAnimation = CurvedAnimation(
      parent: _chartController,
      curve: Curves.easeOutCubic,
    );
    _lanSyncService.initialize();
  }

  @override
  void dispose() {
    _tabController.removeListener(_handleTabChanged);
    _tabController.dispose();
    _chartController.dispose();
    _searchController.dispose();
    super.dispose();
  }

  void _handleTabChanged() {
    if (_tabController.indexIsChanging) {
      return;
    }
    if (mounted) {
      setState(() {});
    }
  }

  Future<void> _checkCloudHistory() async {
    final available = await CloudHistoryService.instance.isAvailable();
    if (mounted && available != _cloudHistoryAvailable) {
      setState(() => _cloudHistoryAvailable = available);
    }
  }

  String _rangeKey(DateTimeRange r) =>
      '${r.start.millisecondsSinceEpoch}_${r.end.millisecondsSinceEpoch}';

  /// Local sales merged with any fetched cloud history, de-duplicated by id
  /// (local wins). Cloud rows outside the active range are filtered out
  /// downstream by [_filterSalesByRange], so merging eagerly is safe.
  List<Sale> _mergeCloud(List<Sale> local) {
    if (_cloudHistorySales.isEmpty) return local;
    final byId = <String, Sale>{for (final s in local) s.id: s};
    for (final s in _cloudHistorySales) {
      byId.putIfAbsent(s.id, () => s);
    }
    return byId.values.toList();
  }

  /// Kick off a cloud fetch when the selected period reaches earlier than the
  /// locally retained window. Runs at most once per distinct range.
  void _maybeLoadCloudHistory(DateTimeRange range, List<Sale> local) {
    if (!_cloudHistoryAvailable || _cloudHistoryLoading) return;
    DateTime? oldestLocal;
    for (final s in local) {
      if (oldestLocal == null || s.createdAt.isBefore(oldestLocal)) {
        oldestLocal = s.createdAt;
      }
    }
    final localBoundary = oldestLocal ??
        DateTime.now()
            .subtract(const Duration(days: LocalRetentionService.retentionDays));
    if (!range.start.isBefore(localBoundary)) return;

    final key = _rangeKey(range);
    if (key == _cloudHistoryRangeKey) return;
    _cloudHistoryRangeKey = key;
    _cloudHistoryLoading = true;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      // Bounded read (newest first, capped) and cached per range by the
      // service, so long periods like "All" stay quota-cheap.
      final result = await CloudHistoryService.instance
          .fetchHistory(range.start, range.end);
      if (!mounted) return;
      setState(() {
        _cloudHistorySales = result.sales;
        _cloudHistoryTruncated = result.truncated;
        _cloudHistoryLoading = false;
      });
    });
  }

  Widget _buildCloudHistoryBanner() {
    final onSalesOrStaff = const {_tabSales, _tabInvoices, _tabStaff}
        .contains(_tabController.index);
    if (!onSalesOrStaff) return const SizedBox.shrink();
    if (_cloudHistoryLoading) {
      return Container(
        width: double.infinity,
        color: Theme.of(context).colorScheme.surfaceContainerHighest,
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        child: const Row(
          children: [
            SizedBox(
              width: 16,
              height: 16,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
            SizedBox(width: 12),
            Text('Loading archived sales from the cloud…'),
          ],
        ),
      );
    }
    if (_cloudHistorySales.isNotEmpty) {
      return Container(
        width: double.infinity,
        color: Theme.of(context).colorScheme.surfaceContainerHighest,
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
        child: Row(
          children: [
            const Icon(Icons.cloud_done_outlined, size: 16),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                _cloudHistoryTruncated
                    ? 'Including the latest ${_cloudHistorySales.length} '
                        'archived sales from the cloud. Older sales in this '
                        'period are not loaded.'
                    : 'Including ${_cloudHistorySales.length} archived '
                        'sale(s) from the cloud for this period.',
                style: const TextStyle(fontSize: 12),
              ),
            ),
          ],
        ),
      );
    }
    return const SizedBox.shrink();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: _isSearching
            ? AppSearchField(
                controller: _searchController,
                hintText: _searchHintForTab(_tabController.index),
                onChanged: (value) {
                  setState(() => _searchQuery = value);
                },
              )
            : const Text('Reports',
                style: TextStyle(fontWeight: FontWeight.w600)),
        bottom: TabBar(
          controller: _tabController,
          onTap: _handleTabTap,
          labelColor: Theme.of(context).colorScheme.primary,
          unselectedLabelColor: Colors.grey,
          indicatorColor: Theme.of(context).colorScheme.primary,
          isScrollable: true,
          tabAlignment: TabAlignment.start,
          tabs: const [
            Tab(text: 'Sales'),
            Tab(text: 'Invoices'),
            Tab(text: 'Inventory'),
            Tab(text: 'Staff'),
            Tab(text: 'Sync'),
          ],
        ),
        actions: [
          IconButton(
            tooltip: _isSearching ? 'Close search' : 'Search reports',
            icon: Icon(_isSearching ? Icons.close : Icons.search),
            onPressed: _toggleSearch,
          ),
          PopupMenuButton<String>(
            initialValue: _selectedPeriod,
            onSelected: _handlePeriodSelection,
            itemBuilder: (context) => [
              const PopupMenuItem(value: 'Today', child: Text('Today')),
              const PopupMenuItem(value: 'This Week', child: Text('This Week')),
              const PopupMenuItem(
                  value: 'This Month', child: Text('This Month')),
              const PopupMenuItem(value: 'This Year', child: Text('This Year')),
              const PopupMenuItem(
                value: 'Custom',
                child: Text('Custom Date/Time'),
              ),
            ],
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16.0),
              child: Row(
                children: [
                  Text(_selectedPeriod,
                      style: const TextStyle(fontWeight: FontWeight.w500)),
                  const Icon(Icons.arrow_drop_down),
                ],
              ),
            ),
          ),
        ],
      ),
      body: Column(
        children: [
          _buildFilterStrip(),
          _buildCloudHistoryBanner(),
          Expanded(
            child: TabBarView(
              controller: _tabController,
              physics: const NeverScrollableScrollPhysics(),
              children: [
                _buildSalesTab(),
                _buildInvoicesTab(),
                _buildInventoryTab(),
                _buildStaffTab(),
                _buildSyncTab(),
              ],
            ),
          ),
        ],
      ),
    );
  }

  void _toggleSearch() {
    setState(() {
      _isSearching = !_isSearching;
      if (!_isSearching) {
        _searchController.clear();
        _searchQuery = '';
      }
    });
  }

  String _searchHintForTab(int index) {
    switch (index) {
      case _tabSales:
        return 'Search sales, products, payment, expenses';
      case _tabInvoices:
        return 'Search invoices, customers, products';
      case _tabInventory:
        return 'Search inventory, categories, variances';
      case _tabStaff:
        return 'Search employees';
      case _tabSync:
        return 'Search sync actions, devices';
      default:
        return 'Search...';
    }
  }

  Widget _buildSalesTab() {
    final salesAsync = ref.watch(salesProvider);
    final productsAsync = ref.watch(productsProvider);
    final expensesAsync = ref.watch(expensesProvider);

    return salesAsync.when(
      data: (allSales) {
        final products = productsAsync.maybeWhen(
          data: (items) => items,
          orElse: () => const <Product>[],
        );
        final allExpenses = expensesAsync.maybeWhen(
          data: (items) => items,
          orElse: () => const <Expense>[],
        );
        final range = _getPeriodRange(_selectedPeriod);
        _maybeLoadCloudHistory(range, allSales);
        final periodSales = _filterSalesByRange(_mergeCloud(allSales), range);
        final filteredSales =
            _filterSalesByQueryAndChips(periodSales, products);
        final periodExpenses = _filterExpensesByRange(allExpenses, range);
        final filteredExpenses = _filterExpensesByQuery(periodExpenses);
        final metrics = _calculateSalesMetrics(filteredSales, products);
        final totalExpenses = filteredExpenses.fold<double>(
            0.0, (sum, expense) => sum + expense.amount);
        final incomeMinusExpenses = metrics.recordedSales - totalExpenses;
        final balance = metrics.grossProfit - totalExpenses;
        final chartSpots = _buildRevenueSeries(filteredSales, range);
        final productStats = _buildProductStats(filteredSales);
        final productSummaryEntries = productStats.entries.toList()
          ..sort((a, b) => b.value.revenue.compareTo(a.value.revenue));
        final topByUnits = productStats.entries.toList()
          ..sort((a, b) => b.value.units.compareTo(a.value.units));
        final paymentEntries = metrics.paymentBreakdown.entries.toList()
          ..sort((a, b) => b.value.total.compareTo(a.value.total));
        final totalProductsSold = productSummaryEntries.length;

        final hasSales = filteredSales.isNotEmpty;
        final hasCostData = metrics.costedItems > 0;
        final hasMissingCost = metrics.missingCostItems > 0;
        final isCostLoading = productsAsync.isLoading;
        final hasCostError = productsAsync.hasError;
        final isExpenseLoading = expensesAsync.isLoading;
        final hasExpenseError = expensesAsync.hasError;

        String costSubtitle = '';
        Color? costSubtitleColor;
        if (hasCostError) {
          costSubtitle = 'Cost data unavailable';
          costSubtitleColor = Colors.red;
        } else if (isCostLoading && !hasCostData) {
          costSubtitle = 'Cost data loading';
          costSubtitleColor = Colors.orange[700];
        } else if (hasMissingCost) {
          costSubtitle =
              'Missing cost: ${_formatCount(metrics.missingCostItems)} items';
          costSubtitleColor = Colors.orange[700];
        }

        String profitSubtitle = '';
        Color? profitSubtitleColor;
        if (hasCostError) {
          profitSubtitle = 'Cost data unavailable';
          profitSubtitleColor = Colors.red;
        } else if (isCostLoading && !hasCostData) {
          profitSubtitle = 'Cost data loading';
          profitSubtitleColor = Colors.orange[700];
        } else if (hasMissingCost) {
          profitSubtitle = 'Partial cost';
          profitSubtitleColor = Colors.orange[700];
        }

        String expenseSubtitle = '';
        Color? expenseSubtitleColor;
        if (hasExpenseError) {
          expenseSubtitle = 'Expense data unavailable';
          expenseSubtitleColor = Colors.red;
        } else if (isExpenseLoading && filteredExpenses.isEmpty) {
          expenseSubtitle = 'Expense data loading';
          expenseSubtitleColor = Colors.orange[700];
        } else if (filteredExpenses.isNotEmpty) {
          expenseSubtitle = '${_formatCount(filteredExpenses.length)} entries';
          expenseSubtitleColor = Colors.grey[600];
        }

        String balanceSubtitle = '';
        Color? balanceSubtitleColor;
        if (hasCostError) {
          balanceSubtitle = 'Cost data unavailable';
          balanceSubtitleColor = Colors.red;
        } else if (isCostLoading && !hasCostData) {
          balanceSubtitle = 'Cost data loading';
          balanceSubtitleColor = Colors.orange[700];
        } else if (hasMissingCost) {
          balanceSubtitle = 'Partial cost';
          balanceSubtitleColor = Colors.orange[700];
        } else if (hasExpenseError) {
          balanceSubtitle = 'Expense data unavailable';
          balanceSubtitleColor = Colors.red;
        } else {
          balanceSubtitle = 'Profit - Expenses';
          balanceSubtitleColor = Colors.grey[600];
        }

        if (hasSales && _chartController.status == AnimationStatus.dismissed) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) {
              _chartController.forward(from: 0);
            }
          });
        }

        return SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _buildSummaryCards([
                _SummaryData(
                  'Income',
                  _formatCurrency(metrics.recordedSales),
                  'Gross sales',
                  subtitleColor: Colors.grey[600],
                ),
                _SummaryData('Orders', _formatCount(metrics.orders), ''),
                _SummaryData(
                  'Items Sold',
                  _formatCount(metrics.itemsSold),
                  totalProductsSold > 0
                      ? '${_formatCount(totalProductsSold)} products'
                      : '',
                  subtitleColor: Colors.grey[600],
                ),
              ]),
              const SizedBox(height: 12),
              _buildSummaryCards([
                _SummaryData(
                  'Net Sales',
                  _formatCurrency(metrics.netSales),
                  metrics.adjustments.abs() > 0.01
                      ? 'Adj: ${_formatSignedCurrency(metrics.adjustments)}'
                      : '',
                ),
                _SummaryData(
                    'Discounts', _formatCurrency(metrics.discounts), ''),
                _SummaryData(
                  'Income - Expenses',
                  _formatCurrency(incomeMinusExpenses),
                  '',
                ),
              ]),
              const SizedBox(height: 12),
              _buildSummaryCards([
                _SummaryData(
                  'COGS',
                  hasCostData ? _formatCurrency(metrics.cogs) : 'N/A',
                  costSubtitle,
                  subtitleColor: costSubtitleColor,
                ),
                _SummaryData(
                  'Profit',
                  hasCostData ? _formatCurrency(metrics.grossProfit) : 'N/A',
                  profitSubtitle,
                  subtitleColor: profitSubtitleColor,
                ),
                _SummaryData(
                  'Margin',
                  hasCostData && metrics.netSales > 0
                      ? _formatPercent(metrics.grossMargin)
                      : 'N/A',
                  '',
                ),
              ]),
              const SizedBox(height: 12),
              _buildSummaryCards([
                _SummaryData(
                  'Expenses',
                  _formatCurrency(totalExpenses),
                  expenseSubtitle,
                  subtitleColor: expenseSubtitleColor,
                ),
                _SummaryData(
                  'Balance',
                  hasCostData ? _formatCurrency(balance) : 'N/A',
                  balanceSubtitle,
                  subtitleColor: balanceSubtitleColor,
                ),
                _SummaryData(
                  'Expense Entries',
                  _formatCount(filteredExpenses.length),
                  _periodLabel(_selectedPeriod),
                  subtitleColor: Colors.grey[600],
                ),
              ]),
              const SizedBox(height: 10),
              Text(
                'Formula: Income - Cost = Profit, Profit - Expenses = Balance',
                style: TextStyle(
                  fontSize: 12,
                  color: Colors.grey[700],
                  fontWeight: FontWeight.w500,
                ),
              ),
              const SizedBox(height: 24),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  const Text(
                    'Expense Tracking',
                    style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
                  ),
                  TextButton.icon(
                    onPressed: _showAddExpenseDialog,
                    icon: const Icon(Icons.add),
                    label: const Text('Add Expense'),
                  ),
                ],
              ),
              if (hasExpenseError)
                const Text('Failed to load expenses')
              else if (filteredExpenses.isEmpty)
                Text(
                  allExpenses.isEmpty
                      ? 'No expenses added yet'
                      : 'No expenses for ${_periodLabel(_selectedPeriod)}',
                )
              else ...[
                const SizedBox(height: 12),
                ...filteredExpenses.map(_buildExpenseRow),
              ],
              const SizedBox(height: 28),
              if (!hasSales)
                const Text('No sales data for this period')
              else ...[
                Text(
                  'Revenue Trend (${_periodLabel(_selectedPeriod)})',
                  style: const TextStyle(
                      fontSize: 16, fontWeight: FontWeight.bold),
                ),
                const SizedBox(height: 16),
                SizedBox(
                  height: 220,
                  child: AnimatedBuilder(
                    animation: _chartAnimation,
                    builder: (context, child) {
                      final animatedSpots = chartSpots
                          .map((spot) =>
                              FlSpot(spot.x, spot.y * _chartAnimation.value))
                          .toList();
                      return LineChart(
                        LineChartData(
                          gridData: const FlGridData(show: false),
                          titlesData: const FlTitlesData(show: false),
                          borderData: FlBorderData(show: false),
                          lineBarsData: [
                            LineChartBarData(
                              spots: animatedSpots,
                              isCurved: true,
                              color: Theme.of(context).colorScheme.primary,
                              barWidth: 2.5,
                              dotData: const FlDotData(show: false),
                              belowBarData: BarAreaData(
                                show: true,
                                color: Theme.of(context)
                                    .colorScheme
                                    .primary
                                    .withValues(alpha: 0.08),
                              ),
                            ),
                          ],
                        ),
                      );
                    },
                  ),
                ),
                const SizedBox(height: 28),
                const Text('Payment Methods',
                    style:
                        TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
                const SizedBox(height: 16),
                if (paymentEntries.isEmpty)
                  const Text('No payment data available')
                else
                  ...paymentEntries.map((entry) {
                    final share = metrics.recordedSales > 0
                        ? entry.value.total / metrics.recordedSales
                        : 0.0;
                    return _buildListRow(
                      entry.key,
                      _formatCurrency(entry.value.total),
                      '${_formatCount(entry.value.count)} sales | ${_formatPercent(share)}',
                    );
                  }),
                const SizedBox(height: 28),
                const Text('Top Products by Revenue',
                    style:
                        TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
                const SizedBox(height: 6),
                Text(
                  '${_formatCount(totalProductsSold)} products | ${_formatCount(metrics.itemsSold)} units',
                  style: TextStyle(color: Colors.grey[600], fontSize: 12),
                ),
                const SizedBox(height: 16),
                if (productSummaryEntries.isEmpty)
                  const Text('No sales data available')
                else
                  ...productSummaryEntries.map((entry) {
                    return _buildListRow(
                      entry.key,
                      _formatCurrency(entry.value.revenue),
                      '${_formatCount(entry.value.units)} units',
                    );
                  }),
                const SizedBox(height: 20),
                const Text('Top Products by Units',
                    style:
                        TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
                const SizedBox(height: 16),
                if (topByUnits.isEmpty)
                  const Text('No sales data available')
                else
                  ...topByUnits.map((entry) {
                    return _buildListRow(
                      entry.key,
                      _formatCount(entry.value.units),
                      'Revenue: ${_formatCurrency(entry.value.revenue)}',
                    );
                  }),
              ],
            ],
          ),
        );
      },
      loading: () => const Center(child: CircularProgressIndicator()),
      error: (err, stack) => Center(child: Text('Error: $err')),
    );
  }

  bool _invoicesUnpaidOnly = false;

  /// Every sale in the selected period as an invoice: number, customer,
  /// total and what is paid or still due. Uses the Sales chips and search.
  Widget _buildInvoicesTab() {
    final salesAsync = ref.watch(salesProvider);
    final products = ref.watch(productsProvider).maybeWhen(
          data: (items) => items,
          orElse: () => const <Product>[],
        );
    return salesAsync.when(
      skipLoadingOnReload: true,
      skipLoadingOnRefresh: true,
      loading: () => const Center(child: CircularProgressIndicator()),
      error: (error, _) => Center(child: Text('Error: $error')),
      data: (allSales) {
        final range = _getPeriodRange(_selectedPeriod);
        _maybeLoadCloudHistory(range, allSales);
        final periodSales = _filterSalesByRange(_mergeCloud(allSales), range);
        final invoices = _filterSalesByQueryAndChips(periodSales, products)
            .where((s) => !_invoicesUnpaidOnly || !s.isPaidInFull)
            .toList()
          ..sort((a, b) => b.createdAt.compareTo(a.createdAt));
        final total = invoices.fold<double>(0, (sum, s) => sum + s.total);
        final paid = invoices.fold<double>(
            0, (sum, s) => sum + (s.amountPaid < s.total ? s.amountPaid : s.total));
        final due = invoices.fold<double>(0, (sum, s) => sum + s.amountDue);
        final extras = context.appExtras;

        return ListView.separated(
          padding: const EdgeInsets.only(bottom: AppTokens.space4),
          itemCount: invoices.length + 1,
          separatorBuilder: (_, index) => index == 0
              ? const SizedBox.shrink()
              : Divider(height: 1, color: extras.border),
          itemBuilder: (context, index) {
            if (index == 0) {
              return Padding(
                padding: const EdgeInsets.all(AppTokens.space3),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        _invoiceStat('Invoices', _formatCount(invoices.length)),
                        const SizedBox(width: AppTokens.space2),
                        _invoiceStat('Total', _formatCurrency(total)),
                        const SizedBox(width: AppTokens.space2),
                        _invoiceStat('Paid', _formatCurrency(paid)),
                        const SizedBox(width: AppTokens.space2),
                        _invoiceStat('Due', _formatCurrency(due),
                            color: due > 0 ? extras.danger : null),
                      ],
                    ),
                    const SizedBox(height: AppTokens.space2),
                    FilterChip(
                      label: const Text('Unpaid only'),
                      selected: _invoicesUnpaidOnly,
                      onSelected: (value) =>
                          setState(() => _invoicesUnpaidOnly = value),
                    ),
                    if (invoices.isEmpty)
                      Padding(
                        padding: const EdgeInsets.only(top: AppTokens.space4),
                        child: Center(
                          child: Text(
                            'No invoices in this period.',
                            style: TextStyle(color: extras.muted),
                          ),
                        ),
                      ),
                  ],
                ),
              );
            }
            return _invoiceTile(invoices[index - 1]);
          },
        );
      },
    );
  }

  Widget _invoiceStat(String label, String value, {Color? color}) {
    final extras = context.appExtras;
    return Expanded(
      child: Container(
        padding: const EdgeInsets.all(AppTokens.space2),
        decoration: BoxDecoration(
          color: extras.panel,
          borderRadius: BorderRadius.circular(AppTokens.radiusM),
          border: Border.all(color: extras.border, width: AppTokens.border),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(label, style: TextStyle(color: extras.muted, fontSize: 11)),
            const SizedBox(height: 2),
            FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerLeft,
              child: Text(
                value,
                style: TextStyle(
                  fontWeight: FontWeight.w600,
                  fontSize: 14,
                  color: color,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  static String invoiceNumber(Sale sale) {
    final compact = sale.id.replaceAll('-', '');
    return (compact.length > 8 ? compact.substring(0, 8) : compact)
        .toUpperCase();
  }

  Widget _invoiceTile(Sale sale) {
    final extras = context.appExtras;
    final customer = sale.customerNameSnapshot?.trim();
    final lines = sale.items.length;
    final when = DateFormat('d MMM, HH:mm').format(sale.createdAt);
    return ListTile(
      title: Text(
        'Invoice #${invoiceNumber(sale)}'
        '${customer != null && customer.isNotEmpty ? ' · $customer' : ''}',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: const TextStyle(fontWeight: FontWeight.w600),
      ),
      subtitle: Text(
        '$when · $lines item${lines == 1 ? '' : 's'} · ${sale.paymentMethod}',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(color: extras.muted, fontSize: 12),
      ),
      trailing: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          Text(_formatCurrency(sale.total),
              style: const TextStyle(fontWeight: FontWeight.w600)),
          Text(
            sale.isPaidInFull
                ? 'Paid'
                : 'Due ${_formatCurrency(sale.amountDue)}',
            style: TextStyle(
              fontSize: 12,
              color: sale.isPaidInFull ? extras.success : extras.danger,
            ),
          ),
        ],
      ),
      onTap: () async {
        final allowed = await PinProtection.requirePinIfNeeded(
          context,
          isRequired: () => PinService().isPinRequired(PinKeys.viewSalesHistory),
          title: 'Sales History',
          subtitle: 'Enter PIN to view invoice',
        );
        if (!allowed || !mounted) return;
        await Navigator.of(context).push(MaterialPageRoute(
          builder: (_) => ReceiptPreviewPage(sale: sale),
        ));
      },
    );
  }

  Widget _buildInventoryTab() {
    final productsAsync = ref.watch(productsProvider);
    final varianceMovementsAsync = ref.watch(inventoryVariancesProvider);

    return productsAsync.when(
      data: (allProducts) {
        final products = _filterProductsByQueryAndChips(allProducts);
        final totalProducts = products.length;
        final totalUnits = products.fold<int>(0, (sum, p) => sum + p.stock);
        final lowStockItems =
            products.where((p) => StockLevels.isLow(p.stock)).toList();
        final outOfStockItems = products.where((p) => p.stock == 0).toList();
        final retailValue =
            products.fold<double>(0.0, (sum, p) => sum + (p.price * p.stock));
        double costValue = 0.0;
        int costedUnits = 0;
        int missingCostUnits = 0;
        for (var product in products) {
          if (product.costPrice != null) {
            costValue += product.costPrice! * product.stock;
            costedUnits += product.stock;
          } else if (product.stock > 0) {
            missingCostUnits += product.stock;
          }
        }
        final hasCostData = costedUnits > 0;

        // Calculate stock distribution by category
        final categoryStock = <String, int>{};
        for (var product in products) {
          final category = product.category ?? 'Uncategorized';
          categoryStock[category] =
              (categoryStock[category] ?? 0) + product.stock;
        }

        final totalStock =
            categoryStock.values.fold<int>(0, (sum, val) => sum + val);
        final categoryEntries = categoryStock.entries.toList()
          ..sort((a, b) => b.value.compareTo(a.value));
        final palette = [
          Theme.of(context).colorScheme.primary,
          Colors.blue.shade300,
          Colors.orange.shade300,
          Colors.green.shade300,
          Colors.purple.shade300,
          Colors.teal.shade300,
          Colors.grey.shade400,
        ];
        final sections = <PieChartSectionData>[];
        for (var i = 0; i < categoryEntries.length; i++) {
          final entry = categoryEntries[i];
          final percentage =
              totalStock > 0 ? (entry.value / totalStock * 100) : 0.0;
          final color = palette[i % palette.length];
          sections.add(
            PieChartSectionData(
              color: color,
              value: percentage,
              title: '${percentage.toStringAsFixed(0)}%',
              radius: 50,
              titleStyle: TextStyle(
                color: i == 0 ? Colors.white : Colors.black,
                fontSize: 12,
              ),
            ),
          );
        }

        final topValueProducts = [...products]
          ..sort((a, b) => (b.price * b.stock).compareTo(a.price * a.stock));
        final range = _getPeriodRange(_selectedPeriod);
        final allPeriodVariances = varianceMovementsAsync.maybeWhen(
          data: (movements) => movements.where((movement) {
            return !movement.createdAt.isBefore(range.start) &&
                !movement.createdAt.isAfter(range.end);
          }).toList(),
          orElse: () => const <InventoryMovement>[],
        );
        final periodVariances =
            _filterVariancesByQueryAndChips(allPeriodVariances);
        final varianceStats = InventoryVarianceStats.fromMovements(
          periodVariances,
        );
        final topVarianceProducts = <String, int>{};
        for (final movement in periodVariances) {
          topVarianceProducts[movement.productName] =
              (topVarianceProducts[movement.productName] ?? 0) +
                  movement.delta.abs();
        }
        final sortedVarianceProducts = topVarianceProducts.entries.toList()
          ..sort((a, b) => b.value.compareTo(a.value));

        return SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _buildSummaryCards([
                _SummaryData('Products', _formatCount(totalProducts), ''),
                _SummaryData('Total Units', _formatCount(totalUnits), ''),
                _SummaryData('Low Stock', _formatCount(lowStockItems.length),
                    lowStockItems.isNotEmpty ? 'Alert' : ''),
              ]),
              const SizedBox(height: 12),
              _buildSummaryCards([
                _SummaryData(
                    'Out of Stock',
                    _formatCount(outOfStockItems.length),
                    outOfStockItems.isNotEmpty ? 'Alert' : ''),
                _SummaryData('Retail Value', _formatCurrency(retailValue), ''),
                _SummaryData(
                  'Cost Value',
                  hasCostData ? _formatCurrency(costValue) : 'N/A',
                  missingCostUnits > 0
                      ? 'Missing cost: ${_formatCount(missingCostUnits)} units'
                      : '',
                  subtitleColor:
                      missingCostUnits > 0 ? Colors.orange[700] : null,
                ),
              ]),
              const SizedBox(height: 12),
              _buildSummaryCards([
                _SummaryData(
                  'Variances',
                  _formatCount(varianceStats.totalLogs),
                  _periodLabel(_selectedPeriod),
                  subtitleColor: Colors.grey[600],
                ),
                _SummaryData(
                  'Variance Net',
                  '${varianceStats.netUnits > 0 ? '+' : ''}${_formatCount(varianceStats.netUnits)}',
                  'In: +${_formatCount(varianceStats.unitsAdded)} | Out: -${_formatCount(varianceStats.unitsRemoved)}',
                  subtitleColor: varianceStats.netUnits < 0
                      ? Colors.red[700]
                      : Colors.grey[600],
                ),
                _SummaryData(
                  'Variance Cost',
                  _formatCurrency(varianceStats.costImpact),
                  'Retail: ${_formatCurrency(varianceStats.retailImpact)}',
                  subtitleColor: Colors.grey[600],
                ),
              ]),
              const SizedBox(height: 32),
              const Text('Stock Distribution by Category',
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
              const SizedBox(height: 16),
              SizedBox(
                height: 200,
                child: sections.isEmpty
                    ? const Center(child: Text('No inventory data'))
                    : PieChart(
                        PieChartData(
                          sectionsSpace: 0,
                          centerSpaceRadius: 40,
                          sections: sections,
                        ),
                      ),
              ),
              const SizedBox(height: 32),
              const Text('Top Stock Value',
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
              const SizedBox(height: 16),
              if (topValueProducts.isEmpty)
                const Text('No inventory data')
              else
                ...topValueProducts.take(5).map((product) {
                  final value = product.price * product.stock;
                  return _buildListRow(
                    product.name,
                    _formatCurrency(value),
                    '${_formatCount(product.stock)} units',
                  );
                }),
              const SizedBox(height: 32),
              const Text('Recent Variances',
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
              const SizedBox(height: 16),
              if (periodVariances.isEmpty)
                const Text('No variance records for this period')
              else
                ...periodVariances.take(5).map((movement) {
                  final sign = movement.delta > 0 ? '+' : '';
                  final subtitle =
                      '${_formatVarianceReason(movement.reason)} | Stock ${movement.stockBefore} -> ${movement.stockAfter}';
                  return _buildListRow(
                    movement.productName,
                    movement.delta == 0
                        ? '0 units'
                        : '$sign${_formatCount(movement.delta)} units',
                    subtitle,
                  );
                }),
              if (sortedVarianceProducts.isNotEmpty) ...[
                const SizedBox(height: 20),
                const Text('Top Variance Products',
                    style:
                        TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
                const SizedBox(height: 16),
                ...sortedVarianceProducts.take(5).map((entry) {
                  return _buildListRow(
                    entry.key,
                    '${_formatCount(entry.value)} units',
                    'Absolute movement from variances',
                  );
                }),
              ],
              const SizedBox(height: 32),
              const Text('Low Stock Alerts',
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
              const SizedBox(height: 16),
              if (lowStockItems.isEmpty)
                const Text('No low stock items')
              else
                ...lowStockItems.take(5).map((product) {
                  return _buildListRow(
                    product.name,
                    '${_formatCount(product.stock)} left',
                    product.stock <= StockLevels.lowThreshold ~/ 2 ? 'Reorder' : 'Low',
                  );
                }),
              if (outOfStockItems.isNotEmpty) ...[
                const SizedBox(height: 32),
                const Text('Out of Stock',
                    style:
                        TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
                const SizedBox(height: 16),
                ...outOfStockItems.take(5).map((product) {
                  return _buildListRow(
                    product.name,
                    '0 units',
                    'Restock',
                  );
                }),
              ],
            ],
          ),
        );
      },
      loading: () => const Center(child: CircularProgressIndicator()),
      error: (err, stack) => Center(child: Text('Error: $err')),
    );
  }

  Widget _buildStaffTab() {
    final salesAsync = ref.watch(salesProvider);

    return salesAsync.when(
      data: (allSales) {
        final range = _getPeriodRange(_selectedPeriod);
        _maybeLoadCloudHistory(range, allSales);
        final periodSales = _filterSalesByRange(_mergeCloud(allSales), range);
        final filteredSales = _normalizedQuery.isEmpty
            ? periodSales
            : periodSales.where((sale) {
                return _matchesQuery([
                  sale.employeeId,
                ]);
              }).toList();
        final employeeStats = <String, _EmployeePerformance>{};
        double totalRevenue = 0.0;
        for (var sale in filteredSales) {
          final saleTotal = _saleCalculatedTotal(sale);
          totalRevenue += saleTotal;
          final stats = employeeStats.putIfAbsent(
              sale.employeeId, () => _EmployeePerformance());
          stats.revenue += saleTotal;
          stats.orders += 1;
        }

        final sortedByRevenue = employeeStats.entries.toList()
          ..sort((a, b) => b.value.revenue.compareTo(a.value.revenue));
        final sortedByOrders = employeeStats.entries.toList()
          ..sort((a, b) => b.value.orders.compareTo(a.value.orders));

        final topSeller =
            sortedByRevenue.isNotEmpty ? sortedByRevenue.first : null;
        final mostOrders =
            sortedByOrders.isNotEmpty ? sortedByOrders.first : null;
        final activeStaff = employeeStats.length;
        final totalSales = filteredSales.length;
        final avgOrder = totalSales > 0 ? totalRevenue / totalSales : 0.0;

        return SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _buildSummaryCards([
                _SummaryData('Active Staff', _formatCount(activeStaff), ''),
                _SummaryData('Total Sales', _formatCount(totalSales), ''),
                _SummaryData('Revenue', _formatCurrency(totalRevenue), ''),
              ]),
              const SizedBox(height: 12),
              _buildSummaryCards([
                _SummaryData('Avg. Order',
                    totalSales > 0 ? _formatCurrency(avgOrder) : 'N/A', ''),
                _SummaryData(
                    'Top Seller',
                    topSeller != null ? topSeller.key : 'N/A',
                    topSeller != null
                        ? _formatCurrency(topSeller.value.revenue)
                        : ''),
                _SummaryData(
                    'Most Orders',
                    mostOrders != null ? mostOrders.key : 'N/A',
                    mostOrders != null
                        ? '${_formatCount(mostOrders.value.orders)} orders'
                        : ''),
              ]),
              const SizedBox(height: 32),
              const Text('Performance',
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
              const SizedBox(height: 16),
              if (sortedByRevenue.isEmpty)
                const Text('No sales data available')
              else
                ...sortedByRevenue.take(5).map((entry) {
                  final employeeName = entry.key;
                  final revenue = entry.value.revenue;
                  final count = entry.value.orders;
                  final share = totalRevenue > 0 ? revenue / totalRevenue : 0.0;
                  return _buildListRow(
                    employeeName,
                    _formatCurrency(revenue),
                    '${_formatCount(count)} orders | ${_formatPercent(share)}',
                  );
                }),
            ],
          ),
        );
      },
      loading: () => const Center(child: CircularProgressIndicator()),
      error: (err, stack) => Center(child: Text('Error: $err')),
    );
  }

  Widget _buildSyncTab() {
    return AnimatedBuilder(
      animation: _lanSyncService,
      builder: (context, _) {
        final extras = context.appExtras;
        final allActions = _lanSyncService.actions.reversed.toList();
        final filteredActions = _filterSyncActions(allActions);

        return SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'Sync Actions',
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
              ),
              const SizedBox(height: 6),
              Text(
                'Shared LAN activity. Use the filter strip to narrow by device or period.',
                style: TextStyle(color: Colors.grey[600], fontSize: 12),
              ),
              const SizedBox(height: 10),
              Text(
                '${filteredActions.length} action(s)',
                style: TextStyle(
                  color: Colors.grey[700],
                  fontSize: 12,
                ),
              ),
              const SizedBox(height: 10),
              if (filteredActions.isEmpty)
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(AppTokens.space2),
                  decoration: BoxDecoration(
                    color: extras.panel,
                    borderRadius: BorderRadius.circular(AppTokens.radiusM),
                    border:
                        Border.all(color: extras.border, width: AppTokens.border),
                  ),
                  child: Text(
                    'No sync actions match the selected filters.',
                    style: TextStyle(color: Colors.grey[600]),
                  ),
                )
              else
                ...filteredActions.take(200).map(
                      (action) => Container(
                        margin: const EdgeInsets.only(bottom: 10),
                        padding: const EdgeInsets.all(AppTokens.space2),
                        decoration: BoxDecoration(
                          color: extras.panel,
                          borderRadius: BorderRadius.circular(AppTokens.radiusM),
                          border: Border.all(
                              color: extras.border, width: AppTokens.border),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              action.message,
                              style:
                                  const TextStyle(fontWeight: FontWeight.w500),
                            ),
                            const SizedBox(height: 4),
                            Text(
                              '${action.deviceName} | ${_formatSyncActionTimestamp(action.timestamp)}',
                              style: TextStyle(
                                color: Colors.grey[600],
                                fontSize: 12,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
            ],
          ),
        );
      },
    );
  }

  Future<void> _handleTabTap(int index) async {
    final previousIndex = _tabController.index;
    if (index == previousIndex) {
      return;
    }

    bool allowed = true;
    if (index == _tabSales || index == _tabInvoices) {
      allowed = await PinProtection.requirePinIfNeeded(
        context,
        isRequired: () => PinService().isPinRequired(PinKeys.viewFinancialReports),
        title: 'Financial Reports',
        subtitle: 'Enter PIN to view financial reports',
      );
    } else if (index == _tabInventory) {
      allowed = await PinProtection.requirePinIfNeeded(
        context,
        isRequired: () => PinService().isPinRequired(PinKeys.viewInventoryReports),
        title: 'Inventory Reports',
        subtitle: 'Enter PIN to view inventory reports',
      );
    }

    if (!allowed && mounted) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          _tabController.index = previousIndex;
        }
      });
    }
  }

  Future<void> _handlePeriodSelection(String value) async {
    if (value == 'Custom') {
      final range = await _pickCustomDateTimeRange();
      if (!mounted || range == null) {
        return;
      }
      setState(() {
        _selectedPeriod = 'Custom';
        _customDateTimeRange = range;
      });
      _chartController.reset();
      return;
    }

    setState(() {
      _selectedPeriod = value;
    });
    _chartController.reset();
  }

  Future<DateTimeRange?> _pickCustomDateTimeRange() async {
    final now = DateTime.now();
    final existingRange = _customDateTimeRange;
    final initialStart =
        existingRange?.start ?? DateTime(now.year, now.month, now.day);
    final initialEnd = existingRange?.end ?? now;

    final startDate = await showDatePicker(
      context: context,
      initialDate: initialStart,
      firstDate: DateTime(2000, 1, 1),
      lastDate: DateTime(2100, 12, 31),
      helpText: 'Select Start Date',
    );
    if (!mounted || startDate == null) {
      return null;
    }

    final startTime = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(initialStart),
      helpText: 'Select Start Time',
    );
    if (!mounted || startTime == null) {
      return null;
    }

    final startDateTime = DateTime(
      startDate.year,
      startDate.month,
      startDate.day,
      startTime.hour,
      startTime.minute,
    );

    final normalizedInitialEnd =
        initialEnd.isBefore(startDateTime) ? startDateTime : initialEnd;
    final endDate = await showDatePicker(
      context: context,
      initialDate: normalizedInitialEnd,
      firstDate: DateTime(2000, 1, 1),
      lastDate: DateTime(2100, 12, 31),
      helpText: 'Select End Date',
    );
    if (!mounted || endDate == null) {
      return null;
    }

    final endTime = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(normalizedInitialEnd),
      helpText: 'Select End Time',
    );
    if (!mounted || endTime == null) {
      return null;
    }

    final endDateTime = DateTime(
      endDate.year,
      endDate.month,
      endDate.day,
      endTime.hour,
      endTime.minute,
    );

    if (endDateTime.isBefore(startDateTime)) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('End date/time must be after start date/time'),
          backgroundColor: Colors.red,
        ),
      );
      return null;
    }

    return DateTimeRange(start: startDateTime, end: endDateTime);
  }

  DateTimeRange _getPeriodRange(String period) {
    final now = DateTime.now();
    final startOfToday = DateTime(now.year, now.month, now.day);
    final endOfToday = DateTime(now.year, now.month, now.day, 23, 59, 59, 999);

    switch (period) {
      case 'Today':
        return DateTimeRange(start: startOfToday, end: endOfToday);
      case 'This Week':
        final start = startOfToday.subtract(const Duration(days: 6));
        return DateTimeRange(start: start, end: endOfToday);
      case 'This Month':
        final start = DateTime(now.year, now.month, 1);
        final nextMonth = now.month == 12
            ? DateTime(now.year + 1, 1, 1)
            : DateTime(now.year, now.month + 1, 1);
        final end = nextMonth.subtract(const Duration(milliseconds: 1));
        return DateTimeRange(start: start, end: end);
      case 'Custom':
        return _customDateTimeRange ??
            DateTimeRange(start: startOfToday, end: endOfToday);
      case 'This Year':
      default:
        final start = DateTime(now.year, 1, 1);
        final end = DateTime(now.year + 1, 1, 1)
            .subtract(const Duration(milliseconds: 1));
        return DateTimeRange(start: start, end: end);
    }
  }

  List<Sale> _filterSalesByRange(List<Sale> sales, DateTimeRange range) {
    return sales.where((sale) {
      return !sale.createdAt.isBefore(range.start) &&
          !sale.createdAt.isAfter(range.end);
    }).toList();
  }

  List<Expense> _filterExpensesByRange(
      List<Expense> expenses, DateTimeRange range) {
    return expenses.where((expense) {
      return !expense.createdAt.isBefore(range.start) &&
          !expense.createdAt.isAfter(range.end);
    }).toList();
  }

  String get _normalizedQuery => _searchQuery.trim().toLowerCase();

  bool _matchesQuery(Iterable<String?> haystacks) {
    final q = _normalizedQuery;
    if (q.isEmpty) {
      return true;
    }
    for (final h in haystacks) {
      if (h == null) continue;
      if (h.toLowerCase().contains(q)) {
        return true;
      }
    }
    return false;
  }

  List<Sale> _filterSalesByQueryAndChips(
      List<Sale> sales, List<Product> products) {
    final productById = {for (final p in products) p.id: p};
    final payment = _salesPaymentFilter;
    final category = _salesCategoryFilter;
    return sales.where((sale) {
      if (payment != null &&
          (sale.paymentMethod.isEmpty ? 'Unknown' : sale.paymentMethod) !=
              payment) {
        return false;
      }
      if (category != null) {
        final hasCategory = sale.items.any((item) {
          final cat = productById[item.productId]?.category ?? 'Uncategorized';
          return cat == category;
        });
        if (!hasCategory) {
          return false;
        }
      }
      if (_normalizedQuery.isEmpty) {
        return true;
      }
      final haystacks = <String?>[
        sale.id,
        sale.paymentMethod,
        sale.employeeId,
        sale.total.toStringAsFixed(2),
      ];
      for (final item in sale.items) {
        haystacks.add(item.productName);
        haystacks.add(item.productId);
      }
      return _matchesQuery(haystacks);
    }).toList();
  }

  List<Product> _filterProductsByQueryAndChips(List<Product> products) {
    final category = _invCategoryFilter;
    return products.where((p) {
      if (category != null && (p.category ?? 'Uncategorized') != category) {
        return false;
      }
      switch (_invStockState) {
        case _StockState.all:
          break;
        case _StockState.low:
          if (!StockLevels.isLow(p.stock)) return false;
          break;
        case _StockState.outOfStock:
          if (p.stock != 0) return false;
          break;
      }
      return _matchesQuery([
        p.name,
        p.category,
        p.barcode,
        p.sku,
        p.description,
        p.supplier,
      ]);
    }).toList();
  }

  List<InventoryMovement> _filterVariancesByQueryAndChips(
      List<InventoryMovement> movements) {
    final reasonFilter = _invVarianceReasonFilter;
    return movements.where((m) {
      if (reasonFilter != null && m.reason != reasonFilter) {
        return false;
      }
      return _matchesQuery([
        m.productName,
        _formatVarianceReason(m.reason),
        m.reason,
      ]);
    }).toList();
  }

  List<Expense> _filterExpensesByQuery(List<Expense> expenses) {
    if (_normalizedQuery.isEmpty) return expenses;
    return expenses.where((e) {
      return _matchesQuery([
        e.title,
        e.note,
        e.amount.toStringAsFixed(2),
      ]);
    }).toList();
  }

  List<LanSyncAction> _filterSyncActions(List<LanSyncAction> actions) {
    return actions.where((action) {
      if (_selectedSyncDeviceFilter != _allDevicesFilter &&
          action.deviceId != _selectedSyncDeviceFilter) {
        return false;
      }
      if (!_matchesSyncTimeRange(action.timestamp, _selectedSyncTimeRange)) {
        return false;
      }
      return _matchesQuery([action.message, action.deviceName]);
    }).toList();
  }

  bool get _hasActiveSalesFilter =>
      _salesPaymentFilter != null || _salesCategoryFilter != null;

  bool get _hasActiveInventoryFilter =>
      _invCategoryFilter != null ||
      _invStockState != _StockState.all ||
      _invVarianceReasonFilter != null;

  bool get _hasActiveSyncFilter =>
      _selectedSyncDeviceFilter != _allDevicesFilter ||
      _selectedSyncTimeRange != SyncActionTimeRange.today;

  bool _hasActiveFilter(int tabIndex) {
    switch (tabIndex) {
      case _tabSales:
      case _tabInvoices:
        return _hasActiveSalesFilter;
      case _tabInventory:
        return _hasActiveInventoryFilter;
      case _tabSync:
        return _hasActiveSyncFilter;
      default:
        return false;
    }
  }

  Widget _buildFilterStrip() {
    final extras = context.appExtras;
    final theme = Theme.of(context);
    final tabIndex = _tabController.index;
    final chips = _buildChipsForTab(tabIndex);

    if (chips.isEmpty) {
      return const SizedBox.shrink();
    }

    final showReset = _hasActiveFilter(tabIndex);

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(
        horizontal: AppTokens.space3,
        vertical: AppTokens.space2,
      ),
      decoration: BoxDecoration(
        color: extras.panel,
        border: Border(
          bottom: BorderSide(color: extras.border, width: AppTokens.border),
        ),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Expanded(
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  for (var i = 0; i < chips.length; i++) ...[
                    chips[i],
                    if (i < chips.length - 1)
                      const SizedBox(width: AppTokens.space2),
                  ],
                ],
              ),
            ),
          ),
          if (showReset) ...[
            const SizedBox(width: AppTokens.space2),
            TextButton(
              onPressed: _resetFiltersForActiveTab,
              style: TextButton.styleFrom(
                padding: const EdgeInsets.symmetric(horizontal: 8),
                minimumSize: const Size(0, 32),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              child: Text(
                'Reset',
                style: theme.textTheme.labelMedium?.copyWith(
                  color: theme.colorScheme.primary,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  List<Widget> _buildChipsForTab(int tabIndex) {
    switch (tabIndex) {
      case _tabSales:
      case _tabInvoices:
        return _buildSalesFilterChips();
      case _tabInventory:
        return _buildInventoryFilterChips();
      case _tabStaff:
        return const <Widget>[];
      case _tabSync:
        return _buildSyncFilterChips();
      default:
        return const <Widget>[];
    }
  }

  List<Widget> _buildSalesFilterChips() {
    final sales = ref.watch(salesProvider).maybeWhen(
          data: (items) => items,
          orElse: () => const <Sale>[],
        );
    final products = ref.watch(productsProvider).maybeWhen(
          data: (items) => items,
          orElse: () => const <Product>[],
        );
    final productById = {for (final p in products) p.id: p};

    final payments = <String>{};
    for (final sale in sales) {
      payments.add(sale.paymentMethod.isEmpty ? 'Unknown' : sale.paymentMethod);
    }
    final categories = <String>{};
    for (final sale in sales) {
      for (final item in sale.items) {
        final cat = productById[item.productId]?.category ?? 'Uncategorized';
        categories.add(cat);
      }
    }

    final sortedPayments = payments.toList()..sort();
    final sortedCategories = categories.toList()..sort();

    final chips = <Widget>[];
    if (sortedPayments.isNotEmpty) {
      chips.add(_buildFilterMenuChip(
        label: 'Payment',
        value: _salesPaymentFilter,
        options: sortedPayments,
        onSelected: (v) => setState(() => _salesPaymentFilter = v),
      ));
    }
    if (sortedCategories.isNotEmpty) {
      chips.add(_buildFilterMenuChip(
        label: 'Category',
        value: _salesCategoryFilter,
        options: sortedCategories,
        onSelected: (v) => setState(() => _salesCategoryFilter = v),
      ));
    }
    return chips;
  }

  List<Widget> _buildInventoryFilterChips() {
    final products = ref.watch(productsProvider).maybeWhen(
          data: (items) => items,
          orElse: () => const <Product>[],
        );
    final movements = ref.watch(inventoryVariancesProvider).maybeWhen(
          data: (items) => items,
          orElse: () => const <InventoryMovement>[],
        );
    final categories = <String>{};
    for (final p in products) {
      categories.add(p.category ?? 'Uncategorized');
    }
    final sortedCategories = categories.toList()..sort();

    final reasons = <String>{};
    for (final m in movements) {
      reasons.add(m.reason);
    }
    final sortedReasons = reasons.toList()..sort();

    final chips = <Widget>[];
    if (sortedCategories.isNotEmpty) {
      chips.add(_buildFilterMenuChip(
        label: 'Category',
        value: _invCategoryFilter,
        options: sortedCategories,
        onSelected: (v) => setState(() => _invCategoryFilter = v),
      ));
    }

    chips.add(_buildFilterMenuChip<_StockState>(
      label: 'Stock',
      value: _invStockState == _StockState.all ? null : _invStockState,
      options: const [_StockState.low, _StockState.outOfStock],
      displayLabel: _stockStateLabel,
      onSelected: (v) => setState(
          () => _invStockState = v ?? _StockState.all),
    ));

    if (sortedReasons.isNotEmpty) {
      chips.add(_buildFilterMenuChip(
        label: 'Variance',
        value: _invVarianceReasonFilter,
        options: sortedReasons,
        displayLabel: _formatVarianceReason,
        onSelected: (v) => setState(() => _invVarianceReasonFilter = v),
      ));
    }
    return chips;
  }

  List<Widget> _buildSyncFilterChips() {
    final actions = _lanSyncService.actions.reversed.toList();
    final deviceFilters = _buildSyncDeviceFilters(actions);
    final selectedDeviceId = deviceFilters.any(
      (filter) => filter.id == _selectedSyncDeviceFilter,
    )
        ? _selectedSyncDeviceFilter
        : _allDevicesFilter;

    final deviceOptions = deviceFilters
        .where((f) => f.id != _allDevicesFilter)
        .map((f) => f.id)
        .toList();
    final labels = {
      for (final f in deviceFilters) f.id: f.label,
    };

    return [
      _buildFilterMenuChip<String>(
        label: 'Device',
        value: selectedDeviceId == _allDevicesFilter ? null : selectedDeviceId,
        options: deviceOptions,
        displayLabel: (id) => labels[id] ?? id,
        onSelected: (v) => setState(
            () => _selectedSyncDeviceFilter = v ?? _allDevicesFilter),
      ),
      _buildFilterMenuChip<SyncActionTimeRange>(
        label: 'Period',
        value: _selectedSyncTimeRange == SyncActionTimeRange.today
            ? null
            : _selectedSyncTimeRange,
        options: SyncActionTimeRange.values
            .where((v) => v != SyncActionTimeRange.today)
            .toList(),
        displayLabel: _syncTimeRangeLabel,
        onSelected: (v) => setState(() =>
            _selectedSyncTimeRange = v ?? SyncActionTimeRange.today),
      ),
    ];
  }

  Widget _buildFilterMenuChip<T>({
    required String label,
    required T? value,
    required List<T> options,
    String Function(T)? displayLabel,
    required ValueChanged<T?> onSelected,
  }) {
    String labelFor(T v) => displayLabel?.call(v) ?? v.toString();
    final isActive = value != null;
    final chipLabel =
        isActive ? '$label: ${labelFor(value as T)}' : label;

    return Builder(
      builder: (chipContext) {
        return FilterChip(
          label: Text(chipLabel),
          selected: isActive,
          showCheckmark: false,
          avatar: isActive ? null : const Icon(Icons.filter_list, size: 16),
          deleteIcon: isActive ? const Icon(Icons.close, size: 16) : null,
          onDeleted: isActive ? () => onSelected(null) : null,
          onSelected: (_) async {
            final box = chipContext.findRenderObject() as RenderBox?;
            final overlay = Overlay.of(chipContext)
                .context
                .findRenderObject() as RenderBox?;
            if (box == null || overlay == null) return;
            final topLeft =
                box.localToGlobal(Offset(0, box.size.height), ancestor: overlay);
            final bottomRight = box.localToGlobal(
              box.size.bottomRight(Offset.zero),
              ancestor: overlay,
            );
            final position = RelativeRect.fromLTRB(
              topLeft.dx,
              topLeft.dy,
              overlay.size.width - bottomRight.dx,
              overlay.size.height - bottomRight.dy,
            );
            final result = await showMenu<_MenuResult<T>>(
              context: chipContext,
              position: position,
              items: [
                PopupMenuItem<_MenuResult<T>>(
                  value: _MenuResult<T>.clear(),
                  child: Text('All ${label.toLowerCase()}'),
                ),
                const PopupMenuDivider(),
                for (final option in options)
                  PopupMenuItem<_MenuResult<T>>(
                    value: _MenuResult<T>.value(option),
                    child: Text(labelFor(option)),
                  ),
              ],
            );
            if (result == null) return;
            onSelected(result.value);
          },
        );
      },
    );
  }

  String _stockStateLabel(_StockState state) {
    switch (state) {
      case _StockState.all:
        return 'All';
      case _StockState.low:
        return 'Low';
      case _StockState.outOfStock:
        return 'Out of stock';
    }
  }

  void _resetFiltersForActiveTab() {
    setState(() {
      switch (_tabController.index) {
        case _tabSales:
        case _tabInvoices:
          _salesPaymentFilter = null;
          _salesCategoryFilter = null;
          break;
        case _tabInventory:
          _invCategoryFilter = null;
          _invStockState = _StockState.all;
          _invVarianceReasonFilter = null;
          break;
        case _tabSync:
          _selectedSyncDeviceFilter = _allDevicesFilter;
          _selectedSyncTimeRange = SyncActionTimeRange.today;
          break;
      }
    });
  }

  List<FlSpot> _buildRevenueSeries(List<Sale> sales, DateTimeRange range) {
    if (range.start.year == range.end.year &&
        range.start.month == range.end.month &&
        range.start.day == range.end.day) {
      return List.generate(24, (i) {
        final hourStart =
            DateTime(range.start.year, range.start.month, range.start.day, i);
        final hourEnd = hourStart.add(const Duration(hours: 1));
        final revenue = sales.where((sale) {
          return !sale.createdAt.isBefore(hourStart) &&
              sale.createdAt.isBefore(hourEnd);
        }).fold<double>(0.0, (sum, sale) => sum + _saleCalculatedTotal(sale));
        return FlSpot(i.toDouble(), revenue);
      });
    }

    final dayCount = range.end.difference(range.start).inDays + 1;
    if (dayCount <= 31) {
      return List.generate(dayCount, (i) {
        final day = range.start.add(Duration(days: i));
        final dayStart = DateTime(day.year, day.month, day.day);
        final dayEnd = DateTime(day.year, day.month, day.day, 23, 59, 59, 999);
        final revenue = sales.where((sale) {
          return !sale.createdAt.isBefore(dayStart) &&
              !sale.createdAt.isAfter(dayEnd);
        }).fold<double>(0.0, (sum, sale) => sum + _saleCalculatedTotal(sale));
        return FlSpot(i.toDouble(), revenue);
      });
    }

    return List.generate(12, (i) {
      final monthStart = DateTime(range.start.year, i + 1, 1);
      final monthEnd = i == 11
          ? DateTime(range.start.year + 1, 1, 1)
              .subtract(const Duration(milliseconds: 1))
          : DateTime(range.start.year, i + 2, 1)
              .subtract(const Duration(milliseconds: 1));
      final revenue = sales.where((sale) {
        return !sale.createdAt.isBefore(monthStart) &&
            !sale.createdAt.isAfter(monthEnd);
      }).fold<double>(0.0, (sum, sale) => sum + _saleCalculatedTotal(sale));
      return FlSpot(i.toDouble(), revenue);
    });
  }

  String _periodLabel(String period) {
    switch (period) {
      case 'Today':
        return 'Today';
      case 'This Week':
        return 'Last 7 Days';
      case 'This Month':
        return 'This Month';
      case 'Custom':
        return 'Custom Range';
      case 'This Year':
      default:
        return 'This Year';
    }
  }

  List<_SyncDeviceFilter> _buildSyncDeviceFilters(List<LanSyncAction> actions) {
    final map = <String, String>{};
    for (final action in actions) {
      if (action.deviceId.trim().isEmpty) {
        continue;
      }
      map[action.deviceId] = action.deviceName;
    }

    return [
      const _SyncDeviceFilter(id: _allDevicesFilter, label: 'All devices'),
      ...map.entries
          .map(
            (entry) => _SyncDeviceFilter(
              id: entry.key,
              label: entry.value,
            ),
          )
          .toList()
        ..sort((a, b) => a.label.compareTo(b.label)),
    ];
  }

  bool _matchesSyncTimeRange(DateTime timestamp, SyncActionTimeRange range) {
    if (range == SyncActionTimeRange.allTime) {
      return true;
    }
    final now = DateTime.now();
    switch (range) {
      case SyncActionTimeRange.today:
        return timestamp.year == now.year &&
            timestamp.month == now.month &&
            timestamp.day == now.day;
      case SyncActionTimeRange.thisWeek:
        final today = DateTime(now.year, now.month, now.day);
        final weekStart = today.subtract(Duration(days: now.weekday - 1));
        final weekEnd = weekStart.add(const Duration(days: 7));
        return !timestamp.isBefore(weekStart) && timestamp.isBefore(weekEnd);
      case SyncActionTimeRange.thisMonth:
        return timestamp.year == now.year && timestamp.month == now.month;
      case SyncActionTimeRange.thisYear:
        return timestamp.year == now.year;
      case SyncActionTimeRange.allTime:
        return true;
    }
  }

  String _syncTimeRangeLabel(SyncActionTimeRange range) {
    switch (range) {
      case SyncActionTimeRange.today:
        return 'Today';
      case SyncActionTimeRange.thisWeek:
        return 'This week';
      case SyncActionTimeRange.thisMonth:
        return 'This month';
      case SyncActionTimeRange.thisYear:
        return 'This year';
      case SyncActionTimeRange.allTime:
        return 'All time';
    }
  }

  String _formatSyncActionTimestamp(DateTime timestamp) {
    return DateFormat('MMM d, yyyy h:mm a').format(timestamp);
  }

  String _formatVarianceReason(String reason) {
    if (!InventoryMovement.isVarianceReason(reason)) {
      return reason;
    }

    final code =
        reason.substring(InventoryMovement.varianceReasonPrefix.length);
    switch (code) {
      case 'count':
        return 'Cycle Count';
      case 'damage':
        return 'Damage';
      case 'theft':
        return 'Theft';
      case 'expired':
        return 'Expired';
      case 'found':
        return 'Found Stock';
      case 'correction':
        return 'Correction';
      case 'other':
        return 'Other';
      default:
        return code
            .split('_')
            .map((word) => word.isEmpty
                ? word
                : '${word[0].toUpperCase()}${word.substring(1)}')
            .join(' ');
    }
  }

  double _saleCalculatedTotal(Sale sale) {
    return sale.items.fold<double>(0.0, (sum, item) => sum + item.subtotal);
  }

  _SalesMetrics _calculateSalesMetrics(
      List<Sale> sales, List<Product> products) {
    final productById = {for (final product in products) product.id: product};
    double recordedSales = 0.0;
    double discounts = 0.0;
    double netSales = 0.0;
    double cogs = 0.0;
    int itemsSold = 0;
    int missingCostItems = 0;
    int costedItems = 0;
    final paymentBreakdown = <String, _PaymentMetrics>{};

    for (final sale in sales) {
      recordedSales += sale.total;
      final saleNet = _saleCalculatedTotal(sale);
      netSales += saleNet;

      final method =
          sale.paymentMethod.isNotEmpty ? sale.paymentMethod : 'Unknown';
      final existing = paymentBreakdown[method];
      if (existing == null) {
        paymentBreakdown[method] = _PaymentMetrics(total: sale.total, count: 1);
      } else {
        paymentBreakdown[method] = _PaymentMetrics(
          total: existing.total + sale.total,
          count: existing.count + 1,
        );
      }

      for (final item in sale.items) {
        final baseUnits = item.baseUnitsSold;
        final itemDiscount = (item.discount ?? 0) * item.quantity;
        discounts += itemDiscount;
        itemsSold += baseUnits;

        final product = productById[item.productId];
        final costPrice = product?.costPrice;
        if (costPrice != null) {
          cogs += costPrice * baseUnits;
          costedItems += baseUnits;
        } else {
          missingCostItems += baseUnits;
        }
      }
    }

    final orders = sales.length;
    final avgOrder = orders > 0 ? netSales / orders : 0.0;
    final adjustments = recordedSales - netSales;
    final grossProfit = netSales - cogs;
    final grossMargin = netSales > 0 ? grossProfit / netSales : 0.0;

    return _SalesMetrics(
      recordedSales: recordedSales,
      discounts: discounts,
      netSales: netSales,
      adjustments: adjustments,
      orders: orders,
      itemsSold: itemsSold,
      avgOrder: avgOrder,
      cogs: cogs,
      grossProfit: grossProfit,
      grossMargin: grossMargin,
      missingCostItems: missingCostItems,
      costedItems: costedItems,
      paymentBreakdown: paymentBreakdown,
    );
  }

  Map<String, _ProductPerformance> _buildProductStats(List<Sale> sales) {
    final stats = <String, _ProductPerformance>{};
    for (final sale in sales) {
      for (final item in sale.items) {
        final entry =
            stats.putIfAbsent(item.productName, () => _ProductPerformance());
        entry.units += item.baseUnitsSold;
        entry.revenue += item.subtotal;
      }
    }
    return stats;
  }

  Future<void> _showAddExpenseDialog() async {
    final titleController = TextEditingController();
    final amountController = TextEditingController();
    final noteController = TextEditingController();

    await showDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Add Expense'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: titleController,
                decoration: InputDecoration(
                  labelText: 'Expense Title',
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(8),
                  ),
                  contentPadding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 16),
                ),
                textCapitalization: TextCapitalization.words,
              ),
              const SizedBox(height: 12),
              TextField(
                controller: amountController,
                decoration: InputDecoration(
                  labelText: 'Amount',
                  prefixText: '\$',
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(8),
                  ),
                  contentPadding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 16),
                ),
                keyboardType:
                    const TextInputType.numberWithOptions(decimal: true),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: noteController,
                decoration: InputDecoration(
                  labelText: 'Note (Optional)',
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(8),
                  ),
                  contentPadding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 16),
                ),
                maxLines: 2,
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel', style: TextStyle(color: Colors.grey)),
          ),
          TextButton(
            onPressed: () async {
              final title = titleController.text.trim();
              final amount = double.tryParse(amountController.text.trim());
              final note = noteController.text.trim();

              if (title.isEmpty || amount == null || amount <= 0) {
                if (context.mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(
                      content: Text('Enter a valid title and amount'),
                      backgroundColor: Colors.red,
                    ),
                  );
                }
                return;
              }

              final expense = Expense(
                id: 'exp_${_uuid.v4()}',
                title: title,
                amount: amount,
                note: note.isEmpty ? null : note,
              );

              final repository = ref.read(expenseRepositoryProvider);
              final success = await repository.insertExpense(expense);

              if (!context.mounted) {
                return;
              }

              Navigator.pop(context);
              if (success) {
                ref.invalidate(expensesProvider);
                DataSyncTriggers.trigger(reason: 'expense_added');
              }
              if (!context.mounted) {
                return;
              }
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(
                  content:
                      Text(success ? 'Expense added' : 'Failed to add expense'),
                  backgroundColor: success ? Colors.green : Colors.red,
                ),
              );
            },
            child: Text(
              'Save',
              style: TextStyle(
                fontWeight: FontWeight.bold,
                color: Theme.of(context).colorScheme.primary,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _confirmDeleteExpense(Expense expense) async {
    await showDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Delete Expense'),
        content: Text('Delete "${expense.title}"?'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel', style: TextStyle(color: Colors.grey)),
          ),
          TextButton(
            onPressed: () async {
              final repository = ref.read(expenseRepositoryProvider);
              final success = await repository.deleteExpense(expense.id);

              if (!context.mounted) {
                return;
              }

              Navigator.pop(context);
              if (success) {
                ref.invalidate(expensesProvider);
                DataSyncTriggers.trigger(reason: 'expense_deleted');
              }
              if (!context.mounted) {
                return;
              }
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(
                  content: Text(
                      success ? 'Expense deleted' : 'Failed to delete expense'),
                  backgroundColor: success ? Colors.green : Colors.red,
                ),
              );
            },
            child: const Text('Delete', style: TextStyle(color: Colors.red)),
          ),
        ],
      ),
    );
  }

  Widget _buildExpenseRow(Expense expense) {
    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: Colors.grey[200]!),
      ),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  expense.title,
                  style: const TextStyle(fontWeight: FontWeight.w500),
                ),
                if (expense.note != null && expense.note!.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Text(
                      expense.note!,
                      style: TextStyle(color: Colors.grey[500], fontSize: 12),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                const SizedBox(height: 2),
                Text(
                  DateFormat('MMM d, y | h:mm a').format(expense.createdAt),
                  style: TextStyle(color: Colors.grey[500], fontSize: 11),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          Text(
            _formatCurrency(expense.amount),
            style: const TextStyle(
              fontWeight: FontWeight.bold,
              color: Colors.red,
            ),
          ),
          const SizedBox(width: 4),
          IconButton(
            tooltip: 'Delete expense',
            onPressed: () => _confirmDeleteExpense(expense),
            icon: const Icon(Icons.delete_outline, color: Colors.red),
          ),
        ],
      ),
    );
  }

  Widget _buildSummaryCards(List<_SummaryData> data) {
    final theme = Theme.of(context);
    final extras = context.appExtras;
    return Row(
      children: data.map((item) {
        return Expanded(
          child: Container(
            margin: const EdgeInsets.symmetric(horizontal: 4),
            padding: const EdgeInsets.symmetric(
                horizontal: AppTokens.space3, vertical: AppTokens.space2),
            decoration: BoxDecoration(
              color: extras.panel,
              border: Border.all(color: extras.border, width: AppTokens.border),
              borderRadius: BorderRadius.circular(AppTokens.radiusM),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(item.title, style: theme.textTheme.labelSmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                )),
                const SizedBox(height: 6),
                Text(item.value,
                    style: theme.textTheme.titleMedium,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis),
                if (item.subtitle.isNotEmpty) ...[
                  const SizedBox(height: 2),
                  Text(
                    item.subtitle,
                    style: theme.textTheme.labelSmall?.copyWith(
                      fontSize: 10,
                      color: item.subtitleColor ??
                          (item.subtitle.contains('-') ||
                                  item.subtitle == 'Alert'
                              ? extras.danger
                              : extras.success),
                    ),
                  ),
                ],
              ],
            ),
          ),
        );
      }).toList(),
    );
  }

  Widget _buildListRow(String title, String value, String subtitle) {
    final theme = Theme.of(context);
    final extras = context.appExtras;
    return Container(
      margin: const EdgeInsets.only(bottom: AppTokens.space2),
      padding: const EdgeInsets.all(AppTokens.space2),
      decoration: BoxDecoration(
        color: extras.panel,
        borderRadius: BorderRadius.circular(AppTokens.radiusM),
        border: Border.all(color: extras.border, width: AppTokens.border),
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, style: theme.textTheme.bodyMedium),
                if (subtitle.isNotEmpty)
                  Text(subtitle, style: theme.textTheme.bodySmall),
              ],
            ),
          ),
          const SizedBox(width: 12),
          Text(value, style: theme.textTheme.titleSmall),
        ],
      ),
    );
  }

  String _formatCurrency(double value) {
    return _currencyFormat.format(value);
  }

  String _formatSignedCurrency(double value) {
    final sign = value >= 0 ? '+' : '-';
    return '$sign${_formatCurrency(value.abs())}';
  }

  String _formatCount(num value) {
    return _countFormat.format(value);
  }

  String _formatPercent(double value) {
    return '${(value * 100).toStringAsFixed(1)}%';
  }
}

class _SummaryData {
  final String title;
  final String value;
  final String subtitle;
  final Color? subtitleColor;

  _SummaryData(this.title, this.value, this.subtitle, {this.subtitleColor});
}

class _SyncDeviceFilter {
  final String id;
  final String label;

  const _SyncDeviceFilter({
    required this.id,
    required this.label,
  });
}

class _MenuResult<T> {
  final T? value;
  const _MenuResult._(this.value);
  factory _MenuResult.value(T v) => _MenuResult<T>._(v);
  factory _MenuResult.clear() => _MenuResult<T>._(null);
}

class _SalesMetrics {
  final double recordedSales;
  final double discounts;
  final double netSales;
  final double adjustments;
  final int orders;
  final int itemsSold;
  final double avgOrder;
  final double cogs;
  final double grossProfit;
  final double grossMargin;
  final int missingCostItems;
  final int costedItems;
  final Map<String, _PaymentMetrics> paymentBreakdown;

  _SalesMetrics({
    required this.recordedSales,
    required this.discounts,
    required this.netSales,
    required this.adjustments,
    required this.orders,
    required this.itemsSold,
    required this.avgOrder,
    required this.cogs,
    required this.grossProfit,
    required this.grossMargin,
    required this.missingCostItems,
    required this.costedItems,
    required this.paymentBreakdown,
  });
}

class _PaymentMetrics {
  final double total;
  final int count;

  _PaymentMetrics({required this.total, required this.count});
}

class _ProductPerformance {
  int units = 0;
  double revenue = 0.0;
}

class _EmployeePerformance {
  int orders = 0;
  double revenue = 0.0;
}
