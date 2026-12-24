import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:share_plus/share_plus.dart';

import '../../helpers/license_gate.dart';
import '../../models/license_policy.dart';
import '../../providers/printer_provider.dart';
import '../../services/receipt_document.dart';
import '../../utils/money_format.dart';
import '../design_system/app_theme_extensions.dart';
import '../design_system/app_tokens.dart';
import 'printer_picker_dialog.dart';

/// Share and Print for a [ReceiptDocument] that is not a sale (the day's
/// sales, a stock invoice). Keys: `<keyPrefix>-share`, `<keyPrefix>-print`.
class ReceiptActionsBar extends ConsumerStatefulWidget {
  const ReceiptActionsBar({
    super.key,
    required this.document,
    required this.subject,
    required this.keyPrefix,
  });

  /// Builds the paper with [MoneyFormat] (the printer has its own).
  final ReceiptDocument Function(MoneyFormat money) document;
  final String subject;
  final String keyPrefix;

  @override
  ConsumerState<ReceiptActionsBar> createState() => _ReceiptActionsBarState();
}

class _ReceiptActionsBarState extends ConsumerState<ReceiptActionsBar> {
  bool _printing = false;

  void _message(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _share() async {
    final text = widget.document(MoneyFormat.current).toPlainText();
    if (kIsWeb ||
        defaultTargetPlatform == TargetPlatform.windows ||
        defaultTargetPlatform == TargetPlatform.linux) {
      await Clipboard.setData(ClipboardData(text: text));
      _message('Receipt copied');
      return;
    }
    await Share.share(text, subject: widget.subject);
  }

  Future<void> _print() async {
    if (!LicenseGate.isAllowed(FeatureKey.printing)) {
      _message('Printing is not available for this shop.');
      return;
    }
    final printer = ref.read(printerServiceProvider);
    setState(() => _printing = true);
    try {
      await printer
          .printDocument(widget.document(MoneyFormat.current.printable));
      _message('Printed');
    } catch (_) {
      if (!mounted) return;
      _message('Could not print. Check the printer.');
      await showDialog<void>(
        context: context,
        builder: (_) => const PrinterDialog(),
      );
    } finally {
      if (mounted) setState(() => _printing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final extras = context.appExtras;
    return Material(
      color: extras.panel,
      child: SafeArea(
        top: false,
        child: Container(
          decoration: BoxDecoration(
            border: Border(
              top: BorderSide(color: extras.border, width: AppTokens.border),
            ),
          ),
          padding: const EdgeInsets.all(AppTokens.space2),
          child: Row(
            children: [
              Expanded(
                child: OutlinedButton.icon(
                  key: ValueKey('${widget.keyPrefix}-share'),
                  onPressed: _share,
                  icon: const Icon(Icons.share_outlined, size: 18),
                  label: const Text('Share'),
                ),
              ),
              const SizedBox(width: AppTokens.space2),
              Expanded(
                child: FilledButton.icon(
                  key: ValueKey('${widget.keyPrefix}-print'),
                  onPressed: _printing ? null : _print,
                  icon: const Icon(Icons.print_outlined, size: 18),
                  label: const Text('Print'),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
