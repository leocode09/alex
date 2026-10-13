import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../providers/account_provider.dart';
import '../../../services/cloud/account_service.dart';
import '../../design_system/app_theme_extensions.dart';
import '../../design_system/app_tokens.dart';
import '../../design_system/widgets/app_page_scaffold.dart';
import '../../design_system/widgets/app_panel.dart';

/// Staff onboarding: enter the shop code the owner shared, confirm the
/// business name, and send the join request. There is no directory of
/// businesses — the exact code is required.
class JoinBusinessPage extends ConsumerStatefulWidget {
  const JoinBusinessPage({super.key});

  @override
  ConsumerState<JoinBusinessPage> createState() => _JoinBusinessPageState();
}

class _JoinBusinessPageState extends ConsumerState<JoinBusinessPage> {
  final _codeController = TextEditingController();
  bool _busy = false;
  String? _error;
  ShopCodeLookup? _found;

  @override
  void dispose() {
    _codeController.dispose();
    super.dispose();
  }

  void _onCodeChanged(String _) {
    if (_found != null || _error != null) {
      setState(() {
        _found = null;
        _error = null;
      });
    }
  }

  Future<void> _find() async {
    if (_busy) return;
    FocusScope.of(context).unfocus();
    setState(() {
      _busy = true;
      _error = null;
      _found = null;
    });
    try {
      final lookup = await ref
          .read(accountServiceProvider)
          .lookupShopByCode(_codeController.text);
      if (!mounted) return;
      setState(() {
        _found = lookup.found ? lookup : null;
        _error = lookup.found ? null : lookup.error;
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _send() async {
    final found = _found;
    if (_busy || found == null) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final result = await ref
          .read(accountServiceProvider)
          .submitStaffJoinRequest(code: found.code);
      if (!mounted) return;
      if (result.success) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(result.message)),
        );
        // Staff awaiting approval may use the POS; the router takes it
        // from here.
        context.go('/sales');
      } else {
        setState(() => _error = result.message);
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final extras = context.appExtras;
    final theme = Theme.of(context);
    final found = _found;
    final codeReady =
        AccountService.normalizeShopCode(_codeController.text).length ==
            AccountService.codeLength;

    return AppPageScaffold(
      appBar: AppBar(
        title: const Text(
          'Join a business',
          style: TextStyle(fontWeight: FontWeight.w800),
        ),
      ),
      padding: const EdgeInsets.all(AppTokens.space3),
      child: ListView(
        children: [
          AppPanel(
            padding: const EdgeInsets.all(AppTokens.space3),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Enter the shop code',
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w800,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  'Ask the business owner for their '
                  '${AccountService.codeLength}-character shop code (shown '
                  'on the owner\'s Team page). The owner then approves '
                  'your request.',
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: extras.muted,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: AppTokens.space3),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: TextField(
                  controller: _codeController,
                  enabled: !_busy,
                  autofocus: true,
                  textCapitalization: TextCapitalization.characters,
                  textInputAction: TextInputAction.search,
                  maxLength: AccountService.codeLength,
                  inputFormatters: [
                    FilteringTextInputFormatter.allow(RegExp('[A-Za-z0-9]')),
                    _UpperCaseFormatter(),
                  ],
                  style: const TextStyle(
                    fontFamily: 'IBMPlexMono',
                    fontWeight: FontWeight.w700,
                    letterSpacing: 4,
                  ),
                  decoration: const InputDecoration(
                    labelText: 'Shop code',
                    hintText: 'ABC234',
                    counterText: '',
                  ),
                  onChanged: (v) {
                    _onCodeChanged(v);
                    setState(() {});
                  },
                  onSubmitted: (_) => codeReady ? _find() : null,
                ),
              ),
              const SizedBox(width: AppTokens.space2),
              Padding(
                padding: const EdgeInsets.only(top: AppTokens.space1),
                child: OutlinedButton(
                  onPressed: _busy || !codeReady ? null : _find,
                  child: const Text('Find'),
                ),
              ),
            ],
          ),
          if (_busy && found == null)
            const Padding(
              padding: EdgeInsets.all(AppTokens.space3),
              child: Center(child: CircularProgressIndicator()),
            ),
          if (_error != null) ...[
            const SizedBox(height: AppTokens.space2),
            Text(_error!, style: TextStyle(color: extras.danger)),
          ],
          if (found != null) ...[
            const SizedBox(height: AppTokens.space3),
            AppPanel(
              emphasized: true,
              padding: const EdgeInsets.all(AppTokens.space3),
              child: Row(
                children: [
                  Icon(Icons.storefront_outlined,
                      size: 24, color: extras.success),
                  const SizedBox(width: AppTokens.space2),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          found.name ?? 'Business',
                          style: theme.textTheme.titleMedium?.copyWith(
                            fontWeight: FontWeight.w800,
                          ),
                        ),
                        Text(
                          'Code ${found.code}',
                          style: TextStyle(
                            color: extras.muted,
                            fontFamily: 'IBMPlexMono',
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: AppTokens.space3),
            FilledButton(
              onPressed: _busy ? null : _send,
              child: _busy
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Text('Send join request'),
            ),
          ],
        ],
      ),
    );
  }
}

class _UpperCaseFormatter extends TextInputFormatter {
  @override
  TextEditingValue formatEditUpdate(
    TextEditingValue oldValue,
    TextEditingValue newValue,
  ) =>
      newValue.copyWith(text: newValue.text.toUpperCase());
}
