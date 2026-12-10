import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';

import '../../../services/admin/admin_auth_service.dart';
import '../../../services/admin/admin_data_service.dart';
import '../../design_system/app_tokens.dart';
import 'admin_devices_page.dart';
import 'admin_heuristics.dart';
import 'admin_shops_page.dart';

/// The two sections of the admin panel.
enum AdminShellSection { shops, devices }

/// Admin panel shell: Shops and Devices tabs. Each tab is its own route
/// (`/admin/shops`, `/admin/devices`) so detail pages can link back.
class AdminShellPage extends StatelessWidget {
  final AdminShellSection section;

  /// Optional initial filter from the route query (`?filter=pending`).
  final String? filter;

  const AdminShellPage({super.key, required this.section, this.filter});

  @override
  Widget build(BuildContext context) {
    final auth = AdminAuthService();
    return ListenableBuilder(
      listenable: auth,
      builder: (context, _) => _build(context, auth),
    );
  }

  Widget _build(BuildContext context, AdminAuthService auth) {
    if (!auth.isSignedIn) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (context.mounted) context.go('/admin-login');
      });
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }

    final isShops = section == AdminShellSection.shops;
    return Scaffold(
      appBar: AppBar(
        title: Text(isShops ? 'Shops' : 'Devices'),
        actions: [
          IconButton(
            tooltip: 'Sign out',
            icon: const Icon(Icons.logout),
            onPressed: () async {
              final router = GoRouter.of(context);
              await auth.signOut();
              router.go('/settings');
            },
          ),
        ],
      ),
      body: Padding(
        padding: const EdgeInsets.all(AppTokens.space3),
        child: isShops
            ? AdminShopsPage(initialFilter: filter)
            : AdminDevicesPage(initialFilter: filter),
      ),
      bottomNavigationBar: NavigationBar(
        selectedIndex: section.index,
        onDestinationSelected: (i) {
          if (i == section.index) return;
          context.go(i == 0 ? '/admin/shops' : '/admin/devices');
        },
        destinations: const [
          NavigationDestination(
            icon: _ShopsIcon(selected: false),
            selectedIcon: _ShopsIcon(selected: true),
            label: 'Shops',
          ),
          NavigationDestination(
            icon: Icon(Icons.devices_other_outlined),
            selectedIcon: Icon(Icons.devices_other),
            label: 'Devices',
          ),
        ],
      ),
    );
  }
}

/// Shops icon with a badge counting pending businesses in the cached list
/// (no extra reads).
class _ShopsIcon extends StatelessWidget {
  final bool selected;

  const _ShopsIcon({required this.selected});

  @override
  Widget build(BuildContext context) {
    final icon = Icon(selected ? Icons.storefront : Icons.storefront_outlined);
    return ListenableBuilder(
      listenable: AdminDataService.instance,
      builder: (context, _) {
        final pending = (AdminDataService.instance.shops ?? const [])
            .where((d) =>
                !AdminHeuristics.isDeleted(d.data) &&
                AdminHeuristics.shopApproval(d.data) == ShopApproval.pending)
            .length;
        if (pending == 0) return icon;
        return Badge(
          label: Text(pending > 9 ? '9+' : '$pending'),
          child: icon,
        );
      },
    );
  }
}
