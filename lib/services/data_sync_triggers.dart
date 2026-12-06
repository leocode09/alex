import 'package:flutter/foundation.dart';

import 'cloud/cloud_sync_service.dart';
import 'lan_sync_service.dart';

/// Fan-out for "local data changed" notifications.
///
/// Both transports only mark themselves dirty and debounce a push; neither
/// starts or does network work inline (starting/stopping is the
/// `SyncCoordinator`'s job), so awaiting [trigger] never blocks a mutation.
class DataSyncTriggers {
  const DataSyncTriggers._();

  static Future<void> trigger({required String reason}) async {
    final normalizedReason = reason.trim().isEmpty ? 'update' : reason.trim();
    _safeTrigger(
      'lan',
      () => LanSyncService().triggerSync(reason: normalizedReason),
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
