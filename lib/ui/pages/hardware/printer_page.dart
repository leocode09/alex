import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../helpers/pin_protection.dart';
import '../../../providers/printer_provider.dart';
import '../../../providers/receipt_provider.dart';
import '../../../services/pin_service.dart';
import '../../../services/shop_app_settings_service.dart';
import '../../../utils/money_format.dart';
import '../../design_system/app_theme_extensions.dart';
import '../../design_system/app_tokens.dart';
import '../../design_system/widgets/app_page_scaffold.dart';
import '../../design_system/widgets/app_panel.dart';
import '../../widgets/printer_picker_dialog.dart';

/// Settings → Printer and receipt (route `/hardware`): the Bluetooth
/// receipt printer (pair, test, forget) and the receipt header and shop
/// currency. Only the owner edits the header and currency; they sync to
/// every phone in the shop.
class PrinterPage extends ConsumerStatefulWidget {
  const PrinterPage({super.key});

  @override
  ConsumerState<PrinterPage> createState() => _PrinterPageState();
}

class _PrinterPageState extends ConsumerState<PrinterPage> {
  String? _printerName;
  bool _busy = false;
  bool _canEdit = false;

  final _shopName = TextEditingController();
  final _address1 = TextEditingController();
  final _address2 = TextEditingController();
  final _phone = TextEditingController();
  final _footer = TextEditingController();
  final _symbol = TextEditingController();
  int _decimals = MoneyFormat.defaultDecimalDigits;
  bool _dirty = false;

  @override
  void initState() {
    super.initState();
    _fill(ref.read(receiptSettingsProvider));
    _refreshPrinter();
    ShopAppSettingsService().canEditShopSettings().then((v) {
      if (mounted) setState(() => _canEdit = v);
    });
  }

  @override
  void dispose() {
    for (final c in [_shopName, _address1, _address2, _phone, _footer, _symbol]) {
      c.dispose();
    }
    super.dispose();
  }

  void _fill(ReceiptSettings s) {
    _shopName.text = s.shopName;
    _address1.text = s.addressLine1;
    _address2.text = s.addressLine2;
    _phone.text = s.phone;
    _footer.text = s.footerMessage;
    _symbol.text = s.money.symbol;
    _decimals = s.money.decimalDigits;
    _dirty = false;
  }

  Future<void> _refreshPrinter() async {
    final name = await ref.read(printerServiceProvider).lastPrinterName();
    if (mounted) setState(() => _printerName = name);
  }

  Future<void> _pair() async {
    await showDialog<void>(
      context: context,
      builder: (_) => const PrinterDialog(),
    );
    await _refreshPrinter();
  }

  Future<void> _run(Future<void> Function() job, String done) async {
    setState(() => _busy = true);
    final messenger = ScaffoldMessenger.of(context);
    try {
      await job();
      messenger.showSnackBar(SnackBar(content: Text(done)));
    } catch (e) {
      messenger.showSnackBar(
        SnackBar(
          content: Text('Printer error: $e'),
          backgroundColor: context.appExtras.danger,
        ),
      );
    } finally {
      if (mounted) setState(() => _busy = false);
      await _refreshPrinter();
    }
  }

  Future<void> _save() async {
    final symbol = _symbol.text.trim();
    if (symbol.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Enter a currency symbol or code')),
      );
      return;
    }
    final allowed = await PinProtection.requirePinIfNeeded(
      context,
      isRequired: () => PinService().isPinRequired(PinKeys.receiptSettings),
      title: 'Receipt settings',
      subtitle: 'Enter PIN to change the receipt and currency',
    );
    if (!allowed || !mounted) return;
    final current = ref.read(receiptSettingsProvider);
    final ok = await ref.read(receiptSettingsProvider.notifier).updateSettings(
          current.copyWith(
            shopName: _shopName.text.trim(),
            addressLine1: _address1.text.trim(),
            addressLine2: _address2.text.trim(),
            phone: _phone.text.trim(),
            footerMessage: _footer.text.trim(),
            money: MoneyFormat(symbol: symbol, decimalDigits: _decimals),
          ),
        );
    if (!mounted) return;
    if (ok) setState(() => _dirty = false);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(ok
            ? 'Saved. Other phones get it at the next sync.'
            : 'Only the shop owner can change these settings.'),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final extras = context.appExtras;
    // Take synced changes while nothing is being edited here.
    ref.listen(receiptSettingsProvider, (_, next) {
      if (!_dirty) setState(() => _fill(next));
    });
    final printer = ref.watch(printerServiceProvider);
    final connected = printer.isConnected;
    final money = MoneyFormat(
      symbol: _symbol.text.trim().isEmpty ? r'$' : _symbol.text.trim(),
      decimalDigits: _decimals,
    );

    Widget field(TextEditingController c, String label,
            {TextInputType? keyboard}) =>
        Padding(
          padding: const EdgeInsets.only(bottom: AppTokens.space2),
          child: TextField(
            controller: c,
            enabled: _canEdit,
            keyboardType: keyboard,
            decoration: InputDecoration(labelText: label),
            onChanged: (_) => setState(() => _dirty = true),
          ),
        );

    return AppPageScaffold(
      title: 'Printer and receipt',
      scrollable: true,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          AppPanel(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.print_outlined),
                  title: Text(_printerName ?? 'No printer paired'),
                  subtitle: Text(
                    _printerName == null
                        ? 'Pair a Bluetooth receipt printer (58 mm). '
                            'Receipts print after each sale once one is paired.'
                        : connected
                            ? 'Connected'
                            : 'Reconnects automatically when printing',
                    style: TextStyle(color: extras.muted),
                  ),
                ),
                const SizedBox(height: AppTokens.space2),
                Wrap(
                  spacing: AppTokens.space2,
                  runSpacing: AppTokens.space2,
                  children: [
                    FilledButton.icon(
                      onPressed: _busy ? null : _pair,
                      icon: const Icon(Icons.bluetooth_searching),
                      label: Text(_printerName == null
                          ? 'Pair printer'
                          : 'Change printer'),
                    ),
                    if (_printerName != null) ...[
                      OutlinedButton(
                        onPressed: _busy
                            ? null
                            : () => _run(printer.testPrint, 'Test page sent'),
                        child: const Text('Test print'),
                      ),
                      TextButton(
                        onPressed: _busy
                            ? null
                            : () => _run(
                                  printer.forgetPrinter,
                                  'Printer forgotten',
                                ),
                        child: const Text('Forget'),
                      ),
                    ],
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(height: AppTokens.space3),
          AppPanel(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text('Receipt header',
                    style: Theme.of(context).textTheme.titleMedium),
                if (!_canEdit)
                  Padding(
                    padding: const EdgeInsets.only(top: AppTokens.space1),
                    child: Text(
                      'Set by the shop owner.',
                      style: TextStyle(color: extras.muted),
                    ),
                  ),
                const SizedBox(height: AppTokens.space2),
                field(_shopName, 'Shop name'),
                field(_address1, 'Address line 1'),
                field(_address2, 'Address line 2'),
                field(_phone, 'Phone', keyboard: TextInputType.phone),
                field(_footer, 'Footer message'),
                const SizedBox(height: AppTokens.space2),
                Text('Currency',
                    style: Theme.of(context).textTheme.titleMedium),
                const SizedBox(height: AppTokens.space2),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _symbol,
                        enabled: _canEdit,
                        decoration: const InputDecoration(
                          labelText: 'Symbol or code',
                          helperText: 'For example RWF, FRw or \$',
                        ),
                        onChanged: (_) => setState(() => _dirty = true),
                      ),
                    ),
                    const SizedBox(width: AppTokens.space2),
                    Expanded(
                      child: DropdownButtonFormField<int>(
                        initialValue: _decimals,
                        decoration:
                            const InputDecoration(labelText: 'Decimals'),
                        items: [
                          for (var d = 0;
                              d <= MoneyFormat.maxDecimalDigits;
                              d++)
                            DropdownMenuItem(value: d, child: Text('$d')),
                        ],
                        onChanged: _canEdit
                            ? (v) => setState(() {
                                  _decimals = v ?? _decimals;
                                  _dirty = true;
                                })
                            : null,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: AppTokens.space2),
                Text(
                  'Example: ${money.format(1234.5, grouped: true)}',
                  style: TextStyle(color: extras.muted),
                ),
                if (_canEdit) ...[
                  const SizedBox(height: AppTokens.space3),
                  FilledButton(
                    onPressed: _dirty ? _save : null,
                    child: const Text('Save'),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}
