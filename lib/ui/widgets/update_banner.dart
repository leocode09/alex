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
    final service = UpdateService.instance;
    return ListenableBuilder(
      listenable: Listenable.merge(
        [
          service.ready,
          service.activity,
          service.silentInstall,
          service.installing,
          UpdateBanner.dismissedVersion,
        ],
      ),
      builder: (context, _) {
        final update = service.ready.value;
        final activity = service.activity.value;
        final showProgress = activity.userInitiated &&
            (activity.phase == UpdatePhase.downloading ||
                activity.phase == UpdatePhase.failed);
        final showReady = update != null &&
            update.version != UpdateBanner.dismissedVersion.value;
        final visible = showProgress || showReady;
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
              child: showProgress
                  ? UpdateProgressStrip(activity: activity)
                  : showReady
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
    );
  }
}

/// Shown while a download the user asked for runs, or after it failed.
class UpdateProgressStrip extends StatelessWidget {
  const UpdateProgressStrip({super.key, required this.activity});

  final UpdateActivity activity;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final failed = activity.phase == UpdatePhase.failed;
    final progress = activity.progress;
    final version = activity.version == null ? '' : ' ${activity.version}';
    final label = failed
        ? (activity.message ?? 'The update download failed.')
        : progress == null
            ? 'Downloading ALEX$version…'
            : 'Downloading ALEX$version… ${(progress * 100).round()}%';
    return _Strip(
      icon: failed ? Icons.error_outline : Icons.downloading_rounded,
      label: label,
      footer: failed
          ? null
          : LinearProgressIndicator(
              value: progress,
              minHeight: 3,
              backgroundColor: scheme.surfaceContainerHighest,
            ),
      actions: [
        if (failed)
          TextButton(
            onPressed: UpdateService.instance.dismissActivity,
            style: TextButton.styleFrom(
              foregroundColor: scheme.onPrimaryContainer,
            ),
            child: const Text('Close'),
          ),
      ],
    );
  }
}

/// Shared layout of the update strips.
class _Strip extends StatelessWidget {
  const _Strip({
    required this.icon,
    required this.label,
    this.actions = const [],
    this.footer,
  });

  final IconData icon;
  final String label;
  final List<Widget> actions;
  final Widget? footer;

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
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(
                AppTokens.space3,
                AppTokens.space1,
                AppTokens.space2,
                AppTokens.space1,
              ),
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 40),
                child: Row(
                  children: [
                    Icon(icon, color: foreground, size: 20),
                    const SizedBox(width: AppTokens.space2),
                    Expanded(
                      child: Text(
                        label,
                        style: theme.textTheme.labelLarge?.copyWith(
                          color: foreground,
                        ),
                      ),
                    ),
                    ...actions,
                  ],
                ),
              ),
            ),
            if (footer != null) footer!,
          ],
        ),
      ),
    );
  }
}

/// The strip shown once [UpdateService] has downloaded and verified a
/// newer build: install now, or hide it until a newer build is staged.
class UpdateBanner extends StatefulWidget {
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
  State<UpdateBanner> createState() => _UpdateBannerState();
}

class _UpdateBannerState extends State<UpdateBanner> {
  String? _hint;
  bool _opening = false;

  Future<void> _install() async {
    if (_opening) return;
    setState(() {
      _opening = true;
      _hint = null;
    });
    final result = await UpdateService.instance.applyNow();
    if (!mounted) return;
    setState(() {
      _opening = false;
      _hint = switch (result) {
        ApplyResult.permissionNeeded =>
          'Allow ALEX to install apps in the screen that opened, then tap Install again.',
        ApplyResult.failed =>
          'The installer could not open. Try again, or download ALEX again from the Share App link.',
        _ => null,
      };
    });
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final foreground = scheme.onPrimaryContainer;
    final service = UpdateService.instance;
    // "1.1.3", without the build code.
    final version = widget.update.version.split('+').first;
    if (service.installing.value) {
      return _Strip(
        icon: Icons.downloading_rounded,
        label: 'Updating ALEX to $version…',
        footer: LinearProgressIndicator(
          minHeight: 3,
          backgroundColor: scheme.surfaceContainerHighest,
        ),
      );
    }
    // Android 12+: it installs itself once the app is left.
    final automatic = service.silentInstall.value;
    return _Strip(
      icon: Icons.system_update_alt_rounded,
      label: _hint ??
          (automatic
              ? 'ALEX $version installs when you leave the app.'
              : 'ALEX $version is ready to install.'),
      actions: [
        TextButton(
          onPressed: () =>
              UpdateBanner.dismissedVersion.value = widget.update.version,
          style: TextButton.styleFrom(foregroundColor: foreground),
          child: const Text('Later'),
        ),
        const SizedBox(width: AppTokens.space1),
        FilledButton(
          onPressed: _opening ? null : _install,
          style: FilledButton.styleFrom(
            visualDensity: VisualDensity.compact,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(AppTokens.radiusM),
            ),
          ),
          child: Text(automatic ? 'Update now' : 'Install'),
        ),
      ],
    );
  }
}
