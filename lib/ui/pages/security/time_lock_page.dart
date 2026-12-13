import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../helpers/pin_protection.dart';

import '../../../providers/time_tamper_provider.dart';
import '../../../services/time_tamper_service.dart';
import '../../design_system/app_theme_extensions.dart';
import '../../design_system/app_tokens.dart';
import '../../design_system/widgets/app_page_scaffold.dart';
import '../../design_system/widgets/app_panel.dart';

/// Shown when the device clock was moved. The user corrects the clock and
/// continues; with a PIN on the device, continuing needs the PIN (so a
/// cashier cannot roll the date back unnoticed). Detection re-arms from a
/// fresh baseline and keeps running.
class TimeLockPage extends ConsumerStatefulWidget {
  const TimeLockPage({super.key, this.hasPin = false});

  final bool hasPin;

  @override
  ConsumerState<TimeLockPage> createState() => _TimeLockPageState();
}

class _TimeLockPageState extends ConsumerState<TimeLockPage> {
  final TimeTamperService _service = TimeTamperService();
  bool _busy = false;

  Future<void> _continue() async {
    if (widget.hasPin) {
      final ok = await PinProtection.requirePin(
        context,
        title: 'Clock changed',
        subtitle: 'Enter the PIN to continue',
      );
      if (!ok || !mounted) return;
    }
    setState(() => _busy = true);
    await _service.clearTamper();
    if (!mounted) return;
    ref.read(timeTamperProvider.notifier).state = null;
    setState(() => _busy = false);
    context.go('/');
  }

  @override
  Widget build(BuildContext context) {
    final tamper = ref.watch(timeTamperProvider);
    final extras = context.appExtras;
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    return PopScope(
      canPop: false,
      child: AppPageScaffold(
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
                  Icon(Icons.schedule_rounded, size: 48, color: extras.warning),
                  const SizedBox(height: AppTokens.space3),
                  Text(
                    'Check the date and time',
                    textAlign: TextAlign.center,
                    style: textTheme.titleLarge
                        ?.copyWith(fontWeight: FontWeight.w800),
                  ),
                  const SizedBox(height: AppTokens.space2),
                  Text(
                    "This device's clock or time zone changed. Set the "
                    'correct date, time and time zone, then continue. '
                    'ALEX keeps checking the clock.',
                    textAlign: TextAlign.center,
                    style: TextStyle(color: extras.muted),
                  ),
                  if (tamper != null) ...[
                    const SizedBox(height: AppTokens.space3),
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(AppTokens.space2),
                      decoration: BoxDecoration(
                        color: extras.panelAlt,
                        borderRadius: BorderRadius.circular(AppTokens.radiusM),
                        border: Border.all(
                          color: extras.border,
                          width: AppTokens.border,
                        ),
                      ),
                      child: Text(
                        tamper.reason,
                        textAlign: TextAlign.center,
                        style: textTheme.bodySmall
                            ?.copyWith(color: scheme.onSurface),
                      ),
                    ),
                  ],
                  const SizedBox(height: AppTokens.space4),
                  SizedBox(
                    width: double.infinity,
                    child: OutlinedButton.icon(
                      onPressed: _busy ? null : _service.openDateTimeSettings,
                      icon: const Icon(Icons.settings_outlined),
                      label: const Text('Open date & time settings'),
                    ),
                  ),
                  const SizedBox(height: AppTokens.space2),
                  SizedBox(
                    width: double.infinity,
                    child: FilledButton(
                      onPressed: _busy ? null : _continue,
                      child: Text(widget.hasPin
                          ? 'Enter PIN to continue'
                          : 'Date and time are correct'),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
