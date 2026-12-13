import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';

import '../../../helpers/pin_protection.dart';
import '../../../models/inventory_movement.dart';
import '../../../services/pin_service.dart';
import '../../../services/report_period.dart';
import '../../../services/report_query.dart';
import '../../design_system/app_theme_extensions.dart';
import '../../design_system/app_tokens.dart';
import '../../design_system/widgets/app_search_field.dart';
import 'inventory_report_tab.dart';
import 'invoices_report_tab.dart';
import 'report_providers.dart';
import 'report_widgets.dart';
import 'sales_report_tab.dart';
import 'staff_report_tab.dart';

/// Which PIN feature protects a Reports tab.
enum _ReportLock { financial, inventory }

/// Reports: Sales, Invoices, Inventory and Staff tabs over one period.
///
/// Each tab is its own widget watching its own derived provider (see
/// `report_providers.dart`), so only the visible tab computes, and only
/// when its inputs change. Tabs showing money (Sales, Invoices, Staff)
/// need the "Financial reports" PIN and Inventory the "Inventory reports"
/// PIN: a protected tab shows nothing until the PIN check has run and a
/// locked view until it is entered; an unlock lasts while the page is
/// open.
class ReportsPage extends ConsumerStatefulWidget {
  const ReportsPage({super.key});

  static const int tabSales = 0;
  static const int tabInvoices = 1;
  static const int tabInventory = 2;
  static const int tabStaff = 3;

  @override
  ConsumerState<ReportsPage> createState() => _ReportsPageState();
}

class _ReportsPageState extends ConsumerState<ReportsPage>
    with SingleTickerProviderStateMixin {
  late final TabController _tabController;
  final TextEditingController _searchController = TextEditingController();
  bool _isSearching = false;

  /// Absent until the PIN requirements are known.
  final Map<_ReportLock, bool> _unlocked = {};
  bool _prompting = false;

  @override
  void initState() {
    super.initState();
    _tabController = TabController(length: 4, vsync: this);
    _tabController.addListener(_onTabChanged);
    _resolveLocks();
  }

  @override
  void dispose() {
    _tabController.removeListener(_onTabChanged);
    _tabController.dispose();
    _searchController.dispose();
    super.dispose();
  }

  // -------------------------------------------------------------------------
  // PIN gate
  // -------------------------------------------------------------------------

  static _ReportLock _lockFor(int tab) => tab == ReportsPage.tabInventory
      ? _ReportLock.inventory
      : _ReportLock.financial;

  static String _pinKey(_ReportLock lock) => lock == _ReportLock.inventory
      ? PinKeys.viewInventoryReports
      : PinKeys.viewFinancialReports;

  static String _lockTitle(_ReportLock lock) =>
      lock == _ReportLock.inventory ? 'Inventory reports' : 'Financial reports';

  Future<void> _resolveLocks() async {
    final pin = PinService();
    final pinSet = await pin.isPinSet();
    final resolved = <_ReportLock, bool>{};
    for (final lock in _ReportLock.values) {
      resolved[lock] = !pinSet || !await pin.isPinRequired(_pinKey(lock));
    }
    if (!mounted) return;
    setState(() => _unlocked.addAll(resolved));
    _promptIfLocked();
  }

  void _onTabChanged() {
    if (_tabController.indexIsChanging) return;
    if (mounted) setState(() {});
    _promptIfLocked();
  }

  bool? _isUnlocked(int tab) => _unlocked[_lockFor(tab)];

  void _promptIfLocked() {
    final lock = _lockFor(_tabController.index);
    if (_unlocked[lock] == false) _unlock(lock);
  }

  Future<void> _unlock(_ReportLock lock) async {
    if (_prompting) return;
    _prompting = true;
    try {
      final ok = await PinProtection.requirePinIfNeeded(
        context,
        isRequired: () => PinService().isPinRequired(_pinKey(lock)),
        title: _lockTitle(lock),
        subtitle: 'Enter PIN to view ${_lockTitle(lock).toLowerCase()}',
      );
      if (ok && mounted) setState(() => _unlocked[lock] = true);
    } finally {
      _prompting = false;
    }
  }

  Widget _gated(int tab, Widget child) {
    final state = _isUnlocked(tab);
    if (state == null) return const SizedBox.shrink();
    if (!state) {
      final lock = _lockFor(tab);
      return ReportLockedView(
        title: _lockTitle(lock),
        onUnlock: () => _unlock(lock),
      );
    }
    return child;
  }

  // -------------------------------------------------------------------------
  // App bar actions
  // -------------------------------------------------------------------------

  void _updateFilters(ReportFilters Function(ReportFilters f) change) =>
      ref.read(reportFiltersProvider.notifier).update(change);

  void _toggleSearch() {
    setState(() {
      _isSearching = !_isSearching;
      if (!_isSearching) {
        _searchController.clear();
        _updateFilters((f) => f.copyWith(query: ''));
      }
    });
  }

  String _searchHint(int index) {
    switch (index) {
      case ReportsPage.tabSales:
        return 'Search sales, products, payment, expenses';
      case ReportsPage.tabInvoices:
        return 'Search invoices, customers, products';
      case ReportsPage.tabInventory:
        return 'Search inventory, categories, variances';
      case ReportsPage.tabStaff:
        return 'Search staff';
      default:
        return 'Search...';
    }
  }

  Future<void> _selectPeriod(ReportPeriod period) async {
    if (period != ReportPeriod.custom) {
      _updateFilters((f) => f.copyWith(period: period));
      return;
    }
    final range = await _pickCustomRange();
    if (range == null || !mounted) return;
    _updateFilters(
        (f) => f.copyWith(period: ReportPeriod.custom, customRange: range));
  }

  Future<DateTimeRange?> _pickCustomRange() async {
    final now = DateTime.now();
    final existing = ref.read(reportFiltersProvider).customRange;
    final initialStart =
        existing?.start ?? DateTime(now.year, now.month, now.day);
    final initialEnd = existing == null
        ? now
        : existing.end.subtract(const Duration(minutes: 1));

    final startDate = await showDatePicker(
      context: context,
      initialDate: initialStart,
      firstDate: DateTime(2000, 1, 1),
      lastDate: DateTime(2100, 12, 31),
      helpText: 'Start date',
    );
    if (!mounted || startDate == null) return null;
    final startTime = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(initialStart),
      helpText: 'Start time',
    );
    if (!mounted || startTime == null) return null;
    final start = DateTime(startDate.year, startDate.month, startDate.day,
        startTime.hour, startTime.minute);

    final endInitial = initialEnd.isBefore(start) ? start : initialEnd;
    final endDate = await showDatePicker(
      context: context,
      initialDate: endInitial,
      firstDate: DateTime(2000, 1, 1),
      lastDate: DateTime(2100, 12, 31),
      helpText: 'End date',
    );
    if (!mounted || endDate == null) return null;
    final endTime = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(endInitial),
      helpText: 'End time',
    );
    if (!mounted || endTime == null) return null;
    final end = DateTime(
        endDate.year, endDate.month, endDate.day, endTime.hour, endTime.minute);

    if (end.isBefore(start)) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
        content: Text('The end must be after the start.'),
      ));
      return null;
    }
    return ReportPeriod.customRange(start, end);
  }

  String _periodLabel(ReportFilters f) {
    final custom = f.customRange;
    if (f.period != ReportPeriod.custom || custom == null) {
      return f.period.label;
    }
    final fmt = DateFormat('d MMM');
    final last = custom.end.subtract(const Duration(minutes: 1));
    final sameDay = custom.start.year == last.year &&
        custom.start.month == last.month &&
        custom.start.day == last.day;
    return sameDay
        ? fmt.format(custom.start)
        : '${fmt.format(custom.start)} - ${fmt.format(last)}';
  }

  // -------------------------------------------------------------------------
  // Build
  // -------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final filters = ref.watch(reportFiltersProvider);
    final tab = _tabController.index;
    final unlocked = _isUnlocked(tab) == true;
    return Scaffold(
      appBar: AppBar(
        title: _isSearching
            ? AppSearchField(
                controller: _searchController,
                hintText: _searchHint(tab),
                onChanged: (value) =>
                    _updateFilters((f) => f.copyWith(query: value)),
              )
            : const Text('Reports',
                style: TextStyle(fontWeight: FontWeight.w600)),
        bottom: TabBar(
          controller: _tabController,
          isScrollable: true,
          tabAlignment: TabAlignment.start,
          tabs: const [
            Tab(text: 'Sales'),
            Tab(text: 'Invoices'),
            Tab(text: 'Inventory'),
            Tab(text: 'Staff'),
          ],
        ),
        actions: [
          IconButton(
            tooltip: _isSearching ? 'Close search' : 'Search reports',
            icon: Icon(_isSearching ? Icons.close : Icons.search),
            onPressed: _toggleSearch,
          ),
          PopupMenuButton<ReportPeriod>(
            initialValue: filters.period,
            onSelected: _selectPeriod,
            itemBuilder: (context) => [
              for (final p in ReportPeriod.values)
                PopupMenuItem(
                  value: p,
                  child: Text(p == ReportPeriod.custom
                      ? 'Custom date and time...'
                      : p.label),
                ),
            ],
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: AppTokens.space3),
              child: Row(
                children: [
                  Text(_periodLabel(filters),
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
          if (unlocked) _FilterStrip(tab: tab),
          if (unlocked && tab != ReportsPage.tabInventory)
            const _ArchiveBanner(),
          Expanded(
            child: TabBarView(
              controller: _tabController,
              physics: const NeverScrollableScrollPhysics(),
              children: [
                _gated(ReportsPage.tabSales, const SalesReportTab()),
                _gated(ReportsPage.tabInvoices, const InvoicesReportTab()),
                _gated(ReportsPage.tabInventory, const InventoryReportTab()),
                _gated(ReportsPage.tabStaff, const StaffReportTab()),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// Chips for the active tab (Sales / Invoices: payment and category;
/// Inventory: category, stock state and variance reason).
class _FilterStrip extends ConsumerWidget {
  const _FilterStrip({required this.tab});

  final int tab;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final filters = ref.watch(reportFiltersProvider);
    final notifier = ref.read(reportFiltersProvider.notifier);
    final chips = <Widget>[];
    var showReset = false;

    if (tab == ReportsPage.tabSales || tab == ReportsPage.tabInvoices) {
      final options = ref.watch(salesChipOptionsProvider);
      showReset = filters.hasSalesChips;
      if (options.payments.isNotEmpty) {
        chips.add(_FilterMenuChip<String>(
          label: 'Payment',
          value: filters.salesPayment,
          options: options.payments,
          onSelected: (v) =>
              notifier.update((f) => f.copyWith(salesPayment: v)),
        ));
      }
      if (options.categories.isNotEmpty) {
        chips.add(_FilterMenuChip<String>(
          label: 'Category',
          value: filters.salesCategory,
          options: options.categories,
          onSelected: (v) =>
              notifier.update((f) => f.copyWith(salesCategory: v)),
        ));
      }
    } else if (tab == ReportsPage.tabInventory) {
      final options = ref.watch(inventoryChipOptionsProvider);
      showReset = filters.hasInventoryChips;
      if (options.categories.isNotEmpty) {
        chips.add(_FilterMenuChip<String>(
          label: 'Category',
          value: filters.invCategory,
          options: options.categories,
          onSelected: (v) => notifier.update((f) => f.copyWith(invCategory: v)),
        ));
      }
      chips.add(_FilterMenuChip<StockStateFilter>(
        label: 'Stock',
        value: filters.invStockState == StockStateFilter.all
            ? null
            : filters.invStockState,
        options: const [StockStateFilter.low, StockStateFilter.outOfStock],
        displayLabel: (s) => s == StockStateFilter.low ? 'Low' : 'Out of stock',
        onSelected: (v) => notifier.update(
            (f) => f.copyWith(invStockState: v ?? StockStateFilter.all)),
      ));
      if (options.reasons.isNotEmpty) {
        chips.add(_FilterMenuChip<String>(
          label: 'Variance',
          value: filters.invVarianceReason,
          options: options.reasons,
          displayLabel: InventoryMovement.reasonLabel,
          onSelected: (v) =>
              notifier.update((f) => f.copyWith(invVarianceReason: v)),
        ));
      }
    }
    if (chips.isEmpty) return const SizedBox.shrink();

    final extras = context.appExtras;
    final theme = Theme.of(context);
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
        children: [
          Expanded(
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  for (var i = 0; i < chips.length; i++) ...[
                    if (i > 0) const SizedBox(width: AppTokens.space2),
                    chips[i],
                  ],
                ],
              ),
            ),
          ),
          if (showReset) ...[
            const SizedBox(width: AppTokens.space2),
            TextButton(
              onPressed: () =>
                  notifier.update((f) => tab == ReportsPage.tabInventory
                      ? f.copyWith(
                          invCategory: null,
                          invStockState: StockStateFilter.all,
                          invVarianceReason: null,
                        )
                      : f.copyWith(salesPayment: null, salesCategory: null)),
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
}

class _FilterMenuChip<T> extends StatelessWidget {
  const _FilterMenuChip({
    super.key,
    required this.label,
    required this.value,
    required this.options,
    required this.onSelected,
    this.displayLabel,
  });

  final String label;
  final T? value;
  final List<T> options;
  final String Function(T)? displayLabel;
  final ValueChanged<T?> onSelected;

  String _labelFor(T v) => displayLabel?.call(v) ?? v.toString();

  Future<void> _openMenu(BuildContext context) async {
    final box = context.findRenderObject() as RenderBox?;
    final overlay =
        Overlay.of(context).context.findRenderObject() as RenderBox?;
    if (box == null || overlay == null) return;
    final topLeft =
        box.localToGlobal(Offset(0, box.size.height), ancestor: overlay);
    final bottomRight =
        box.localToGlobal(box.size.bottomRight(Offset.zero), ancestor: overlay);
    final result = await showMenu<_MenuResult<T>>(
      context: context,
      position: RelativeRect.fromLTRB(
        topLeft.dx,
        topLeft.dy,
        overlay.size.width - bottomRight.dx,
        overlay.size.height - bottomRight.dy,
      ),
      items: [
        PopupMenuItem<_MenuResult<T>>(
          value: _MenuResult<T>(null),
          child: Text('All ${label.toLowerCase()}'),
        ),
        const PopupMenuDivider(),
        for (final option in options)
          PopupMenuItem<_MenuResult<T>>(
            value: _MenuResult<T>(option),
            child: Text(_labelFor(option)),
          ),
      ],
    );
    if (result != null) onSelected(result.value);
  }

  @override
  Widget build(BuildContext context) {
    final current = value;
    final active = current != null;
    return FilterChip(
      label: Text(active ? '$label: ${_labelFor(current as T)}' : label),
      selected: active,
      showCheckmark: false,
      avatar: active ? null : const Icon(Icons.filter_list, size: 16),
      deleteIcon: active ? const Icon(Icons.close, size: 16) : null,
      onDeleted: active ? () => onSelected(null) : null,
      onSelected: (_) => _openMenu(context),
    );
  }
}

class _MenuResult<T> {
  const _MenuResult(this.value);
  final T? value;
}

/// Archived (cloud-only) sales for the period: loading state, how many are
/// included and a "Load older" button when the capped read stopped early.
class _ArchiveBanner extends ConsumerWidget {
  const _ArchiveBanner();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final range = ref.watch(reportRangeProvider);
    final archive = ref.watch(archivedSalesProvider(range));
    final count = ref.watch(reportSalesProvider
        .select((s) => s.valueOrNull?.archivedIds.length ?? 0));
    final theme = Theme.of(context);
    final extras = context.appExtras;

    Widget strip(List<Widget> children) => Container(
          width: double.infinity,
          color: theme.colorScheme.surfaceContainerHighest,
          padding: const EdgeInsets.symmetric(
              horizontal: AppTokens.space3, vertical: AppTokens.space1),
          child: Row(children: children),
        );
    const spinner = SizedBox(
      width: 16,
      height: 16,
      child: CircularProgressIndicator(strokeWidth: 2),
    );
    final textStyle = TextStyle(fontSize: 12, color: extras.muted);

    final data = archive.valueOrNull;
    if (data == null) {
      if (!archive.isLoading) return const SizedBox.shrink();
      // Loading only matters when the period reaches past local data;
      // the notifier answers instantly otherwise.
      return strip([
        spinner,
        const SizedBox(width: AppTokens.space2),
        Expanded(
          child: Text('Loading archived sales from the cloud...',
              style: textStyle),
        ),
      ]);
    }
    if (data.window == null || (count == 0 && !data.hasOlder)) {
      return const SizedBox.shrink();
    }
    final oldest = data.oldestLoaded;
    final text = data.hasOlder && oldest != null
        ? 'Including ${formatCount(count)} archived sales from the cloud, '
            'back to ${DateFormat('d MMM y').format(oldest)}. Older sales in '
            'this period are not loaded yet.'
        : 'Including ${formatCount(count)} archived sales from the cloud '
            'for this period.';
    return strip([
      Icon(Icons.cloud_done_outlined, size: 16, color: extras.muted),
      const SizedBox(width: AppTokens.space2),
      Expanded(child: Text(text, style: textStyle)),
      if (data.loadingOlder)
        spinner
      else if (data.hasOlder)
        TextButton(
          onPressed: () =>
              ref.read(archivedSalesProvider(range).notifier).loadOlder(),
          child: const Text('Load older'),
        ),
    ]);
  }
}
