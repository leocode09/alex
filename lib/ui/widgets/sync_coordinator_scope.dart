import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../models/account_state.dart';
import '../../models/license_policy.dart';
import '../../providers/account_provider.dart';
import '../../services/admin/license_service.dart';
import '../../services/lan_sync_service.dart';
import '../../services/sync_coordinator.dart';

/// Feeds [SyncCoordinator] from the account / license providers and the
/// app lifecycle, and shows LAN connect / disconnect snackbars. Mounted
/// once inside `MaterialApp.builder` (so a [ScaffoldMessenger] exists).
class SyncCoordinatorScope extends ConsumerStatefulWidget {
  const SyncCoordinatorScope({super.key, required this.child});

  final Widget child;

  @override
  ConsumerState<SyncCoordinatorScope> createState() =>
      _SyncCoordinatorScopeState();
}

class _SyncCoordinatorScopeState extends ConsumerState<SyncCoordinatorScope>
    with WidgetsBindingObserver {
  final SyncCoordinator _coordinator = SyncCoordinator.instance;
  StreamSubscription<LanConnectionEvent>? _lanEvents;
  StreamSubscription<LicensePolicy>? _policySub;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _lanEvents = LanSyncService().connectionEvents.listen(_onLanEvent);
    ref.listenManual<AccountState>(
      currentAccountStateProvider,
      (_, next) => _coordinator.updateAccount(next),
      fireImmediately: true,
    );
    // Listen to the service stream itself: it re-emits an unchanged
    // policy when a licence expiry passes, which a value provider would
    // swallow.
    _coordinator.updatePolicy(LicenseService().current);
    _policySub = LicenseService()
        .watch()
        .listen((policy) => _coordinator.updatePolicy(policy, force: true));
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _lanEvents?.cancel();
    _policySub?.cancel();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _coordinator.onAppResumed();
    }
  }

  void _onLanEvent(LanConnectionEvent event) {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;

    final scheme = Theme.of(context).colorScheme;
    final connected = event.type == LanConnectionEventType.connected;
    messenger.showSnackBar(
      SnackBar(
        content: Row(
          children: [
            Icon(
              connected ? Icons.link : Icons.link_off,
              color: scheme.onInverseSurface,
              size: 18,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                connected
                    ? 'Connected to ${event.peerName}'
                    : 'Disconnected from ${event.peerName}',
              ),
            ),
          ],
        ),
        duration: Duration(seconds: connected ? 2 : 3),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
