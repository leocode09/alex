import 'package:flutter/material.dart';
import '../services/pin_service.dart';
import '../ui/pages/auth/pin_entry_page.dart';

class PinProtection {
  static Future<bool> requirePin(
    BuildContext context, {
    String title = 'Authentication Required',
    String subtitle = 'Enter your PIN to continue',
  }) async {
    final result = await Navigator.push<bool>(
      context,
      MaterialPageRoute(
        builder: (context) => PinEntryPage(
          title: title,
          subtitle: subtitle,
          canGoBack: true,
        ),
        fullscreenDialog: true,
      ),
    );
    return result ?? false;
  }

  /// Asks for the PIN when [isRequired] says so.
  ///
  /// A device without any PIN (e.g. staff whose join request the owner
  /// has not approved yet — they may use the POS before the shop PIN is
  /// imported) has nothing to verify, so the action is allowed.
  static Future<bool> requirePinIfNeeded(
    BuildContext context, {
    required Future<bool> Function() isRequired,
    String title = 'Authentication Required',
    String subtitle = 'Enter your PIN to continue',
  }) async {
    if (!await PinService().isPinSet()) {
      return true;
    }

    final required = await isRequired();
    if (!required) {
      return true;
    }
    if (!context.mounted) {
      return false;
    }

    return requirePin(
      context,
      title: title,
      subtitle: subtitle,
    );
  }
}
