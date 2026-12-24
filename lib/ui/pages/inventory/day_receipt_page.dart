import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';

import '../../../providers/receipt_provider.dart';
import '../../../providers/sale_provider.dart';
import '../../../services/stock_sheet_sales.dart';
import '../../../utils/date_ranges.dart';
import '../../../utils/money_format.dart';
import '../../design_system/app_theme_extensions.dart';
import '../../design_system/app_tokens.dart';
import '../../widgets/receipt_actions_bar.dart';
import '../../widgets/receipt_paper.dart';

/// Everything sold on one day as one receipt, made from the day's sales
/// (the till and the stock invoices alike), ready to share or print.
class DayReceiptPage extends ConsumerStatefulWidget {
  const DayReceiptPage({super.key, required this.day});

  final DateTime day;

  @override
  ConsumerState<DayReceiptPage> createState() => _DayReceiptPageState();
}

class _DayReceiptPageState extends ConsumerState<DayReceiptPage> {
  late DateTime _day = DayRange.startOfDay(widget.day);

  bool get _isToday => _day == DayRange.startOfDay(DateTime.now());

  void _move(int days) => setState(() {
        _day = DayRange.startOfDay(
            DateTime(_day.year, _day.month, _day.day + days, 12));
      });

  @override
  Widget build(BuildContext context) {
    ref.watch(moneyFormatProvider);
    final settings = ref.watch(receiptSettingsProvider);
    final salesAsync = ref.watch(salesProvider);
    final extras = context.appExtras;

    return Scaffold(
      appBar: AppBar(
        title: Text(
          _isToday ? 'Today' : DateFormat('EEE d MMM').format(_day),
          style: const TextStyle(fontWeight: FontWeight.w600),
        ),
        centerTitle: false,
        actions: [
          IconButton(
            tooltip: 'Day before',
            icon: const Icon(Icons.chevron_left),
            onPressed: () => _move(-1),
          ),
          IconButton(
            key: const ValueKey('day-receipt-next'),
            tooltip: 'Next day',
            icon: const Icon(Icons.chevron_right),
            onPressed: _isToday ? null : () => _move(1),
          ),
        ],
      ),
      body: salesAsync.when(
        skipLoadingOnReload: true,
        skipLoadingOnRefresh: true,
        loading: () => const Center(child: CircularProgressIndicator()),
        error: (error, _) => Center(child: Text('Error: $error')),
        data: (sales) {
          final day = DaySales.of(sales, _day);
          if (day.isEmpty) {
            return Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.receipt_long_outlined,
                      size: 40, color: extras.muted),
                  const SizedBox(height: AppTokens.space2),
                  Text('Nothing sold', style: TextStyle(color: extras.muted)),
                ],
              ),
            );
          }
          final profit = day.profit;
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // Staff only: profit never goes on the receipt itself.
              Padding(
                padding: const EdgeInsets.fromLTRB(AppTokens.space3,
                    AppTokens.space2, AppTokens.space3, AppTokens.space2),
                child: Wrap(
                  spacing: AppTokens.space4,
                  runSpacing: AppTokens.space1,
                  children: [
                    _Stat(label: 'Receipts', value: '${day.receipts}'),
                    _Stat(
                      key: const ValueKey('day-receipt-total'),
                      label: 'Total',
                      value: formatMoney(day.total),
                    ),
                    if (profit != null)
                      _Stat(
                        key: const ValueKey('day-receipt-profit'),
                        label: 'Profit',
                        value: formatMoney(profit),
                        color: profit < 0 ? extras.danger : extras.success,
                      ),
                  ],
                ),
              ),
              Expanded(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.all(AppTokens.space3),
                  child: Center(
                    child: ReceiptPaper(
                      document: day.document(settings,
                          fallbackShopName: accountShopName()),
                    ),
                  ),
                ),
              ),
              ReceiptActionsBar(
                keyPrefix: 'day-receipt',
                subject: 'Sales ${DateFormat('d MMM y').format(_day)}',
                document: (money) => day.document(settings,
                    money: money, fallbackShopName: accountShopName()),
              ),
            ],
          );
        },
      ),
    );
  }
}

class _Stat extends StatelessWidget {
  const _Stat({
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
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(label,
            style: TextStyle(fontSize: 13, color: context.appExtras.muted)),
        const SizedBox(width: AppTokens.space1),
        Text(
          value,
          style: TextStyle(
              fontSize: 14, fontWeight: FontWeight.w600, color: color),
        ),
      ],
    );
  }
}
