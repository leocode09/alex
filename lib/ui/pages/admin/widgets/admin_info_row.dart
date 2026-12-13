import 'package:flutter/material.dart';

import '../../../design_system/app_theme_extensions.dart';
import '../../../design_system/app_tokens.dart';

/// One "label: value" line of the admin detail pages. The value is
/// selectable, or a link when [onTap] is set; [mono] suits ids.
class AdminInfoRow extends StatelessWidget {
  final String label;
  final String value;
  final bool mono;
  final VoidCallback? onTap;

  const AdminInfoRow(
    this.label,
    this.value, {
    super.key,
    this.mono = false,
    this.onTap,
  });

  /// Width of the label column, shared by every admin detail page.
  static const double labelWidth = 120;

  @override
  Widget build(BuildContext context) {
    final extras = context.appExtras;
    final valueStyle = TextStyle(
      fontFamily: mono ? AppTokens.fontMono : null,
      color: onTap != null ? Theme.of(context).colorScheme.primary : null,
      fontWeight: onTap != null ? FontWeight.w600 : null,
    );
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: labelWidth,
            child: Text(label, style: TextStyle(color: extras.muted)),
          ),
          Expanded(
            child: onTap != null
                ? InkWell(onTap: onTap, child: Text(value, style: valueStyle))
                : SelectableText(value, style: valueStyle),
          ),
        ],
      ),
    );
  }
}
