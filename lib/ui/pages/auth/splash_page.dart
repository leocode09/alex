import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../providers/account_provider.dart';
import '../../../providers/pin_unlock_provider.dart';
import '../../../services/pin_service.dart';
import '../../design_system/app_theme_extensions.dart';
import '../../design_system/app_tokens.dart';
import '../../design_system/widgets/app_page_scaffold.dart';

/// Neutral boot screen shown while the account / local PIN state is
/// being restored. The router leaves it as soon as the state is known;
/// if that takes unusually long, a "Log out" escape appears.
class SplashPage extends ConsumerStatefulWidget {
  const SplashPage({super.key});

  /// How long before the "Log out" escape hatch is offered.
  static const Duration logoutDelay = Duration(seconds: 10);

  @override
  ConsumerState<SplashPage> createState() => _SplashPageState();
}

class _SplashPageState extends ConsumerState<SplashPage> {
  Timer? _timer;
  bool _showLogout = false;
  bool _loggingOut = false;

  @override
  void initState() {
    super.initState();
    _timer = Timer(SplashPage.logoutDelay, () {
      if (mounted) setState(() => _showLogout = true);
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _logOut() async {
    setState(() => _loggingOut = true);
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
    if (!mounted) return;
    setState(() => _loggingOut = false);
    context.go('/account-login');
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final extras = context.appExtras;
    final textTheme = Theme.of(context).textTheme;
    return AppPageScaffold(
      padding: const EdgeInsets.all(AppTokens.space4),
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 72,
              height: 72,
              decoration: BoxDecoration(
                color: scheme.primaryContainer,
                shape: BoxShape.circle,
              ),
              alignment: Alignment.center,
              child: Icon(
                Icons.point_of_sale_rounded,
                size: 36,
                color: scheme.onPrimaryContainer,
              ),
            ),
            const SizedBox(height: AppTokens.space3),
            Text(
              'ALEX',
              style: textTheme.titleLarge?.copyWith(
                fontWeight: FontWeight.w800,
                letterSpacing: 1.2,
              ),
            ),
            const SizedBox(height: AppTokens.space4),
            const SizedBox(
              width: 24,
              height: 24,
              child: CircularProgressIndicator(strokeWidth: 2.5),
            ),
            if (_showLogout) ...[
              const SizedBox(height: AppTokens.space4),
              Text(
                'Still loading your account…',
                textAlign: TextAlign.center,
                style: textTheme.bodyMedium?.copyWith(color: extras.muted),
              ),
              const SizedBox(height: AppTokens.space1),
              TextButton(
                onPressed: _loggingOut ? null : _logOut,
                child: const Text('Log out'),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
