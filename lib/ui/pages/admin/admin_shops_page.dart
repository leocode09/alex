import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';

import '../../../helpers/display_format.dart';
import '../../../models/account_state.dart';
import '../../../services/admin/admin_data_service.dart';
import '../../design_system/app_theme_extensions.dart';
import '../../design_system/app_tokens.dart';
import '../../design_system/widgets/app_panel.dart';
import 'admin_heuristics.dart';
import 'widgets/admin_list_body.dart';
import 'widgets/admin_status_badge.dart';
import '../../../utils/search_match.dart';

enum _ShopFilter { all, pending, active, expiring, expired, disabled, rejected }

/// Every shop, fetched once per admin session (pull to refresh). Search and
/// filters run on the cached list. Businesses awaiting review come first.
class AdminShopsPage extends StatefulWidget {
  /// Optional initial filter (`pending`, `active`, `expiring`, `expired`,
  /// `disabled`, `rejected`).
  final String? initialFilter;

  const AdminShopsPage({super.key, this.initialFilter});

  @override
  State<AdminShopsPage> createState() => _AdminShopsPageState();
}

class _AdminShopsPageState extends State<AdminShopsPage> {
  final _service = AdminDataService.instance;
  late _ShopFilter _filter = _ShopFilter.values.firstWhere(
    (f) => f.name == widget.initialFilter,
    orElse: () => _ShopFilter.all,
  );
  String _query = '';
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load({bool force = false}) async {
    try {
      await _service.loadShops(force: force);
      if (mounted && _error != null) setState(() => _error = null);
    } catch (e) {
      if (!mounted) return;
      if (_service.shops == null) {
        setState(() => _error = '$e');
      } else {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Refresh failed: $e')),
        );
      }
    }
  }

  bool _matches(AdminDoc doc) {
    final data = doc.data;
    if (AdminHeuristics.isDeleted(data)) return false;
    if (_query.isNotEmpty) {
      final haystack = [
        doc.id,
        data['name'],
        data['code'],
        data['ownerName'],
        data['ownerPhone'],
        data['businessPhone'],
      ].whereType<String>().join(' ').toLowerCase();
      final names = [data['name'], data['ownerName']];
      if (!haystack.contains(_query) &&
          !names.whereType<String>().any((n) => lettersInOrder(_query, n))) {
        return false;
      }
    }
    final approval = AdminHeuristics.shopApproval(data);
    final license = AdminHeuristics.shopLicense(data);
    final approved = approval == ShopApproval.approved;
    switch (_filter) {
      case _ShopFilter.all:
        return true;
      case _ShopFilter.pending:
        return approval == ShopApproval.pending;
      case _ShopFilter.rejected:
        return approval == ShopApproval.rejected;
      case _ShopFilter.active:
        return approved && license == ShopLicense.active;
      case _ShopFilter.expiring:
        return approved && license == ShopLicense.expiringSoon;
      case _ShopFilter.expired:
        return approved && license == ShopLicense.expired;
      case _ShopFilter.disabled:
        return license == ShopLicense.disabled;
    }
  }

  static int _compare(AdminDoc a, AdminDoc b) {
    final ap = AdminHeuristics.shopApproval(a.data) == ShopApproval.pending;
    final bp = AdminHeuristics.shopApproval(b.data) == ShopApproval.pending;
    if (ap != bp) return ap ? -1 : 1;
    final an = (AdminHeuristics.str(a.data['name']) ?? '').toLowerCase();
    final bn = (AdminHeuristics.str(b.data['name']) ?? '').toLowerCase();
    return an.compareTo(bn);
  }

  static String _label(_ShopFilter f) {
    switch (f) {
      case _ShopFilter.all:
        return 'All';
      case _ShopFilter.pending:
        return 'Pending';
      case _ShopFilter.active:
        return 'Active';
      case _ShopFilter.expiring:
        return 'Expiring';
      case _ShopFilter.expired:
        return 'Expired';
      case _ShopFilter.disabled:
        return 'Disabled';
      case _ShopFilter.rejected:
        return 'Rejected';
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _service,
      builder: (context, _) {
        final all = _service.shops;
        final docs = all?.where(_matches).toList()?..sort(_compare);
        return AdminListBody(
          searchHint: 'Search name, code, owner or phone',
          onQueryChanged: (q) => setState(() => _query = q),
          filterChips: [
            for (final f in _ShopFilter.values)
              FilterChip(
                label: Text(_label(f)),
                selected: _filter == f,
                onSelected: (_) => setState(() => _filter = f),
              ),
          ],
          itemCount: docs?.length,
          itemBuilder: (context, i) => _ShopTile(doc: docs![i]),
          error: _error,
          onRefresh: () => _load(force: true),
          emptyIcon: Icons.storefront_outlined,
          emptyTitle: 'No shops match',
        );
      },
    );
  }
}

class _ShopTile extends StatelessWidget {
  final AdminDoc doc;

  const _ShopTile({required this.doc});

  @override
  Widget build(BuildContext context) {
    final data = doc.data;
    final extras = context.appExtras;
    final theme = Theme.of(context);
    final pending = AdminHeuristics.shopApproval(data) == ShopApproval.pending;
    final owner = AdminHeuristics.str(data['ownerName']);
    final phone = AdminHeuristics.str(data['ownerPhone']) ??
        AdminHeuristics.str(data['businessPhone']);
    final requestedAt = AdminHeuristics.parseTs(data[AccountApproval.fieldRequestedAt]) ??
        AdminHeuristics.parseTs(data['createdAt']);
    final details = [
      if (AdminHeuristics.str(data['code']) case final code?) 'Code $code',
      if (owner != null) owner,
      if (phone != null) DisplayFormat.phone(phone),
      if (pending && requestedAt != null)
        'requested ${AdminHeuristics.relative(requestedAt)}',
    ];

    return AppPanel(
      onTap: () => context.push('/admin/shops/${doc.id}'),
      padding: const EdgeInsets.all(AppTokens.space2),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        AdminHeuristics.str(data['name']) ?? 'Unnamed shop',
                        style: theme.textTheme.titleSmall
                            ?.copyWith(fontWeight: FontWeight.w700),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    const SizedBox(width: AppTokens.space1),
                    AdminStatusBadge(data: data),
                  ],
                ),
                if (details.isNotEmpty) ...[
                  const SizedBox(height: 2),
                  Text(
                    details.join('  ·  '),
                    style: theme.textTheme.bodySmall
                        ?.copyWith(color: extras.muted),
                  ),
                ],
              ],
            ),
          ),
          const Icon(Icons.chevron_right),
        ],
      ),
    );
  }
}
