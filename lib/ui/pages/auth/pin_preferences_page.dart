import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';

import '../../../helpers/pin_protection.dart';
import '../../../services/pin_service.dart';
import '../../design_system/app_theme_extensions.dart';
import '../../design_system/app_tokens.dart';
import '../../design_system/widgets/app_page_scaffold.dart';
import 'widgets/pin_preferences_editor.dart';

/// Where the PIN is required, and which parts of the app are shown.
///
/// Changing these turns protections off for every staff device, so the
/// current PIN is always asked first.
class PinPreferencesPage extends StatefulWidget {
  const PinPreferencesPage({super.key});

  @override
  State<PinPreferencesPage> createState() => _PinPreferencesPageState();
}

class _PinPreferencesPageState extends State<PinPreferencesPage> {
  final PinService _pinService = PinService();
  Map<String, bool>? _values;
  Map<String, bool> _saved = const {};
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _open());
  }

  Future<void> _open() async {
    if (!await _pinService.canManagePinSettings()) {
      if (mounted) context.go('/settings');
      return;
    }
    if (!mounted) return;
    if (await _pinService.isPinSet()) {
      if (!mounted) return;
      final ok = await PinProtection.requirePin(
        context,
        title: 'PIN Preferences',
        subtitle: 'Enter your PIN to change PIN settings',
      );
      if (!mounted) return;
      if (!ok) {
        _leave();
        return;
      }
    }
    final prefs = await _pinService.getPinPreferences();
    if (!mounted) return;
    setState(() {
      _values = prefs;
      _saved = prefs;
    });
  }

  void _leave() {
    if (context.canPop()) {
      context.pop();
    } else {
      context.go('/settings');
    }
  }

  Future<void> _save() async {
    final values = _values;
    if (values == null || _saving) return;
    setState(() => _saving = true);
    final ok = await _pinService.updatePinPreferences(values);
    if (!mounted) return;
    setState(() => _saving = false);
    final messenger = ScaffoldMessenger.of(context);
    if (!ok) {
      messenger.showSnackBar(
        const SnackBar(content: Text('Only the shop owner can change PIN settings.')),
      );
      return;
    }
    messenger.showSnackBar(
      const SnackBar(content: Text('PIN preferences saved.')),
    );
    _leave();
  }

  @override
  Widget build(BuildContext context) {
    final values = _values;
    final dirty = values != null && !mapEquals(values, _saved);
    return AppPageScaffold(
      title: 'PIN Preferences',
      padding: EdgeInsets.zero,
      bottomNavigationBar: values == null
          ? null
          : SafeArea(
              child: Padding(
                padding: const EdgeInsets.all(AppTokens.space3),
                child: FilledButton(
                  onPressed: dirty && !_saving ? _save : null,
                  child: Text(_saving ? 'Saving…' : 'Save'),
                ),
              ),
            ),
      child: values == null
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.all(AppTokens.space3),
              children: [
                Text(
                  'Choose where the PIN is asked and what is shown. Staff '
                  'devices follow these settings.',
                  style: Theme.of(context)
                      .textTheme
                      .bodyMedium
                      ?.copyWith(color: context.appExtras.muted),
                ),
                PinPreferencesEditor(
                  values: values,
                  onChanged: (next) => setState(() => _values = next),
                ),
              ],
            ),
    );
  }
}
