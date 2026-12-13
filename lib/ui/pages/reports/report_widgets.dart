import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import '../../../utils/money_format.dart';
import '../../design_system/app_theme_extensions.dart';
import '../../design_system/app_tokens.dart';

/// Shared building blocks of the Reports tabs.

final NumberFormat _countFormat = NumberFormat.decimalPattern();

String formatCount(num value) => _countFormat.format(value);

String formatPercent(double value) => '${(value * 100).toStringAsFixed(1)}%';

String formatReportMoney(double value) => formatMoney(value, grouped: true);

/// Colour role of a summary card subtitle.
enum ReportTone { muted, warning, danger, success }

Color reportToneColor(BuildContext context, ReportTone tone) {
  final extras = context.appExtras;
  switch (tone) {
    case ReportTone.muted:
      return extras.muted;
    case ReportTone.warning:
      return extras.warning;
    case ReportTone.danger:
      return extras.danger;
    case ReportTone.success:
      return extras.success;
  }
}

class SummaryItem {
  const SummaryItem(
    this.title,
    this.value, {
    this.subtitle = '',
    this.tone = ReportTone.muted,
  });

  final String title;
  final String value;
  final String subtitle;
  final ReportTone tone;
}

/// Summary cards, three per row (two on narrow screens). Values shrink to
/// fit instead of being cut off.
class ReportSummaryGrid extends StatelessWidget {
  const ReportSummaryGrid({super.key, required this.items});

  final List<SummaryItem> items;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(builder: (context, constraints) {
      final columns = constraints.maxWidth < 360 ? 2 : 3;
      final rows = <Widget>[];
      for (var i = 0; i < items.length; i += columns) {
        final chunk = items.skip(i).take(columns).toList();
        rows.add(Padding(
          padding: EdgeInsets.only(top: i == 0 ? 0 : AppTokens.space2),
          child: IntrinsicHeight(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (var c = 0; c < columns; c++)
                  Expanded(
                    child: c < chunk.length
                        ? _SummaryCard(item: chunk[c])
                        : const SizedBox.shrink(),
                  ),
              ],
            ),
          ),
        ));
      }
      return Column(children: rows);
    });
  }
}

class _SummaryCard extends StatelessWidget {
  const _SummaryCard({required this.item});

  final SummaryItem item;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final extras = context.appExtras;
    return Container(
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
          Text(
            item.title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.labelSmall
                ?.copyWith(color: theme.colorScheme.onSurfaceVariant),
          ),
          const SizedBox(height: AppTokens.space1),
          FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.centerLeft,
            child: Text(item.value, style: theme.textTheme.titleMedium),
          ),
          if (item.subtitle.isNotEmpty) ...[
            const SizedBox(height: 2),
            Text(
              item.subtitle,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.labelSmall?.copyWith(
                fontSize: 10,
                color: reportToneColor(context, item.tone),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// Bordered title / subtitle / value row.
class ReportListRow extends StatelessWidget {
  const ReportListRow({
    super.key,
    required this.title,
    required this.value,
    this.subtitle = '',
    this.valueColor,
    this.onTap,
    this.trailing,
  });

  final String title;
  final String value;
  final String subtitle;
  final Color? valueColor;
  final VoidCallback? onTap;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final extras = context.appExtras;
    final shape = RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(AppTokens.radiusM),
      side: BorderSide(color: extras.border, width: AppTokens.border),
    );
    return Padding(
      padding: const EdgeInsets.only(bottom: AppTokens.space2),
      child: Material(
        color: extras.panel,
        shape: shape,
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.all(AppTokens.space2),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(title,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodyMedium),
                      if (subtitle.isNotEmpty)
                        Text(subtitle,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.bodySmall
                                ?.copyWith(color: extras.muted)),
                    ],
                  ),
                ),
                const SizedBox(width: AppTokens.space2),
                Text(value,
                    style: theme.textTheme.titleSmall
                        ?.copyWith(color: valueColor)),
                if (trailing != null) trailing!,
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Section heading with an optional action on the right.
class ReportSectionTitle extends StatelessWidget {
  const ReportSectionTitle(this.text, {super.key, this.action, this.caption});

  final String text;
  final Widget? action;
  final String? caption;

  @override
  Widget build(BuildContext context) {
    final extras = context.appExtras;
    return Padding(
      padding: const EdgeInsets.only(
          top: AppTokens.space5, bottom: AppTokens.space2),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  text,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                      fontSize: 16, fontWeight: FontWeight.w700),
                ),
              ),
              if (action != null) action!,
            ],
          ),
          if (caption != null && caption!.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Text(caption!,
                  style: TextStyle(color: extras.muted, fontSize: 12)),
            ),
        ],
      ),
    );
  }
}

/// Muted one-line message inside a section.
class ReportEmptyText extends StatelessWidget {
  const ReportEmptyText(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.symmetric(vertical: AppTokens.space1),
        child: Text(text, style: TextStyle(color: context.appExtras.muted)),
      );
}

/// Flat info strip (category captions, truncation notes).
class ReportNote extends StatelessWidget {
  const ReportNote(this.text, {super.key, this.icon = Icons.info_outline});

  final String text;
  final IconData icon;

  @override
  Widget build(BuildContext context) {
    final extras = context.appExtras;
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: AppTokens.space3),
      padding: const EdgeInsets.all(AppTokens.space2),
      decoration: BoxDecoration(
        color: extras.panelAlt,
        borderRadius: BorderRadius.circular(AppTokens.radiusM),
        border: Border.all(color: extras.border, width: AppTokens.border),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 16, color: extras.muted),
          const SizedBox(width: AppTokens.space2),
          Expanded(
            child:
                Text(text, style: TextStyle(fontSize: 12, color: extras.muted)),
          ),
        ],
      ),
    );
  }
}

/// "View all (N)" link under a capped list.
class ReportViewAllButton extends StatelessWidget {
  const ReportViewAllButton({
    super.key,
    required this.count,
    required this.onPressed,
  });

  final int count;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) => Align(
        alignment: Alignment.centerRight,
        child: TextButton(
          onPressed: onPressed,
          child: Text('View all (${formatCount(count)})'),
        ),
      );
}

/// A lazily built full list in a bottom sheet (for "View all").
Future<void> showReportListSheet(
  BuildContext context, {
  required String title,
  required int itemCount,
  required Widget Function(BuildContext context, int index) itemBuilder,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (context) => DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.7,
      minChildSize: 0.4,
      maxChildSize: 0.95,
      builder: (context, controller) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(
                AppTokens.space3, 0, AppTokens.space3, AppTokens.space2),
            child: Text(
              title,
              style: Theme.of(context)
                  .textTheme
                  .titleMedium
                  ?.copyWith(fontWeight: FontWeight.w700),
            ),
          ),
          Expanded(
            child: ListView.builder(
              controller: controller,
              padding: const EdgeInsets.symmetric(horizontal: AppTokens.space3),
              itemCount: itemCount,
              itemBuilder: itemBuilder,
            ),
          ),
        ],
      ),
    ),
  );
}

/// Shown instead of a protected tab until its PIN is entered.
class ReportLockedView extends StatelessWidget {
  const ReportLockedView({
    super.key,
    required this.title,
    required this.onUnlock,
  });

  final String title;
  final VoidCallback onUnlock;

  @override
  Widget build(BuildContext context) {
    final extras = context.appExtras;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(AppTokens.space4),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.lock_outline, size: 40, color: extras.muted),
            const SizedBox(height: AppTokens.space2),
            Text(
              '$title are locked',
              style: Theme.of(context)
                  .textTheme
                  .titleMedium
                  ?.copyWith(fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: AppTokens.space1),
            Text(
              'Enter the PIN to view them.',
              style: TextStyle(color: extras.muted),
            ),
            const SizedBox(height: AppTokens.space3),
            FilledButton.icon(
              onPressed: onUnlock,
              icon: const Icon(Icons.lock_open),
              label: const Text('Unlock'),
            ),
          ],
        ),
      ),
    );
  }
}
