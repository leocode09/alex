import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../helpers/pin_protection.dart';
import '../../models/license_policy.dart';
import '../../providers/license_provider.dart';
import '../../routing/gate.dart';
import '../../services/pin_service.dart';
import '../design_system/app_theme_extensions.dart';
import '../design_system/app_tokens.dart';

class _NavItem {
  const _NavItem({
    required this.tab,
    required this.label,
    required this.icon,
    required this.selectedIcon,
    this.isPinRequired,
    this.pinTitle,
    this.pinSubtitle,
  });

  final ShellTab tab;
  final String label;
  final IconData icon;
  final IconData selectedIcon;
  final Future<bool> Function(PinService service)? isPinRequired;
  final String? pinTitle;
  final String? pinSubtitle;
}

final List<_NavItem> _navItems = [
  const _NavItem(
    tab: ShellTab.sales,
    label: 'Sales',
    icon: Icons.point_of_sale_outlined,
    selectedIcon: Icons.point_of_sale,
  ),
  const _NavItem(
    tab: ShellTab.inventory,
    label: 'Inventory',
    icon: Icons.inventory_2_outlined,
    selectedIcon: Icons.inventory_2,
  ),
  _NavItem(
    tab: ShellTab.reports,
    label: 'Reports',
    icon: Icons.assessment_outlined,
    selectedIcon: Icons.assessment,
    isPinRequired: (service) => service.isPinRequired(PinKeys.reports),
    pinTitle: 'Reports Access',
    pinSubtitle: 'Enter PIN to view reports',
  ),
  _NavItem(
    tab: ShellTab.more,
    label: 'More',
    icon: Icons.settings_outlined,
    selectedIcon: Icons.settings,
    isPinRequired: (service) => service.isPinRequired(PinKeys.settings),
    pinTitle: 'Settings Access',
    pinSubtitle: 'Enter PIN to access settings',
  ),
];

/// Shell around every main page: a bottom navigation bar on phones and a
/// navigation rail on wider screens.
///
/// Which tabs show is computed synchronously from in-memory state (the
/// PIN preferences in [PinService.state] and the license policy) with the
/// gate's own [isRouteAvailable], so the bar never flashes hidden tabs
/// and never offers a page the router would refuse.
class MainScaffold extends ConsumerWidget {
  const MainScaffold({
    super.key,
    required this.child,
    required this.currentTab,
  });

  final Widget child;

  /// The tab the current location belongs to (see [shellTabFor]).
  final ShellTab currentTab;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final policy = ref.watch(currentLicensePolicyProvider);
    return ValueListenableBuilder<PinState>(
      valueListenable: PinService().state,
      builder: (context, pin, _) {
        final reportsEnabled = policy.isFeatureEnabled(FeatureKey.reports);
        final cloudSyncEnabled = policy.isFeatureEnabled(FeatureKey.cloudSync);
        final items = _navItems
            .where((item) => isRouteAvailable(
                  item.tab.route,
                  pin,
                  reportsEnabled: reportsEnabled,
                  cloudSyncEnabled: cloudSyncEnabled,
                ))
            .toList(growable: false);
        // NavigationBar and NavigationRail need at least two destinations.
        if (items.length < 2) {
          return Scaffold(body: child);
        }
        // Null when the current page's tab is hidden (e.g. More is hidden
        // but Customers is not): nothing is highlighted then.
        final index = items.indexWhere((item) => item.tab == currentTab);
        final selectedIndex = index >= 0 ? index : null;

        return LayoutBuilder(
          builder: (context, constraints) {
            if (constraints.maxWidth < 700) {
              return _CompactShell(
                items: items,
                selectedIndex: selectedIndex,
                child: child,
              );
            }
            return _WideShell(
              items: items,
              selectedIndex: selectedIndex,
              extended: constraints.maxWidth >= 1100,
              child: child,
            );
          },
        );
      },
    );
  }
}

class _CompactShell extends StatelessWidget {
  const _CompactShell({
    required this.items,
    required this.selectedIndex,
    required this.child,
  });

  final List<_NavItem> items;
  final int? selectedIndex;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final extras = context.appExtras;
    final hasSelection = selectedIndex != null;

    Widget bar = NavigationBar(
      // NavigationBar needs a valid index; without a selection the
      // highlight is hidden below instead.
      selectedIndex: selectedIndex ?? 0,
      onDestinationSelected: (index) => _onTap(context, items[index]),
      labelBehavior: NavigationDestinationLabelBehavior.alwaysShow,
      destinations: [
        for (final item in items)
          NavigationDestination(
            icon: Icon(item.icon),
            selectedIcon: Icon(hasSelection ? item.selectedIcon : item.icon),
            label: item.label,
          ),
      ],
    );
    if (!hasSelection) {
      final navTheme = theme.navigationBarTheme;
      bar = NavigationBarTheme(
        data: navTheme.copyWith(
          indicatorColor: Colors.transparent,
          iconTheme: WidgetStatePropertyAll(
            IconThemeData(color: theme.colorScheme.onSurfaceVariant),
          ),
          labelTextStyle: WidgetStatePropertyAll(
            navTheme.labelTextStyle?.resolve(const <WidgetState>{}),
          ),
        ),
        child: bar,
      );
    }

    return Scaffold(
      body: child,
      bottomNavigationBar: DecoratedBox(
        decoration: BoxDecoration(
          border: Border(
            top: BorderSide(color: extras.border, width: AppTokens.border),
          ),
        ),
        child: bar,
      ),
    );
  }
}

class _WideShell extends StatelessWidget {
  const _WideShell({
    required this.items,
    required this.selectedIndex,
    required this.extended,
    required this.child,
  });

  final List<_NavItem> items;
  final int? selectedIndex;
  final bool extended;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final extras = context.appExtras;
    return Scaffold(
      body: SafeArea(
        child: Row(
          children: [
            DecoratedBox(
              decoration: BoxDecoration(
                border: Border(
                  right:
                      BorderSide(color: extras.border, width: AppTokens.border),
                ),
              ),
              child: NavigationRail(
                selectedIndex: selectedIndex,
                extended: extended,
                onDestinationSelected: (index) => _onTap(context, items[index]),
                minWidth: 82,
                minExtendedWidth: 210,
                labelType: extended
                    ? NavigationRailLabelType.none
                    : NavigationRailLabelType.all,
                destinations: [
                  for (final item in items)
                    NavigationRailDestination(
                      icon: Icon(item.icon),
                      selectedIcon: Icon(item.selectedIcon),
                      label: Text(item.label),
                    ),
                ],
              ),
            ),
            Expanded(
              child: Align(
                alignment: Alignment.topCenter,
                child: ConstrainedBox(
                  constraints: BoxConstraints(
                    maxWidth: extended ? 1080 : double.infinity,
                  ),
                  child: child,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

Future<void> _onTap(BuildContext context, _NavItem item) async {
  final isPinRequired = item.isPinRequired;
  if (isPinRequired != null) {
    final allowed = await PinProtection.requirePinIfNeeded(
      context,
      isRequired: () => isPinRequired(PinService()),
      title: item.pinTitle ?? 'Restricted Feature',
      subtitle: item.pinSubtitle ?? 'Enter PIN to continue',
    );
    if (!allowed) {
      return;
    }
  }
  if (!context.mounted) {
    return;
  }
  context.go(item.tab.route);
}
