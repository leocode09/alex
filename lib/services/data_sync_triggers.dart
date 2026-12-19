import 'package:flutter/foundation.dart';

import 'bluetooth_sync_service.dart';
import 'cloud/cloud_sync_service.dart';
import 'lan_sync_service.dart';

/// Fan-out for "local data changed" notifications.
///
/// Every transport only marks itself dirty and debounces a push; none
/// starts or does network work inline (starting/stopping is the
/// `SyncCoordinator`'s job). [trigger] is synchronous and fire-and-forget:
/// it returns nothing to await, so it can never hold up a mutation.
class DataSyncTriggers {
  const DataSyncTriggers._();

  static void trigger({required String reason}) {
    final normalizedReason = reason.trim().isEmpty ? 'update' : reason.trim();
    _safeTrigger(
      'lan',
      () => LanSyncService().triggerSync(reason: normalizedReason),
    );
    _safeTrigger(
      'bluetooth',
      () => BluetoothSyncService().triggerSync(reason: normalizedReason),
    );
    _safeTrigger(
      'cloud',
      () => CloudSyncService().triggerSync(reason: normalizedReason),
    );
  }

  static void _safeTrigger(String label, void Function() run) {
    try {
      run();
    } catch (e) {
      if (kDebugMode) {
        debugPrint('DataSyncTriggers: $label trigger failed: $e');
      }
    }
  }
}
