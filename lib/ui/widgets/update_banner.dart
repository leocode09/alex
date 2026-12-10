import 'dart:async';

import 'package:flutter/material.dart';

import '../../services/update_service.dart';
import '../design_system/app_theme_extensions.dart';
import '../design_system/app_tokens.dart';

/// Hosts the app's pages under an "update ready" strip.
///
/// Mounted in `MaterialApp.builder` (outside the Navigator, so it also
/// shows on gate pages such as account login). The strip is part of the
/// layout: it pushes the pages down instead of covering their app bars,
/// and the pages below lose the top inset the strip already handles.
///
/// The tree shape never changes when the strip appears or goes away, so
/// the Navigator below keeps its state.
class UpdateBannerHost extends StatelessWidget {
  const UpdateBannerHost({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<ReadyUpdate?>(
      valueListenable: UpdateService.instance.ready,
      builder: (context, update, _) => ValueListenableBuilder<String?>(
        valueListenable: UpdateBanner.dismissedVersion,
        builder: (context, dismissed, _) {
          final visible = update != null && update.version != dismissed;
          final reduceMotion =
              MediaQuery.maybeOf(context)?.disableAnimations ?? false;
          return Column(
            children: [
              AnimatedSize(
                duration: reduceMotion
                    ? Duration.zero
                    : const Duration(milliseconds: 200),
                curve: Curves.easeOutCubic,
                alignment: Alignment.topCenter,
                child: visible
                    ? UpdateBanner(update: update)
                    : const SizedBox(width: double.infinity),
              ),
              Expanded(
                child: MediaQuery.removePadding(
                  context: context,
                  removeTop: visible,
                  child: child,
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

/// The strip shown once [UpdateService] has downloaded and verified a
/// newer build: install now, or hide it until a newer build is staged.
class UpdateBanner extends StatelessWidget {
  const UpdateBanner({super.key, required this.update});

  final ReadyUpdate update;

  /// Version the user chose "Later" for in this session. A newer staged
  /// build shows the strip again; Settings → Check for Updates still
  /// offers the install.
  static final ValueNotifier<String?> dismissedVersion =
      ValueNotifier<String?>(null);

  @visibleForTesting
  static void resetDismissed() => dismissedVersion.value = null;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final extras = context.appExtras;
    final foreground = scheme.onPrimaryContainer;

    return Material(
      color: scheme.primaryContainer,
      shape: Border(
        bottom: BorderSide(color: extras.border, width: AppTokens.border),
      ),
      child: SafeArea(
        bottom: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(
            AppTokens.space3,
            AppTokens.space1,
            AppTokens.space2,
            AppTokens.space1,
          ),
          child: Row(
            children: [
              Icon(Icons.system_update_alt_rounded,
                  color: foreground, size: 20),
              const SizedBox(width: AppTokens.space2),
              Expanded(
                child: Text(
                  'ALEX ${update.version} is ready to install.',
                  style: theme.textTheme.labelLarge?.copyWith(
                    color: foreground,
                  ),
                ),
              ),
              TextButton(
                onPressed: () => dismissedVersion.value = update.version,
                style: TextButton.styleFrom(foregroundColor: foreground),
                child: const Text('Later'),
              ),
              const SizedBox(width: AppTokens.space1),
              FilledButton(
                onPressed: () => unawaited(UpdateService.instance.applyNow()),
                style: FilledButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(AppTokens.radiusM),
                  ),
                ),
                child: const Text('Install'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
