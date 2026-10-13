import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart';

import '../../../services/cloud/account_service.dart';
import '../../../services/identity_label.dart';
import '../../../services/lan_sync_service.dart';
import '../../../services/shop_peer_gate.dart';
import '../../../services/sync_coordinator.dart';
import '../../design_system/app_theme_extensions.dart';
import '../../design_system/app_tokens.dart';

enum LanActionTimeRange {
  today,
  thisWeek,
  thisMonth,
  thisYear,
  allTime,
}

/// LAN sharing status and controls. Never starts the service itself: the
/// Start / Stop buttons flip the persisted preference and the
/// [SyncCoordinator] decides.
class LanManagerPage extends StatefulWidget {
  const LanManagerPage({super.key});

  @override
  State<LanManagerPage> createState() => _LanManagerPageState();
}

class _LanManagerPageState extends State<LanManagerPage> {
  static const String _allDevicesFilter = '__all_devices__';
  final LanSyncService _lanService = LanSyncService();
  final SyncCoordinator _coordinator = SyncCoordinator.instance;
  final TextEditingController _hostController = TextEditingController();
  String _selectedDeviceFilter = _allDevicesFilter;
  LanActionTimeRange _selectedTimeRange = LanActionTimeRange.today;
  bool _showAdvancedTools = false;
  bool _toggling = false;

  @override
  void initState() {
    super.initState();
    // Local only: device id / name and interface addresses.
    _lanService.initialize();
    _lanService.refreshLocalAddresses();
  }

  @override
  void dispose() {
    _hostController.dispose();
    super.dispose();
  }

  Future<void> _setSharing(bool enabled) async {
    if (_toggling) return;
    setState(() => _toggling = true);
    try {
      await _coordinator.setLanSharingEnabled(enabled);
    } finally {
      if (mounted) setState(() => _toggling = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: Listenable.merge([
        _lanService,
        _coordinator.lanSharingEnabled,
      ]),
      builder: (context, _) {
        return Scaffold(
          appBar: AppBar(
            title: const Text(
              'LAN Sharing',
              style: TextStyle(fontWeight: FontWeight.w600),
            ),
          ),
          body: ListView(
            padding: const EdgeInsets.all(AppTokens.space3),
            children: [
              _buildStatusCard(context),
              _buildControlsCard(context),
              _buildConnectedCard(context),
              _buildNearbyCard(context),
              _buildIdentityCard(context),
              _buildQuickStartCard(context),
              _buildAdvancedToggleCard(context),
              if (_showAdvancedTools) ...[
                _buildManualConnectCard(context),
                _buildAddressesCard(context),
                _buildActionsCard(context),
              ],
            ],
          ),
        );
      },
    );
  }

  // -------------------------------------------------------------------
  // Cards
  // -------------------------------------------------------------------

  Widget _buildStatusCard(BuildContext context) {
    final extras = context.appExtras;
    final connections = _lanService.connectedPeers.length;
    final (label, color) = _statusLabel(context, connections);
    final message = _statusDetail(connections);
    final error = _lanService.lastError;

    return _card(
      context,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _sectionTitle('Status'),
          const SizedBox(height: AppTokens.space2),
          Row(
            children: [
              Icon(Icons.circle, size: 10, color: color),
              const SizedBox(width: AppTokens.space1),
              Expanded(
                child: Text(
                  label,
                  style: Theme.of(context)
                      .textTheme
                      .titleMedium
                      ?.copyWith(fontWeight: FontWeight.w600),
                ),
              ),
            ],
          ),
          if (message != null) ...[
            const SizedBox(height: AppTokens.space1),
            Text(message, style: TextStyle(color: extras.muted)),
          ],
          if (_lanService.status == LanSyncStatus.shopMismatch) ...[
            const SizedBox(height: AppTokens.space2),
            OutlinedButton.icon(
              onPressed: () => context.push('/cloud-sync'),
              icon: const Icon(Icons.cloud_sync_outlined, size: 18),
              label: const Text('Open Cloud Sync'),
            ),
          ],
          if (error != null) ...[
            const SizedBox(height: AppTokens.space1),
            Text(
              error,
              style: TextStyle(color: extras.danger, fontSize: 12),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildControlsCard(BuildContext context) {
    final enabled = _coordinator.lanSharingEnabled.value;
    final running = _lanService.isRunning;
    final canStart = !_toggling &&
        (!enabled ||
            (!running &&
                !_lanService.isStarting &&
                (_lanService.status == LanSyncStatus.error ||
                    _lanService.status == LanSyncStatus.stopped ||
                    _lanService.status == LanSyncStatus.lanKeyMissing)));
    return _card(
      context,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _sectionTitle('Sharing'),
          const SizedBox(height: AppTokens.space2),
          Wrap(
            spacing: AppTokens.space2,
            runSpacing: AppTokens.space2,
            children: [
              FilledButton.icon(
                onPressed: canStart ? () => _setSharing(true) : null,
                icon: const Icon(Icons.wifi_tethering),
                label: const Text('Start sharing'),
              ),
              OutlinedButton.icon(
                onPressed:
                    enabled && !_toggling ? () => _setSharing(false) : null,
                icon: const Icon(Icons.stop),
                label: const Text('Stop'),
              ),
              OutlinedButton.icon(
                onPressed: _lanService.isConnected
                    ? () => _lanService.triggerSync(reason: 'manual')
                    : null,
                icon: const Icon(Icons.sync),
                label: const Text('Sync now'),
              ),
            ],
          ),
          const SizedBox(height: AppTokens.space2),
          Text(
            'Only phones of this shop can connect. Sharing stays on until you '
            'stop it here.',
            style: TextStyle(color: context.appExtras.muted, fontSize: 12),
          ),
        ],
      ),
    );
  }

  Widget _buildConnectedCard(BuildContext context) {
    final clients = _lanService.connectedPeers;
    return _card(
      context,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _sectionTitle('Connected devices'),
          const SizedBox(height: AppTokens.space2),
          if (clients.isEmpty)
            Text(
              'No connected devices yet.',
              style: TextStyle(color: context.appExtras.muted),
            )
          else
            ...clients.map(
              (client) => ListTile(
                contentPadding: EdgeInsets.zero,
                dense: true,
                leading: const Icon(Icons.devices, size: 18),
                title: Text(client),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildNearbyCard(BuildContext context) {
    final peers = _lanService.peers;
    return _card(
      context,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _sectionTitle('Nearby devices of this shop'),
          const SizedBox(height: AppTokens.space2),
          if (peers.isEmpty)
            Text(
              _lanService.isRunning
                  ? 'Looking for nearby devices of this shop…'
                  : 'Start sharing to look for nearby devices.',
              style: TextStyle(color: context.appExtras.muted),
            )
          else
            ...peers.map((peer) {
              final connected = _lanService.connectedPeerIds.contains(peer.id);
              return ListTile(
                contentPadding: EdgeInsets.zero,
                dense: true,
                title: Text(peer.name),
                subtitle: Text('${peer.address.address}:${peer.port}'),
                trailing: connected
                    ? const Text('Connected')
                    : TextButton(
                        onPressed: () => _lanService.connectToHost(
                          peer.address.address,
                          port: peer.port,
                        ),
                        child: const Text('Connect'),
                      ),
              );
            }),
        ],
      ),
    );
  }

  Widget _buildIdentityCard(BuildContext context) {
    return _card(
      context,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _sectionTitle('Your name'),
          const SizedBox(height: AppTokens.space2),
          Text(
            IdentityLabel.current,
            style: Theme.of(context)
                .textTheme
                .titleMedium
                ?.copyWith(fontWeight: FontWeight.w700),
          ),
          const SizedBox(height: AppTokens.space1),
          Text(
            'Shown to other devices and on sales, receipts and reports.',
            style: TextStyle(color: context.appExtras.muted),
          ),
          const SizedBox(height: AppTokens.space2),
          OutlinedButton.icon(
            onPressed: () => _changeIdentity(context),
            icon: const Icon(Icons.edit_outlined),
            label: const Text('Change name'),
          ),
        ],
      ),
    );
  }

  Widget _buildQuickStartCard(BuildContext context) {
    final muted = TextStyle(color: context.appExtras.muted);
    return _card(
      context,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _sectionTitle('How it works'),
          const SizedBox(height: AppTokens.space2),
          Text(
            '1. Connect the phones to the same Wi-Fi or hotspot.',
            style: muted,
          ),
          const SizedBox(height: 4),
          Text(
            '2. Log in on each phone with an account of this shop.',
            style: muted,
          ),
          const SizedBox(height: 4),
          Text(
            '3. Keep sharing on. Phones of the same shop find each other and '
            'sync automatically.',
            style: muted,
          ),
        ],
      ),
    );
  }

  Widget _buildAdvancedToggleCard(BuildContext context) {
    return _card(
      context,
      child: ListTile(
        contentPadding: EdgeInsets.zero,
        leading: const Icon(Icons.tune),
        title: const Text('Advanced tools'),
        subtitle:
            const Text('Manual connect by IP, addresses and activity log.'),
        trailing: Icon(
          _showAdvancedTools ? Icons.expand_less : Icons.expand_more,
        ),
        onTap: () => setState(() => _showAdvancedTools = !_showAdvancedTools),
      ),
    );
  }

  Widget _buildManualConnectCard(BuildContext context) {
    return _card(
      context,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _sectionTitle('Connect by IP'),
          const SizedBox(height: AppTokens.space2),
          TextField(
            controller: _hostController,
            decoration: const InputDecoration(
              labelText: 'Device IP address',
              hintText: 'Example: 192.168.43.21',
              border: OutlineInputBorder(),
            ),
            keyboardType: TextInputType.number,
            textInputAction: TextInputAction.done,
            onSubmitted: (_) => _lanService.connectToHost(_hostController.text),
          ),
          const SizedBox(height: AppTokens.space2),
          OutlinedButton.icon(
            onPressed: _lanService.isRunning
                ? () => _lanService.connectToHost(_hostController.text)
                : null,
            icon: const Icon(Icons.link),
            label: const Text('Connect'),
          ),
        ],
      ),
    );
  }

  Widget _buildAddressesCard(BuildContext context) {
    final addresses = _lanService.localAddresses;
    return _card(
      context,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _sectionTitle('This phone’s addresses'),
          const SizedBox(height: AppTokens.space2),
          if (addresses.isEmpty)
            Text(
              'No IP addresses found yet.',
              style: TextStyle(color: context.appExtras.muted),
            )
          else
            ...addresses.map(
              (ip) => Text('$ip:${_lanService.listenPort}'),
            ),
          const SizedBox(height: AppTokens.space2),
          OutlinedButton.icon(
            onPressed: _lanService.refreshLocalAddresses,
            icon: const Icon(Icons.refresh),
            label: const Text('Refresh'),
          ),
        ],
      ),
    );
  }

  Widget _buildActionsCard(BuildContext context) {
    final muted = context.appExtras.muted;
    final allActions = _lanService.actions.reversed.toList();
    final deviceFilters = _buildDeviceFilters(allActions);
    final selectedDevice =
        deviceFilters.any((filter) => filter.id == _selectedDeviceFilter)
            ? _selectedDeviceFilter
            : _allDevicesFilter;
    final filteredActions = allActions.where((action) {
      if (selectedDevice != _allDevicesFilter &&
          action.deviceId != selectedDevice) {
        return false;
      }
      return _matchesTimeRange(action.timestamp, _selectedTimeRange);
    }).toList();

    return _card(
      context,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _sectionTitle('Activity log'),
          const SizedBox(height: AppTokens.space2),
          Wrap(
            spacing: AppTokens.space3,
            runSpacing: AppTokens.space3,
            children: [
              SizedBox(
                width: 220,
                child: DropdownButtonFormField<String>(
                  initialValue: selectedDevice,
                  decoration: const InputDecoration(
                    labelText: 'Device',
                    border: OutlineInputBorder(),
                    isDense: true,
                  ),
                  items: deviceFilters
                      .map(
                        (filter) => DropdownMenuItem<String>(
                          value: filter.id,
                          child: Text(filter.label),
                        ),
                      )
                      .toList(),
                  onChanged: (value) {
                    if (value == null) return;
                    setState(() => _selectedDeviceFilter = value);
                  },
                ),
              ),
              SizedBox(
                width: 220,
                child: DropdownButtonFormField<LanActionTimeRange>(
                  initialValue: _selectedTimeRange,
                  decoration: const InputDecoration(
                    labelText: 'Time',
                    border: OutlineInputBorder(),
                    isDense: true,
                  ),
                  items: LanActionTimeRange.values
                      .map(
                        (value) => DropdownMenuItem<LanActionTimeRange>(
                          value: value,
                          child: Text(_timeRangeLabel(value)),
                        ),
                      )
                      .toList(),
                  onChanged: (value) {
                    if (value == null) return;
                    setState(() => _selectedTimeRange = value);
                  },
                ),
              ),
            ],
          ),
          const SizedBox(height: AppTokens.space3),
          Text(
            '${filteredActions.length} action(s)',
            style: TextStyle(color: muted, fontSize: 12),
          ),
          const SizedBox(height: AppTokens.space2),
          if (filteredActions.isEmpty)
            Text(
              'No activity found for these filters.',
              style: TextStyle(color: muted),
            )
          else
            ...filteredActions.take(100).map(
                  (action) => ListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    title: Text(action.message),
                    subtitle: Text(
                      '${action.deviceName} - '
                      '${_formatActionTimestamp(action.timestamp)}',
                    ),
                  ),
                ),
        ],
      ),
    );
  }

  // -------------------------------------------------------------------
  // Status text
  // -------------------------------------------------------------------

  (String, Color) _statusLabel(BuildContext context, int connections) {
    final extras = context.appExtras;
    switch (_lanService.status) {
      case LanSyncStatus.running:
        if (connections > 0) {
          return (
            connections == 1
                ? 'Sharing with 1 device'
                : 'Sharing with $connections devices',
            extras.success,
          );
        }
        return ('On, looking for devices', extras.success);
      case LanSyncStatus.starting:
        return ('Starting…', extras.muted);
      case LanSyncStatus.paused:
        return ('Off on this phone', extras.muted);
      case LanSyncStatus.disabledByAdmin:
        return ('Turned off by the administrator', extras.danger);
      case LanSyncStatus.lanKeyMissing:
        return ('Waiting for the shop’s LAN key', extras.warning);
      case LanSyncStatus.shopMismatch:
        return ('Data from another shop', extras.warning);
      case ShopPeerGate.statusSignInRequired:
        return ('Log in required', extras.warning);
      case ShopPeerGate.statusAccountLoading:
        return ('Loading your account…', extras.muted);
      case ShopPeerGate.statusNotApproved:
        return ('Not available for this account', extras.warning);
      case ShopPeerGate.statusNoShop:
        return ('No shop on this phone', extras.warning);
      case LanSyncStatus.error:
        return ('Could not start', extras.danger);
      default:
        return ('Off', extras.muted);
    }
  }

  String? _statusDetail(int connections) {
    final status = _lanService.status;
    if (status == LanSyncStatus.running) {
      return connections > 0
          ? 'Changes are shared with connected devices automatically.'
          : 'Other phones of this shop on the same Wi-Fi or hotspot will '
              'connect automatically.';
    }
    if (status == LanSyncStatus.lanKeyMissing) {
      return LanSyncStatus.lanKeyMissingMessage;
    }
    if (status == LanSyncStatus.shopMismatch) {
      return LanSyncStatus.shopMismatchMessage;
    }
    return _lanService.statusMessage;
  }

  // -------------------------------------------------------------------
  // Helpers
  // -------------------------------------------------------------------

  List<_DeviceFilter> _buildDeviceFilters(List<LanSyncAction> actions) {
    final map = <String, String>{};
    for (final action in actions) {
      if (action.deviceId.trim().isEmpty) continue;
      map[action.deviceId] = action.deviceName;
    }
    return [
      const _DeviceFilter(id: _allDevicesFilter, label: 'All devices'),
      ...map.entries
          .map((entry) => _DeviceFilter(id: entry.key, label: entry.value))
          .toList()
        ..sort((a, b) => a.label.compareTo(b.label)),
    ];
  }

  bool _matchesTimeRange(DateTime timestamp, LanActionTimeRange range) {
    final now = DateTime.now();
    switch (range) {
      case LanActionTimeRange.today:
        return timestamp.year == now.year &&
            timestamp.month == now.month &&
            timestamp.day == now.day;
      case LanActionTimeRange.thisWeek:
        final today = DateTime(now.year, now.month, now.day);
        final weekStart = today.subtract(Duration(days: now.weekday - 1));
        final weekEnd = weekStart.add(const Duration(days: 7));
        return !timestamp.isBefore(weekStart) && timestamp.isBefore(weekEnd);
      case LanActionTimeRange.thisMonth:
        return timestamp.year == now.year && timestamp.month == now.month;
      case LanActionTimeRange.thisYear:
        return timestamp.year == now.year;
      case LanActionTimeRange.allTime:
        return true;
    }
  }

  String _timeRangeLabel(LanActionTimeRange range) {
    switch (range) {
      case LanActionTimeRange.today:
        return 'Today';
      case LanActionTimeRange.thisWeek:
        return 'This week';
      case LanActionTimeRange.thisMonth:
        return 'This month';
      case LanActionTimeRange.thisYear:
        return 'This year';
      case LanActionTimeRange.allTime:
        return 'All time';
    }
  }

  String _formatActionTimestamp(DateTime timestamp) {
    return DateFormat('MMM d, yyyy h:mm a').format(timestamp);
  }

  Future<void> _changeIdentity(BuildContext context) async {
    final controller = TextEditingController(text: IdentityLabel.current);
    final name = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Change your name'),
        content: TextField(
          controller: controller,
          autofocus: true,
          textCapitalization: TextCapitalization.words,
          decoration: const InputDecoration(
            labelText: 'Your name',
            helperText: 'This becomes your identity everywhere in ALEX.',
          ),
          onSubmitted: (value) => Navigator.of(dialogContext).pop(value.trim()),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () =>
                Navigator.of(dialogContext).pop(controller.text.trim()),
            child: const Text('Save'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (name == null || name.isEmpty) return;
    final result = await AccountService().updateDisplayName(name);
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(result.message)),
    );
  }

  Widget _card(BuildContext context, {required Widget child}) {
    final extras = context.appExtras;
    return Container(
      margin: const EdgeInsets.only(bottom: AppTokens.space2),
      padding: const EdgeInsets.all(AppTokens.space3),
      decoration: BoxDecoration(
        color: extras.panel,
        border: Border.all(color: extras.border, width: AppTokens.border),
        borderRadius: BorderRadius.circular(AppTokens.radiusM),
      ),
      child: child,
    );
  }

  Widget _sectionTitle(String title) {
    return Text(
      title,
      style: const TextStyle(
        fontSize: 14,
        fontWeight: FontWeight.bold,
        letterSpacing: 0.2,
      ),
    );
  }
}

class _DeviceFilter {
  const _DeviceFilter({required this.id, required this.label});

  final String id;
  final String label;
}
