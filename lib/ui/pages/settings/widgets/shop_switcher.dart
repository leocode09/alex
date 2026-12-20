import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../models/owned_shop.dart';
import '../../../../providers/account_provider.dart';
import '../../../../services/shop_switch_service.dart';
import '../../../design_system/app_theme_extensions.dart';
import '../../../design_system/app_tokens.dart';
import '../../../design_system/widgets/app_panel.dart';

/// Settings: the shop switch for owners of more than one shop. One tap
/// moves this phone to the other shop; each shop keeps its own products,
/// sales and settings on the phone. Hidden for staff and single-shop
/// owners.
class ShopSwitcher extends ConsumerStatefulWidget {
  const ShopSwitcher({super.key});

  /// Shops shown as a segmented toggle up to this many, else as a list.
  static const int maxSegments = 3;

  @override
  ConsumerState<ShopSwitcher> createState() => _ShopSwitcherState();
}

class _ShopSwitcherState extends ConsumerState<ShopSwitcher> {
  List<OwnedShop> _shops = const [];

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    final service = ref.read(accountServiceProvider);
    final cached = await service.ownedShops(refresh: false);
    if (mounted) setState(() => _shops = cached);
    final fresh = await service.ownedShops();
    if (mounted) setState(() => _shops = fresh);
  }

  Future<void> _switch(OwnedShop shop) async {
    final messenger = ScaffoldMessenger.of(context);
    final error = await ShopSwitchService.instance.switchTo(shop);
    if (!mounted) return;
    messenger.showSnackBar(SnackBar(
      content: Text(error ?? 'Now working in ${shop.name}.'),
    ));
  }

  @override
  Widget build(BuildContext context) {
    final account = ref.watch(currentAccountStateProvider);
    if (!ShopSwitchService.canSwitch(account) || _shops.length < 2) {
      return const SizedBox.shrink();
    }
    final theme = Theme.of(context);
    final extras = context.appExtras;
    final current = account.linkedShopId;
    return ValueListenableBuilder<bool>(
      valueListenable: ShopSwitchService.instance.switching,
      builder: (context, busy, _) {
        return AppPanel(
          key: const ValueKey('shop-switcher'),
          margin: const EdgeInsets.only(bottom: AppTokens.space3),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Icon(Icons.storefront_outlined,
                      size: 20, color: theme.colorScheme.primary),
                  const SizedBox(width: AppTokens.space2),
                  Expanded(
                    child: Text(
                      'Shop',
                      style: theme.textTheme.titleSmall
                          ?.copyWith(fontWeight: FontWeight.w700),
                    ),
                  ),
                  if (busy)
                    const SizedBox.square(
                      dimension: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                ],
              ),
              const SizedBox(height: AppTokens.space2),
              if (_shops.length <= ShopSwitcher.maxSegments)
                SegmentedButton<String>(
                  key: const ValueKey('shop-switcher-toggle'),
                  showSelectedIcon: false,
                  segments: [
                    for (final shop in _shops)
                      ButtonSegment<String>(
                        value: shop.id,
                        label: Text(
                          shop.name,
                          key: ValueKey('shop-switcher-${shop.id}'),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                  ],
                  selected: {if (current != null) current},
                  emptySelectionAllowed: true,
                  onSelectionChanged: busy
                      ? null
                      : (selection) {
                          final id = selection.firstOrNull;
                          final shop = _shops.where((s) => s.id == id);
                          if (shop.isNotEmpty) unawaited(_switch(shop.first));
                        },
                )
              else
                for (final shop in _shops)
                  ListTile(
                    key: ValueKey('shop-switcher-${shop.id}'),
                    contentPadding: EdgeInsets.zero,
                    dense: true,
                    leading: Icon(
                      shop.id == current
                          ? Icons.radio_button_checked
                          : Icons.radio_button_unchecked,
                      color: shop.id == current
                          ? theme.colorScheme.primary
                          : extras.muted,
                    ),
                    title: Text(shop.name),
                    enabled: !busy,
                    onTap: shop.id == current
                        ? null
                        : () => unawaited(_switch(shop)),
                  ),
              const SizedBox(height: AppTokens.space2),
              Text(
                busy
                    ? 'Switching shops…'
                    : 'Each shop keeps its own products, sales and settings '
                        'on this phone.',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: extras.muted,
                  fontSize: 12,
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}
