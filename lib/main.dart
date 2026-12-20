import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'models/sync_data.dart';
import 'providers/receipt_provider.dart';
import 'repositories/sale_repository.dart';
import 'providers/theme_mode_provider.dart';
import 'routes.dart';
import 'services/data_slot.dart';
import 'services/admin/admin_auth_service.dart';
import 'services/admin/device_heartbeat_service.dart';
import 'services/admin/install_id_service.dart';
import 'services/admin/license_service.dart';
import 'services/admin/usage_recorder.dart';
import 'services/app_activity.dart';
import 'services/cloud/firebase_init.dart';
import 'services/diag/freeze_watch.dart';
import 'services/identity_label.dart';
import 'services/sync_event_bus.dart';
import 'services/sync_service.dart';
import 'services/update_service.dart';
import 'ui/themes/app_theme.dart';
import 'ui/widgets/sync_coordinator_scope.dart';
import 'ui/widgets/time_tamper_watcher.dart';
import 'ui/widgets/update_banner.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  unawaited(FreezeWatch.instance.start());
  // Idle mode after a while in the background (no reloads, gathered peer
  // imports, paused cloud listeners): see AppActivity.
  AppActivity.instance.attach();
  WidgetsBinding.instance
      .addPostFrameCallback((_) => FreezeWatch.mark('first frame'));

  FlutterError.onError = (details) {
    FlutterError.presentError(details);
    debugPrint('Uncaught Flutter error: ${details.exceptionAsString()}');
  };
  WidgetsBinding.instance.platformDispatcher.onError = (error, stack) {
    debugPrint('Uncaught async error: $error\n$stack');
    return true;
  };

  // Firebase init is best-effort and never blocks boot. If it fails
  // (misconfigured, offline, unsupported platform) the cloud sync UI
  // shows a "disabled" state and the app continues fully offline.
  // It runs in the background so the first frame is never gated on the
  // native Firebase handshake; dependent services await it themselves
  // (AccountService awaits FirebaseInit.ensureInitialized() before
  // deciding availability, and heartbeat/usage are chained below).
  // Which shop's data this phone uses (owners of several shops switch),
  // before anything reads shop data.
  await DataSlot.load();
  unawaited(_bootstrapBackgroundServices());

  // One quick local read so the first frame already has the saved theme.
  await ThemeModeNotifier.preload();

  runApp(
    const ProviderScope(
      child: POSApp(),
    ),
  );
}

/// Boot-time background work that must not block the first frame.
///
/// Ordering inside this function mirrors the previous blocking boot
/// sequence: Firebase first, then the stable install id, then the
/// best-effort heartbeat / usage / update tasks that rely on them.
/// Sync transports are not started here: [SyncCoordinatorScope] starts
/// and stops them from the account / license state.
Future<void> _bootstrapBackgroundServices() async {
  // Shop currency for money formatted outside widgets (printing).
  unawaited(ReceiptSettings.restoreMoneyFormat());
  await IdentityLabel.initialize();
  await FirebaseInit.ensureInitialized();
  unawaited(AdminAuthService().clearStaleSession());

  // Assign a stable install id and begin heartbeating / usage tracking.
  // All three are best-effort and never block UI.
  await InstallIdService.ensure();
  // After the install id exists (the repair tells this phone's own
  // payments apart by it).
  unawaited(_repairRepaymentRows());
  unawaited(DeviceHeartbeatService().start());
  unawaited(UsageRecorder().start());
  unawaited(UsageRecorder().recordAppOpen());

  unawaited(UpdateService.instance.start());

  // The license stream may have kick-started before Firebase finished
  // initializing (it reads FirebaseInit.available once and emits
  // "unrestricted"); nudge it so listeners attach now that the real
  // availability is known. AccountService handles this itself by
  // awaiting FirebaseInit.ensureInitialized() in its reattach path.
  if (FirebaseInit.available) {
    unawaited(LicenseService().refresh());
  }
}

/// Rebuilds receipts' paid amounts from the payment log once per start,
/// repairing a crash or failed write between a repayment's log entry and
/// its sale rows (on a phone without sync no import would do it). Runs in
/// the import queue, so an import landing meanwhile is never overwritten;
/// only rows of this phone's own payments get a new timestamp.
///
/// Waits until the app has opened: on Android the UI isolate runs on the
/// main thread, so start-up work competes with the first screens (a busy
/// shop's start screen once froze into "ALEX isn't responding").
Future<void> _repairRepaymentRows() async {
  await Future<void>.delayed(const Duration(seconds: 20));
  try {
    final deviceId = await InstallIdService.ensure();
    final raised = await SyncService.runExclusive(
      () => SaleRepository().repairPaymentRows(deviceId: deviceId),
    );
    if (raised.isNotEmpty) {
      SyncEventBus.instance.emit(
        reason: 'payments_reconciled',
        collections: {SyncCollections.sales},
      );
    }
  } catch (e) {
    debugPrint('Repayment repair skipped: $e');
  }
}

class POSApp extends ConsumerWidget {
  const POSApp({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // The router listens to the account and license providers (redirect
    // refresh), which keeps both streams alive for the app's lifetime.
    final router = ref.watch(routerProvider);
    final themeMode = ref.watch(themeModeProvider);

    return TimeTamperWatcher(
      child: MaterialApp.router(
        title: 'ALEX',
        debugShowCheckedModeBanner: false,
        theme: AppTheme.lightTheme,
        darkTheme: AppTheme.darkTheme,
        themeMode: themeMode,
        routerConfig: router,
        builder: (context, child) {
          return SyncCoordinatorScope(
            child: UpdateBannerHost(
              child: child ?? const SizedBox.shrink(),
            ),
          );
        },
      ),
    );
  }
}
