import 'package:flutter/material.dart';
import '../app_tokens.dart';
import '../app_theme_extensions.dart';

/// Flat, opaque, bordered surface for cards, rows and form groups.
///
/// It is a [Material], so ink from children (ListTile, InkWell, buttons)
/// paints on it and stays visible, and [onTap] uses a regular [InkWell]
/// under the content: buttons inside a tappable panel still get their own
/// taps.
class AppPanel extends StatelessWidget {
  final Widget child;
  final EdgeInsetsGeometry padding;
  final EdgeInsetsGeometry? margin;

  /// Kept for existing callers. Panels are opaque now, so an emphasized
  /// panel looks like any other one.
  final bool emphasized;

  /// Thicker, stronger outline (selected or highlighted panels).
  final bool outlinedStrong;

  /// Fill override; defaults to the theme's panel colour.
  final Color? color;
  final VoidCallback? onTap;

  const AppPanel({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(AppTokens.space3),
    this.margin,
    this.emphasized = false,
    this.outlinedStrong = false,
    this.color,
    this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final extras = context.appExtras;
    final shape = RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(AppTokens.radiusL),
      side: BorderSide(
        color: outlinedStrong ? extras.borderStrong : extras.border,
        width: outlinedStrong ? AppTokens.borderStrong : AppTokens.border,
      ),
    );

    Widget content = Padding(padding: padding, child: child);
    if (onTap != null) {
      content = InkWell(onTap: onTap, customBorder: shape, child: content);
    }

    final Widget panel = Material(
      color: color ?? extras.panel,
      shape: shape,
      clipBehavior: Clip.antiAlias,
      child: content,
    );

    final margin = this.margin;
    if (margin != null) {
      return Padding(padding: margin, child: panel);
    }
    return panel;
  }
}
