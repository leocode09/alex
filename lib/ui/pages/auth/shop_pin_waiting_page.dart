import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../models/account_state.dart';
import '../../../providers/account_provider.dart';
import '../../../providers/pin_unlock_provider.dart';
import '../../../services/pin_service.dart';
import '../../../services/shop_pin_service.dart';
import '../../design_system/app_theme_extensions.dart';
import '../../design_system/app_tokens.dart';
import '../../design_system/widgets/app_page_scaffold.dart';
import '../../design_system/widgets/app_panel.dart';

enum _WaitStatus { checking, notSet, error }

/// Approved staff without the owner's PIN wait here. The page listens to
/// the shop PIN doc while open (re-attaching with backoff after errors);
/// as soon as the PIN arrives it is imported and the router moves on.
class ShopPinWaitingPage extends ConsumerStatefulWidget {
  const ShopPinWaitingPage({super.key});

  @override
  ConsumerState<ShopPinWaitingPage> createState() => _ShopPinWaitingPageState();
}

class _ShopPinWaitingPageState extends ConsumerState<ShopPinWaitingPage> {
  static const Duration _baseRetry = Duration(seconds: 5);
  static const Duration _maxRetry = Duration(minutes: 2);

  /// Offline, Firestore answers from cache and then simply waits; say so
  /// after a while instead of "checking" forever (the listener stays).
  static const Duration _checkingTimeout = Duration(seconds: 12);

  StreamSubscription<ShopPinFetchResult>? _sub;
  Timer? _retryTimer;
  Timer? _checkingTimer;
  String? _listeningShopId;
  int _failures = 0;
  _WaitStatus _status = _WaitStatus.checking;
  String? _errorCode;
  bool _loggingOut = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _listen();
    });
  }

  @override
  void dispose() {
    _retryTimer?.cancel();
    _checkingTimer?.cancel();
    _sub?.cancel();
    super.dispose();
  }

  void _listen() {
    _retryTimer?.cancel();
    _retryTimer = null;
    _checkingTimer?.cancel();
    _checkingTimer = null;
    unawaited(_sub?.cancel());
    _sub = null;
    final account = ref.read(currentAccountStateProvider);
    final shopId = account.linkedShopId;
    _listeningShopId = shopId;
    if (shopId == null || !account.isStaff) {
      return;
    }
    setState(() {
      _status = _WaitStatus.checking;
      _errorCode = null;
    });
    _sub = ShopPinService().watch(shopId).listen(
          (result) => unawaited(_onResult(result)),
          onError: (Object e) => _onFailure('unknown'),
          onDone: () => _sub = null,
        );
    _checkingTimer = Timer(_checkingTimeout, () {
      if (mounted && _status == _WaitStatus.checking) {
        setState(() {
          _status = _WaitStatus.error;
          _errorCode = 'unavailable';
        });
      }
    });
  }

  Future<void> _onResult(ShopPinFetchResult result) async {
    switch (result.status) {
      case ShopPinLookup.found:
        _failures = 0;
        _checkingTimer?.cancel();
        // Import; the router leaves this page once the PIN is in place.
        await PinService().applyRemoteShopPin(
          ref.read(currentAccountStateProvider),
          result,
        );
        return;
      case ShopPinLookup.missing:
        if (result.fromCache) {
          // Only the local cache answered; keep "checking" until the
          // server does (or the listener errors).
          return;
        }
        _failures = 0;
        _checkingTimer?.cancel();
        if (mounted) setState(() => _status = _WaitStatus.notSet);
        return;
      case ShopPinLookup.error:
        _onFailure(result.errorCode ?? 'unknown');
        return;
    }
  }

  void _onFailure(String code) {
    _checkingTimer?.cancel();
    unawaited(_sub?.cancel());
    _sub = null;
    if (!mounted) return;
    setState(() {
      _status = _WaitStatus.error;
      _errorCode = code;
    });
    if (code == 'permission-denied' || code == 'firebase-unavailable') {
      // Retrying will not help until the account changes; the user can
      // tap "Check again" (or the account listener re-attaches).
      return;
    }
    final delayMs = math.min(
      _maxRetry.inMilliseconds,
      _baseRetry.inMilliseconds * math.pow(2, math.min(_failures, 6)).toInt(),
    );
    _failures++;
    _retryTimer?.cancel();
    _retryTimer = Timer(Duration(milliseconds: delayMs), () {
      if (mounted) _listen();
    });
  }

  void _checkAgain() {
    _failures = 0;
    _listen();
  }

  Future<void> _logOut() async {
    setState(() => _loggingOut = true);
    _retryTimer?.cancel();
    await _sub?.cancel();
    _sub = null;
    PinService().clearSessionVerified();
    ref.read(pinUnlockedProvider.notifier).state = false;
    try {
      await ref
          .read(accountServiceProvider)
          .logoutAccount()
          .timeout(const Duration(seconds: 10));
    } catch (_) {
      // Navigation below still lets the user sign in again.
    }
    if (mounted) {
      context.go('/account-login');
    }
  }

  String _message(AccountState account) {
    final shop = account.shopName ?? 'this shop';
    switch (_status) {
      case _WaitStatus.checking:
        return 'Checking for the shop PIN of $shop…';
      case _WaitStatus.notSet:
        return 'The owner of $shop has not set the shared PIN yet. This '
            'page continues automatically as soon as they do.';
      case _WaitStatus.error:
        switch (_errorCode) {
          case 'permission-denied':
            return 'This account cannot read the shop PIN yet. Ask the '
                'owner of $shop to check that your request is approved.';
          case 'resource-exhausted':
            return 'The server is busy right now. Retrying automatically.';
          case 'unavailable':
          case 'timeout':
          case 'deadline-exceeded':
            return "Can't reach the server — you may be offline. This "
                'page continues automatically once the PIN arrives.';
          default:
            return "Couldn't check the shop PIN"
                '${_errorCode == null ? '' : ' ($_errorCode)'}. '
                'Retrying automatically.';
        }
    }
  }

  @override
  Widget build(BuildContext context) {
    final account = ref.watch(currentAccountStateProvider);
    ref.listen<AccountState>(currentAccountStateProvider, (prev, next) {
      if (next.linkedShopId != _listeningShopId) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted) return;
          _failures = 0;
          _listen();
        });
      }
    });
    final extras = context.appExtras;
    final textTheme = Theme.of(context).textTheme;
    final isError = _status == _WaitStatus.error;
    return AppPageScaffold(
      padding: const EdgeInsets.all(AppTokens.space4),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 460),
          child: AppPanel(
            emphasized: true,
            padding: const EdgeInsets.all(AppTokens.space4),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  isError
                      ? Icons.cloud_off_outlined
                      : Icons.lock_clock_outlined,
                  size: 48,
                  color: isError
                      ? extras.warning
                      : Theme.of(context).colorScheme.primary,
                ),
                const SizedBox(height: AppTokens.space3),
                Text(
                  'Waiting for the shop PIN',
                  textAlign: TextAlign.center,
                  style: textTheme.titleLarge
                      ?.copyWith(fontWeight: FontWeight.w800),
                ),
                const SizedBox(height: AppTokens.space2),
                Text(
                  _message(account),
                  textAlign: TextAlign.center,
                  style: TextStyle(color: extras.muted),
                ),
                const SizedBox(height: AppTokens.space3),
                FilledButton.icon(
                  onPressed: _loggingOut || _status == _WaitStatus.checking
                      ? null
                      : _checkAgain,
                  icon: _status == _WaitStatus.checking
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.refresh),
                  label: const Text('Check again'),
                ),
                const SizedBox(height: AppTokens.space1),
                TextButton(
                  onPressed: _loggingOut ? null : _logOut,
                  child: const Text('Log out'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
