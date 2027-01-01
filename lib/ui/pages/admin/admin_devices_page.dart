import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';

import '../../../services/admin/admin_data_service.dart';
import '../../design_system/app_theme_extensions.dart';
import '../../design_system/app_tokens.dart';
import '../../design_system/widgets/app_panel.dart';
import 'admin_heuristics.dart';
import 'widgets/admin_list_body.dart';
import 'widgets/admin_status_badge.dart';
import '../../../utils/search_match.dart';

enum _DeviceFilter { all, active, inactive, blocked }

/// Every install, fetched once per admin session (pull to refresh) without
/// a server-side order, so devices that never reported `lastSeenAt` still
/// appear. Sorted client-side by last seen; search/filter run locally.
class AdminDevicesPage extends StatefulWidget {
  /// Optional initial filter (`active`, `inactive`, `blocked`).
  final String? initialFilter;

  const AdminDevicesPage({super.key, this.initialFilter});

  @override
  State<AdminDevicesPage> createState() => _AdminDevicesPageState();
}

class _AdminDevicesPageState extends State<AdminDevicesPage> {
  final _service = AdminDataService.instance;
  late _DeviceFilter _filter = _DeviceFilter.values.firstWhere(
    (f) => f.name == widget.initialFilter,
    orElse: () => _DeviceFilter.all,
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
      await _service.loadDevices(force: force);
      if (mounted && _error != null) setState(() => _error = null);
    } catch (e) {
      if (!mounted) return;
      if (_service.devices == null) {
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
    if (_query.isNotEmpty) {
      final haystack = [
        doc.id,
        data['deviceName'],
        data['shopName'],
        data['shopId'],
        data['uid'],
        data['model'],
        data['platform'],
        data['appVersion'],
      ].whereType<String>().join(' ').toLowerCase();
      final names = [data['deviceName'], data['shopName'], data['model']];
      if (!haystack.contains(_query) &&
          !names.whereType<String>().any((n) => lettersInOrder(_query, n))) {
        return false;
      }
    }
    final blocked = data['blocked'] == true;
    final seen = AdminHeuristics.lastSeen(data);
    final active = seen != null &&
        DateTime.now().difference(seen) <= AdminHeuristics.inactiveWindow;
    switch (_filter) {
      case _DeviceFilter.all:
        return true;
      case _DeviceFilter.active:
        return !blocked && active;
      case _DeviceFilter.inactive:
        return !blocked && !active;
      case _DeviceFilter.blocked:
        return blocked;
    }
  }

  static String _label(_DeviceFilter f) {
    switch (f) {
      case _DeviceFilter.all:
        return 'All';
      case _DeviceFilter.active:
        return 'Active (7 d)';
      case _DeviceFilter.inactive:
        return 'Inactive';
      case _DeviceFilter.blocked:
        return 'Blocked';
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _service,
      builder: (context, _) {
        final docs = _service.devices?.where(_matches).toList()
          ?..sort(
              (a, b) => AdminHeuristics.compareLastSeenDesc(a.data, b.data));
        return AdminListBody(
          searchHint: 'Search device, shop, user or model',
          onQueryChanged: (q) => setState(() => _query = q),
          filterChips: [
            for (final f in _DeviceFilter.values)
              FilterChip(
                label: Text(_label(f)),
                selected: _filter == f,
                onSelected: (_) => setState(() => _filter = f),
              ),
          ],
          itemCount: docs?.length,
          itemBuilder: (context, i) => AdminDeviceTile(doc: docs![i]),
          error: _error,
          onRefresh: () => _load(force: true),
          emptyIcon: Icons.devices_other_outlined,
          emptyTitle: 'No devices match',
        );
      },
    );
  }
}

/// One device row; also used by the shop detail page.
class AdminDeviceTile extends StatelessWidget {
  final AdminDoc doc;
  final bool showShop;

  const AdminDeviceTile({super.key, required this.doc, this.showShop = true});

  @override
  Widget build(BuildContext context) {
    final data = doc.data;
    final extras = context.appExtras;
    final theme = Theme.of(context);
    final version = AdminHeuristics.str(data['appVersion']);
    final details = [
      if (showShop) AdminHeuristics.str(data['shopName']) ?? 'No shop',
      if (AdminHeuristics.str(data['model']) case final model?) model,
      if (version != null) 'v$version',
      'seen ${AdminHeuristics.relative(AdminHeuristics.lastSeen(data))}',
    ];

    return AppPanel(
      onTap: () => context.push('/admin/devices/${doc.id}'),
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
                        AdminHeuristics.deviceName(data),
                        style: theme.textTheme.titleSmall
                            ?.copyWith(fontWeight: FontWeight.w700),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    const SizedBox(width: AppTokens.space1),
                    AdminStatusBadge(data: data, isDevice: true),
                  ],
                ),
                const SizedBox(height: 2),
                Text(
                  details.join('  ·  '),
                  style:
                      theme.textTheme.bodySmall?.copyWith(color: extras.muted),
                ),
              ],
            ),
          ),
          const Icon(Icons.chevron_right),
        ],
      ),
    );
  }
}
