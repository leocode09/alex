import 'package:flutter/material.dart';

import '../../../../services/pin_service.dart';
import '../../../design_system/app_theme_extensions.dart';
import '../../../design_system/app_tokens.dart';
import '../../../design_system/widgets/app_panel.dart';

/// Edits PIN preferences (requirement + group visibility) from the one
/// catalogue in [PinFeatures]. Shared by first-run PIN setup and the
/// PIN Preferences page.
///
/// [values] is the full stored map; [onChanged] receives a new full map
/// (unknown keys are carried through untouched).
class PinPreferencesEditor extends StatelessWidget {
  const PinPreferencesEditor({
    super.key,
    required this.values,
    required this.onChanged,
    this.showVisibility = true,
    this.enabled = true,
  });

  final Map<String, bool> values;
  final ValueChanged<Map<String, bool>> onChanged;

  /// Show the "show in the app" switch on groups that can be hidden.
  final bool showVisibility;

  /// False shows [values] without letting them change (a phone that
  /// follows the default).
  final bool enabled;

  bool _required(String key) =>
      values[key] ?? PinFeatures.defaults[key] ?? false;

  bool _groupVisible(PinFeatureGroup g) =>
      g.keys.any((k) => values[PinState.visibleKey(k)] ?? true);

  void _set(String key, bool value) => onChanged({...values, key: value});

  // Legacy keys too, so staff phones on older releases follow the switch.
  void _setGroupVisible(PinFeatureGroup g, bool visible) => onChanged({
        ...values,
        for (final k in g.visibilityKeys) PinState.visibleKey(k): visible,
      });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final extras = context.appExtras;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final group in PinFeatures.groups) ...[
          Padding(
            padding: const EdgeInsets.fromLTRB(
              AppTokens.space1,
              AppTokens.space3,
              AppTokens.space1,
              AppTokens.space2,
            ),
            child: Row(
              children: [
                Icon(group.icon, size: 18, color: theme.colorScheme.primary),
                const SizedBox(width: AppTokens.space2),
                Text(
                  group.title,
                  style: theme.textTheme.titleSmall?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ],
            ),
          ),
          AppPanel(
            padding: EdgeInsets.zero,
            child: Column(
              children: [
                if (showVisibility && group.canHide) ...[
                  SwitchListTile(
                    title: Text(group.hideLabel!),
                    subtitle: Text(
                      _groupVisible(group)
                          ? 'Shown in the app'
                          : 'Hidden from navigation',
                      style: TextStyle(color: extras.muted),
                    ),
                    value: _groupVisible(group),
                    onChanged:
                        enabled ? (v) => _setGroupVisible(group, v) : null,
                  ),
                  Divider(height: 1, color: extras.border),
                ],
                for (final f in group.features)
                  SwitchListTile(
                    title: Text(f.title),
                    subtitle: Text(
                      f.subtitle,
                      style: TextStyle(color: extras.muted),
                    ),
                    value: _required(f.key),
                    onChanged: enabled ? (v) => _set(f.key, v) : null,
                  ),
              ],
            ),
          ),
        ],
      ],
    );
  }
}
