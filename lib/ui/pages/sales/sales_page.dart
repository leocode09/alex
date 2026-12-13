import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../helpers/pin_protection.dart';
import '../../../services/pin_service.dart';
import '../../design_system/app_theme_extensions.dart';
import 'checkout_sheet.dart';
import 'receipts_page.dart';
import 'sales_cart.dart';
import 'sales_cart_view.dart';
import 'sales_catalog_view.dart';

/// The Sales page: Products, Cart and Receipts tabs (swipe, tap or the
/// small next-tab button). The cart lives here so every tab shares it.
class SalesPage extends ConsumerStatefulWidget {
  const SalesPage({super.key});

  @override
  ConsumerState<SalesPage> createState() => _SalesPageState();
}

class _SalesPageState extends ConsumerState<SalesPage>
    with SingleTickerProviderStateMixin {
  static const int _receiptsTab = 2;

  final SalesCart _cart = SalesCart();
  late final TabController _tabController;
  int _previousTabIndex = 0;
  bool _receiptsPinInFlight = false;

  /// Set once the Receipts tab passed its PIN on this visit to the tab, so
  /// opening a receipt from the list does not ask again. Cleared when the
  /// user leaves the tab.
  bool _receiptsUnlocked = false;

  @override
  void initState() {
    super.initState();
    _tabController = TabController(length: 3, vsync: this)
      ..addListener(_onTabChanged);
    _cart.restore();
  }

  @override
  void dispose() {
    _tabController
      ..removeListener(_onTabChanged)
      ..dispose();
    _cart.dispose();
    super.dispose();
  }

  void _onTabChanged() {
    final index = _tabController.index;
    if (index == _previousTabIndex) return;
    final previous = _previousTabIndex;
    _previousTabIndex = index;
    if (index == _receiptsTab) {
      _gateReceiptsTab(previous);
    } else if (_receiptsUnlocked) {
      setState(() => _receiptsUnlocked = false);
    }
  }

  Future<void> _gateReceiptsTab(int fallbackIndex) async {
    if (_receiptsPinInFlight) return;
    _receiptsPinInFlight = true;
    try {
      final allowed = await PinProtection.requirePinIfNeeded(
        context,
        isRequired: () => PinService().isPinRequired(PinKeys.viewSalesHistory),
        title: 'Sales History',
        subtitle: 'Enter PIN to view receipts',
      );
      if (!mounted) return;
      if (allowed) {
        if (_tabController.index == _receiptsTab) {
          setState(() => _receiptsUnlocked = true);
        }
      } else {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _tabController.index = fallbackIndex;
        });
      }
    } finally {
      _receiptsPinInFlight = false;
    }
  }

  void _checkout() {
    if (_cart.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Cart is empty')),
      );
      return;
    }
    showCheckoutSheet(
      context,
      cart: _cart,
      onCompleted: () {
        if (mounted) _tabController.animateTo(0);
      },
    );
  }

  void _cycleToNextTab() {
    _tabController
        .animateTo((_tabController.index + 1) % _tabController.length);
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final extras = context.appExtras;

    return Scaffold(
      appBar: AppBar(
        title: const Text('Sales'),
        centerTitle: false,
        bottom: TabBar(
          controller: _tabController,
          labelColor: colors.primary,
          unselectedLabelColor: extras.muted,
          indicatorColor: colors.primary,
          indicatorSize: TabBarIndicatorSize.label,
          tabs: [
            const Tab(text: 'Products'),
            ListenableBuilder(
              listenable: _cart,
              builder: (_, __) => Tab(text: 'Cart (${_cart.length})'),
            ),
            const Tab(text: 'Receipts'),
          ],
        ),
      ),
      body: TabBarView(
        controller: _tabController,
        physics: const PageScrollPhysics(),
        children: [
          SalesCatalogView(cart: _cart),
          SalesCartView(cart: _cart, onCheckout: _checkout),
          ReceiptsTab(pinVerified: _receiptsUnlocked),
        ],
      ),
      floatingActionButton: FloatingActionButton.small(
        onPressed: _cycleToNextTab,
        tooltip: 'Next tab',
        backgroundColor: colors.primary,
        foregroundColor: colors.onPrimary,
        child: const Icon(Icons.chevron_right),
      ),
    );
  }
}
