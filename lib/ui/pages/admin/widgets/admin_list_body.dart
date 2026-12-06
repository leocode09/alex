import 'dart:async';

import 'package:flutter/material.dart';

import '../../../design_system/app_tokens.dart';
import '../../../design_system/widgets/app_empty_state.dart';
import '../../../design_system/widgets/app_search_field.dart';

/// Shared layout of the admin Shops / Devices lists: a debounced search
/// field, a row of filter chips, and a pull-to-refresh list that also
/// renders the loading, error and empty states.
class AdminListBody extends StatefulWidget {
  final String searchHint;
  final ValueChanged<String> onQueryChanged;
  final List<Widget> filterChips;

  /// Null while the first load is running.
  final int? itemCount;
  final IndexedWidgetBuilder itemBuilder;
  final String? error;
  final Future<void> Function() onRefresh;
  final IconData emptyIcon;
  final String emptyTitle;

  const AdminListBody({
    super.key,
    required this.searchHint,
    required this.onQueryChanged,
    required this.filterChips,
    required this.itemCount,
    required this.itemBuilder,
    required this.error,
    required this.onRefresh,
    required this.emptyIcon,
    required this.emptyTitle,
  });

  @override
  State<AdminListBody> createState() => _AdminListBodyState();
}

class _AdminListBodyState extends State<AdminListBody> {
  final _controller = TextEditingController();
  Timer? _debounce;

  @override
  void dispose() {
    _debounce?.cancel();
    _controller.dispose();
    super.dispose();
  }

  void _onChanged(String value) {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 220), () {
      widget.onQueryChanged(value.trim().toLowerCase());
    });
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        AppSearchField(
          controller: _controller,
          hintText: widget.searchHint,
          onChanged: _onChanged,
        ),
        const SizedBox(height: AppTokens.space1),
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(
            children: [
              for (final chip in widget.filterChips)
                Padding(
                  padding: const EdgeInsets.only(right: AppTokens.space1),
                  child: chip,
                ),
            ],
          ),
        ),
        const SizedBox(height: AppTokens.space1),
        Expanded(child: _buildList()),
      ],
    );
  }

  Widget _buildList() {
    final count = widget.itemCount;
    if (count == null) {
      if (widget.error != null) {
        return AppEmptyState(
          icon: Icons.cloud_off_outlined,
          title: 'Could not load',
          subtitle: widget.error,
          action: FilledButton.tonal(
            onPressed: widget.onRefresh,
            child: const Text('Retry'),
          ),
        );
      }
      return const Center(child: CircularProgressIndicator());
    }
    return RefreshIndicator(
      onRefresh: widget.onRefresh,
      child: count == 0
          ? ListView(
              physics: const AlwaysScrollableScrollPhysics(),
              children: [
                AppEmptyState(
                  icon: widget.emptyIcon,
                  title: widget.emptyTitle,
                  subtitle: widget.error,
                ),
              ],
            )
          : ListView.separated(
              physics: const AlwaysScrollableScrollPhysics(),
              itemCount: count,
              separatorBuilder: (_, __) =>
                  const SizedBox(height: AppTokens.space1),
              itemBuilder: widget.itemBuilder,
            ),
    );
  }
}
