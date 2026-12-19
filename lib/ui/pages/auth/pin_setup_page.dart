import 'dart:async';

import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';

import '../../../services/cloud/account_service.dart';
import '../../../services/pin_service.dart';
import '../../../services/pin_state.dart';
import '../../../services/shop_pin_service.dart';
import '../../design_system/app_theme_extensions.dart';
import '../../design_system/app_tokens.dart';
import '../../design_system/widgets/app_page_scaffold.dart';
import '../../design_system/widgets/pin_keypad.dart';
import 'widgets/pin_preferences_editor.dart';

/// Creates the PIN (then picks where it is required), or changes it
/// (`isChangingPin`, preferences kept).
class PinSetupPage extends StatefulWidget {
  final bool isChangingPin;

  const PinSetupPage({
    super.key,
    this.isChangingPin = false,
  });

  @override
  State<PinSetupPage> createState() => _PinSetupPageState();
}

class _PinSetupPageState extends State<PinSetupPage> {
  final PinService _pinService = PinService();
  String _pin = '';
  String _confirmPin = '';
  bool _isConfirming = false;
  bool _mismatch = false;
  bool _showPreferences = false;
  bool _saving = false;
  bool _checkingShopPin = false;
  Map<String, bool> _preferences = const {};

  /// The choices are the staff settings of the owner's shop.
  bool _forShop = false;
  Timer? _confirmTimer;

  /// Set when the shop's existing PIN could not be checked (offline / over
  /// quota). Creating a PIN stays blocked so a new device never replaces
  /// the PIN staff already use.
  bool _shopPinCheckFailed = false;
  List<String> _digits = PinKeypad.shuffledDigits();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!await _pinService.canManagePinSettings()) {
        if (mounted) context.go('/');
        return;
      }
      if (!widget.isChangingPin) {
        await _adoptExistingShopPin();
      }
    });
  }

  @override
  void dispose() {
    _confirmTimer?.cancel();
    super.dispose();
  }

  /// An owner on a new device: the shop may already have a PIN. Fetch it
  /// first (the router moves on once it is imported) instead of letting
  /// a new PIN silently replace the one staff already use.
  Future<void> _adoptExistingShopPin() async {
    final account = AccountService().current;
    final shopId = account.linkedShopId;
    if (!account.isOwner || !isShopPinGated(account) || shopId == null) {
      return;
    }
    if (mounted) {
      setState(() {
        _checkingShopPin = true;
        _shopPinCheckFailed = false;
      });
    }
    final result = await ShopPinService().fetch(shopId);
    // Found: imported, and the router moves on. Missing on the server:
    // this owner creates the shop's first PIN.
    await _pinService.applyRemoteShopPin(account, result);
    final confirmedMissing =
        result.status == ShopPinLookup.missing && !result.fromCache;
    if (mounted) {
      setState(() {
        _checkingShopPin =
            result.status != ShopPinLookup.found && !confirmedMissing;
        _shopPinCheckFailed = _checkingShopPin;
      });
    }
  }

  void _onDigit(String digit) {
    if (_checkingShopPin || _saving) return;
    if (!_isConfirming) {
      if (_pin.length >= 4) return;
      setState(() {
        _pin += digit;
        _mismatch = false;
      });
      if (_pin.length == 4) {
        _confirmTimer?.cancel();
        _confirmTimer = Timer(const Duration(milliseconds: 250), () {
          if (!mounted) return;
          setState(() {
            _isConfirming = true;
            _digits = PinKeypad.shuffledDigits();
          });
        });
      }
      return;
    }
    if (_confirmPin.length >= 4) return;
    setState(() => _confirmPin += digit);
    if (_confirmPin.length == 4) {
      _verifyPins();
    }
  }

  void _onDelete() {
    setState(() {
      if (!_isConfirming) {
        if (_pin.isNotEmpty) _pin = _pin.substring(0, _pin.length - 1);
      } else if (_confirmPin.isNotEmpty) {
        _confirmPin = _confirmPin.substring(0, _confirmPin.length - 1);
      }
    });
  }

  Future<void> _verifyPins() async {
    if (_pin != _confirmPin) {
      setState(() {
        _mismatch = true;
        _pin = '';
        _confirmPin = '';
        _isConfirming = false;
        _digits = PinKeypad.shuffledDigits();
      });
      return;
    }
    if (widget.isChangingPin) {
      await _saveChangedPin();
      return;
    }
    final prefs = await _pinService.preferencesForSetup();
    if (!mounted) return;
    setState(() {
      _forShop = _pinService.layoutShopId != null;
      _preferences = prefs;
      _showPreferences = true;
    });
  }

  Future<void> _saveChangedPin() async {
    setState(() => _saving = true);
    final saved = await _pinService.updatePin(_pin);
    if (!mounted) return;
    setState(() => _saving = false);
    final messenger = ScaffoldMessenger.of(context);
    if (!saved) {
      messenger.showSnackBar(
        const SnackBar(
            content: Text('Only the shop owner can change the PIN.')),
      );
      return;
    }
    messenger.showSnackBar(const SnackBar(content: Text('PIN changed.')));
    // Pop only this page: if the gate redirected meanwhile, popping would
    // act on the redirected stack instead of returning to Settings.
    if (ModalRoute.of(context)?.isCurrent ?? false) {
      context.pop();
    }
  }

  Future<void> _savePinWithPreferences() async {
    if (_saving) return;
    setState(() => _saving = true);
    final saved = await _pinService.setPin(_pin, preferences: _preferences);
    if (!mounted) return;
    setState(() => _saving = false);
    if (!saved) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Only the shop owner can set the PIN.')),
      );
      return;
    }
    context.go('/');
  }

  @override
  Widget build(BuildContext context) {
    if (_showPreferences) {
      return _buildPreferencesScreen();
    }
    final theme = Theme.of(context);
    final extras = context.appExtras;
    final changing = widget.isChangingPin;
    final title = _isConfirming
        ? (changing ? 'Confirm new PIN' : 'Confirm PIN')
        : (changing ? 'Change PIN' : 'Create PIN');
    final String subtitle;
    if (_mismatch) {
      subtitle = 'The PINs did not match. Start again.';
    } else if (_isConfirming) {
      subtitle = 'Enter the PIN again to confirm';
    } else if (changing) {
      subtitle = 'Choose a new 4-digit PIN';
    } else if (_shopPinCheckFailed) {
      subtitle = 'Could not check for an existing shop PIN. '
          'Connect to the internet and try again.';
    } else if (_checkingShopPin) {
      subtitle = 'Checking for an existing shop PIN…';
    } else {
      subtitle = 'Create a 4-digit PIN to secure ALEX';
    }

    return Scaffold(
      appBar: changing ? AppBar(title: const Text('Change PIN')) : null,
      body: SafeArea(
        child: LayoutBuilder(
          builder: (context, constraints) => SingleChildScrollView(
            child: ConstrainedBox(
              constraints: BoxConstraints(minHeight: constraints.maxHeight),
              child: Padding(
                padding: const EdgeInsets.all(AppTokens.space4),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Icon(Icons.lock_outline,
                        size: 64, color: theme.colorScheme.primary),
                    const SizedBox(height: AppTokens.space3),
                    Text(
                      title,
                      style: theme.textTheme.headlineSmall?.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: AppTokens.space2),
                    Text(
                      subtitle,
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: _mismatch ? extras.danger : extras.muted,
                      ),
                      textAlign: TextAlign.center,
                    ),
                    if (_shopPinCheckFailed) ...[
                      const SizedBox(height: AppTokens.space3),
                      OutlinedButton.icon(
                        onPressed: _adoptExistingShopPin,
                        icon: const Icon(Icons.refresh),
                        label: const Text('Try again'),
                      ),
                    ],
                    const SizedBox(height: AppTokens.space5),
                    PinDots(
                      filled: _isConfirming ? _confirmPin.length : _pin.length,
                    ),
                    const SizedBox(height: AppTokens.space5),
                    PinKeypad(
                      digits: _digits,
                      onDigit: _onDigit,
                      onDelete: _onDelete,
                      enabled: !_checkingShopPin && !_saving,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildPreferencesScreen() {
    return AppPageScaffold(
      appBar: AppBar(
        title: const Text('Where to ask for the PIN'),
        automaticallyImplyLeading: false,
      ),
      padding: EdgeInsets.zero,
      bottomNavigationBar: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(AppTokens.space3),
          child: FilledButton(
            onPressed: _saving ? null : _savePinWithPreferences,
            child: Text(_saving ? 'Saving…' : 'Finish setup'),
          ),
        ),
      ),
      child: ListView(
        padding: const EdgeInsets.all(AppTokens.space3),
        children: [
          Text(
            _forShop
                ? 'These apply to staff phones. Your own phone keeps full '
                    'access. You can change both, and give any phone its own '
                    'settings, in Settings → Security → PIN Preferences.'
                : 'You can change these later in Settings → Security → '
                    'PIN Preferences.',
            style: Theme.of(context)
                .textTheme
                .bodyMedium
                ?.copyWith(color: context.appExtras.muted),
          ),
          PinPreferencesEditor(
            values: _preferences,
            showVisibility: false,
            onChanged: (next) => setState(() => _preferences = next),
          ),
        ],
      ),
    );
  }
}
