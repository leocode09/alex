import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import '../../../services/cloud/cloud_sync_service.dart';
import '../../../services/cloud/firebase_init.dart';
import '../../../services/lan_sync_service.dart';
import '../../../services/sync_coordinator.dart';
import '../../design_system/app_theme_extensions.dart';
import '../../design_system/app_tokens.dart';
import '../../design_system/widgets/app_page_scaffold.dart';
import '../../design_system/widgets/app_panel.dart';

/// Cloud backup status: what the sync is doing, when it last synced, and
/// the actions a user may need ("Sync now", resolving a shop mismatch).
/// Shop creation / joining lives in onboarding, and starting / stopping the
/// service is owned by the sync coordinator.
class CloudSyncPage extends StatefulWidget {
  const CloudSyncPage({super.key});

  @override
  State<CloudSyncPage> createState() => _CloudSyncPageState();
}

class _CloudSyncPageState extends State<CloudSyncPage> {
  bool _clearing = false;
  bool _showLogs = false;

  @override
  Widget build(BuildContext context) {
    final service = CloudSyncService();
    final lan = LanSyncService();
    return AnimatedBuilder(
      animation: Listenable.merge([service, lan]),
      builder: (context, _) {
        // LAN sharing applies the same rule, and is the only one that finds
        // the mismatch while cloud sync waits for approval.
        final mismatch =
            service.hasShopMismatch || lan.status == LanSyncStatus.shopMismatch;
        return AppPageScaffold(
          title: 'Cloud Sync',
          child: ListView(
            padding: const EdgeInsets.only(bottom: 32),
            children: [
              _statusCard(service),
              if (mismatch) ...[
                const SizedBox(height: AppTokens.space3),
                _shopMismatchCard(service),
              ],
              const SizedBox(height: AppTokens.space3),
              _actionsLogCard(service),
              const SizedBox(height: AppTokens.space3),
              _advancedToggle(),
              if (_showLogs) ...[
                const SizedBox(height: AppTokens.space3),
                _rawLogsCard(service),
              ],
            ],
          ),
        );
      },
    );
  }

  Widget _statusCard(CloudSyncService service) {
    final theme = Theme.of(context);
    final extras = context.appExtras;
    final (label, color) = _statusDisplay(service.status, extras);
    final lastSync = service.lastSyncAt;
    final shopName = service.shopName;
    final canSync = service.isRunning && !service.hasShopMismatch;

    return AppPanel(
      padding: const EdgeInsets.all(AppTokens.space3),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.cloud_sync_outlined,
                  size: 18, color: theme.colorScheme.primary),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  shopName ?? 'Status',
                  style: theme.textTheme.titleSmall?.copyWith(
                    fontWeight: FontWeight.w800,
                  ),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 4,
                ),
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(AppTokens.radiusS),
                  border: Border.all(color: color, width: AppTokens.border),
                ),
                child: Text(
                  label,
                  style: TextStyle(
                    color: color,
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: AppTokens.space2),
          Text(
            FirebaseInit.available
                ? service.statusDetail
                : 'Firebase is not configured on this build.',
            style: TextStyle(color: extras.muted, fontSize: 12),
          ),
          if (service.isInitialPullInProgress) ...[
            const SizedBox(height: AppTokens.space2),
            const LinearProgressIndicator(minHeight: 2),
          ],
          const SizedBox(height: AppTokens.space2),
          _infoRow(
            'Last sync',
            lastSync == null
                ? 'Never'
                : DateFormat('d MMM yyyy, HH:mm').format(lastSync),
          ),
          if (service.pendingUploads > 0)
            _infoRow('Waiting to upload', '${service.pendingUploads}'),
          if (service.shopCode != null)
            _infoRow('Shop code', service.shopCode!),
          if (service.lastError != null) ...[
            const SizedBox(height: AppTokens.space2),
            Text(
              service.lastError!,
              style: TextStyle(color: extras.danger, fontSize: 12),
            ),
          ],
          const SizedBox(height: AppTokens.space3),
          SizedBox(
            width: double.infinity,
            child: FilledButton.icon(
              onPressed: canSync ? _onSyncNow : null,
              icon: const Icon(Icons.sync, size: 18),
              label: const Text('Sync now'),
            ),
          ),
        ],
      ),
    );
  }

  Widget _infoRow(String label, String value) {
    final extras = context.appExtras;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        children: [
          SizedBox(
            width: 130,
            child: Text(label,
                style: TextStyle(color: extras.muted, fontSize: 12)),
          ),
          Expanded(
            child: Text(
              value,
              style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
            ),
          ),
        ],
      ),
    );
  }

  Widget _shopMismatchCard(CloudSyncService service) {
    final theme = Theme.of(context);
    final extras = context.appExtras;
    return AppPanel(
      padding: const EdgeInsets.all(AppTokens.space3),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.warning_amber_outlined,
                  size: 18, color: extras.warning),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  'This phone has data from another shop',
                  style: theme.textTheme.titleSmall?.copyWith(
                    fontWeight: FontWeight.w800,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: AppTokens.space2),
          Text(
            'Products, sales and customers on this phone belong to a '
            'different shop, so nothing is uploaded, downloaded or shared '
            'over LAN. To sync with ${service.shopName ?? 'your current shop'}, '
            'clear the local data first. The other shop\'s cloud backup is '
            'not affected.',
            style: TextStyle(color: extras.muted, fontSize: 12),
          ),
          const SizedBox(height: AppTokens.space3),
          SizedBox(
            width: double.infinity,
            child: OutlinedButton.icon(
              style: OutlinedButton.styleFrom(foregroundColor: extras.danger),
              onPressed: _clearing ? null : () => _onClearAndSync(service),
              icon: _clearing
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.delete_sweep_outlined, size: 18),
              label: const Text('Clear local data and sync'),
            ),
          ),
        ],
      ),
    );
  }

  (String, Color) _statusDisplay(
      CloudSyncStatus status, AppThemeExtras extras) {
    switch (status) {
      case CloudSyncStatus.online:
        return ('ONLINE', extras.success);
      case CloudSyncStatus.offline:
        return ('OFFLINE', extras.warning);
      case CloudSyncStatus.connecting:
        return ('CONNECTING', Theme.of(context).colorScheme.primary);
      case CloudSyncStatus.notJoined:
        return ('NO SHOP', extras.muted);
      case CloudSyncStatus.pendingApproval:
        return ('PENDING APPROVAL', extras.warning);
      case CloudSyncStatus.error:
        return ('STOPPED', extras.danger);
      case CloudSyncStatus.shopMismatch:
        return ('PAUSED', extras.warning);
      case CloudSyncStatus.disabled:
        return ('OFF', extras.muted);
    }
  }

  Widget _actionsLogCard(CloudSyncService service) {
    final theme = Theme.of(context);
    final extras = context.appExtras;
    final actions = service.actions;
    return AppPanel(
      padding: const EdgeInsets.all(AppTokens.space3),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.event_note_outlined,
                  size: 18, color: theme.colorScheme.primary),
              const SizedBox(width: 8),
              Text(
                'Recent activity',
                style: theme.textTheme.titleSmall?.copyWith(
                  fontWeight: FontWeight.w800,
                ),
              ),
            ],
          ),
          const SizedBox(height: AppTokens.space2),
          if (actions.isEmpty)
            Text(
              'No sync activity yet.',
              style: TextStyle(color: extras.muted, fontSize: 12),
            )
          else
            ...actions.take(12).map(
                  (a) => Padding(
                    padding: const EdgeInsets.symmetric(vertical: 3),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Icon(
                          a.success ? Icons.check_circle : Icons.error_outline,
                          size: 14,
                          color: a.success ? extras.success : extras.danger,
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            '${DateFormat('HH:mm:ss').format(a.at)} · '
                            '${a.message}',
                            style: const TextStyle(fontSize: 12),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
        ],
      ),
    );
  }

  /// Technical logs are for troubleshooting, so they stay folded away.
  Widget _advancedToggle() {
    return AppPanel(
      padding: const EdgeInsets.symmetric(horizontal: AppTokens.space3),
      child: ListTile(
        contentPadding: EdgeInsets.zero,
        leading: const Icon(Icons.tune),
        title: const Text('Advanced'),
        subtitle: const Text('Technical sync logs for troubleshooting.'),
        trailing: Icon(_showLogs ? Icons.expand_less : Icons.expand_more),
        onTap: () => setState(() => _showLogs = !_showLogs),
      ),
    );
  }

  Widget _rawLogsCard(CloudSyncService service) {
    final theme = Theme.of(context);
    final extras = context.appExtras;
    final logs = service.logs;
    return AppPanel(
      padding: const EdgeInsets.all(AppTokens.space3),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.terminal, size: 18, color: theme.colorScheme.primary),
              const SizedBox(width: 8),
              Text(
                'Logs',
                style: theme.textTheme.titleSmall?.copyWith(
                  fontWeight: FontWeight.w800,
                ),
              ),
            ],
          ),
          const SizedBox(height: AppTokens.space2),
          if (logs.isEmpty)
            Text('No logs yet.',
                style: TextStyle(color: extras.muted, fontSize: 12))
          else
            Container(
              constraints: const BoxConstraints(maxHeight: 220),
              width: double.infinity,
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: extras.panelAlt,
                borderRadius: BorderRadius.circular(AppTokens.radiusS),
                border:
                    Border.all(color: extras.border, width: AppTokens.border),
              ),
              child: Scrollbar(
                child: ListView.builder(
                  itemCount: logs.length,
                  itemBuilder: (context, index) => Text(
                    logs[index],
                    style: const TextStyle(
                      fontFamily: AppTokens.fontMono,
                      fontSize: 11,
                      height: 1.3,
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  void _onSyncNow() {
    CloudSyncService().syncNow();
    _toast('Syncing…');
  }

  Future<void> _onClearAndSync(CloudSyncService service) async {
    final confirm = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Clear local data?'),
        content: Text(
          'This deletes the products, sales, customers, expenses and stock '
          'history stored on this phone, then downloads '
          '${service.shopName ?? 'your current shop'} from the cloud.\n\n'
          'Data that was never backed up from the previous shop is lost. '
          'This cannot be undone.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: context.appExtras.danger,
            ),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Clear and sync'),
          ),
        ],
      ),
    );
    if (confirm != true || !mounted) return;
    setState(() => _clearing = true);
    try {
      final done = await SyncCoordinator.instance.clearLocalDataFromOtherShop();
      if (!mounted) return;
      _toast(done ? 'Local data cleared. Syncing…' : 'Nothing to clear.');
    } finally {
      if (mounted) setState(() => _clearing = false);
    }
  }

  void _toast(String message) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message)),
    );
  }
}
