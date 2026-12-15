import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:permission_handler/permission_handler.dart';

import '../../../services/bluetooth_sync_service.dart';
import '../../design_system/app_theme_extensions.dart';
import '../../design_system/app_tokens.dart';
import '../../design_system/widgets/app_page_scaffold.dart';
import '../../design_system/widgets/app_panel.dart';

/// Sync with paired phones over Bluetooth, without Wi-Fi or internet.
class BluetoothSyncPage extends StatefulWidget {
  const BluetoothSyncPage({super.key});

  @override
  State<BluetoothSyncPage> createState() => _BluetoothSyncPageState();
}

class _BluetoothSyncPageState extends State<BluetoothSyncPage>
    with WidgetsBindingObserver {
  final BluetoothSyncService _service = BluetoothSyncService();
  List<BtDevice> _phones = const [];
  bool _available = true;
  bool _enabled = false;
  bool _permitted = true;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _refresh(askPermission: true);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Back from the phone's Bluetooth settings (turned on, paired).
    if (state == AppLifecycleState.resumed) _refresh();
  }

  Future<void> _refresh({bool askPermission = false}) async {
    var permitted = true;
    try {
      final status = askPermission
          ? await Permission.bluetoothConnect.request()
          : await Permission.bluetoothConnect.status;
      permitted = status.isGranted || status.isLimited;
    } catch (_) {
      // Older Android: no runtime permission for Bluetooth.
    }
    var available = true;
    var enabled = false;
    var phones = const <BtDevice>[];
    try {
      final state = await _service.adapterState();
      available = state.available;
      enabled = state.enabled;
      if (enabled && permitted) {
        await _service.startListening();
        phones = await _service.pairedPhones();
      }
    } catch (_) {}
    if (!mounted) return;
    setState(() {
      _permitted = permitted;
      _available = available;
      _enabled = enabled;
      _phones = phones;
      _loading = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _service,
      builder: (context, _) => AppPageScaffold(
        title: 'Bluetooth Sync',
        child: ListView(
          padding: const EdgeInsets.only(bottom: 32),
          children: [
            _statusPanel(context),
            if (_enabled && _permitted) _phonesPanel(context),
            _howPanel(context),
            if (_service.logs.isNotEmpty) _logPanel(context),
          ],
        ),
      ),
    );
  }

  Widget _panel({required Widget child}) => AppPanel(
        margin: const EdgeInsets.only(bottom: AppTokens.space2),
        padding: const EdgeInsets.all(AppTokens.space3),
        child: child,
      );

  Widget _title(BuildContext context, String text) => Text(
        text,
        style: Theme.of(context)
            .textTheme
            .titleSmall
            ?.copyWith(fontWeight: FontWeight.w800),
      );

  Widget _statusPanel(BuildContext context) {
    final extras = context.appExtras;
    final (label, detail, color) = _loading
        ? ('Checking Bluetooth', null, extras.muted)
        : !_available
            ? ('No Bluetooth', 'This phone has no Bluetooth.', extras.danger)
            : !_permitted
                ? (
                    'Permission needed',
                    'Allow "Nearby devices" so ALEX can use Bluetooth.',
                    extras.danger
                  )
                : !_enabled
                    ? ('Bluetooth is off', 'Turn on Bluetooth.', extras.danger)
                    : !_service.isEnabled
                        ? (
                            'Not in a shop yet',
                            'Join or create a shop on this phone first.',
                            extras.danger
                          )
                        : _service.isListening
                            ? (
                                'Ready',
                                'Other phones of this shop can sync with '
                                    'this phone while ALEX is open.',
                                Colors.green
                              )
                            : ('Not ready', null, extras.danger);
    return _panel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _title(context, 'Status'),
          const SizedBox(height: AppTokens.space2),
          Row(children: [
            Icon(Icons.circle, size: 10, color: color),
            const SizedBox(width: AppTokens.space1),
            Expanded(
              child: Text(label,
                  style: Theme.of(context)
                      .textTheme
                      .titleMedium
                      ?.copyWith(fontWeight: FontWeight.w600)),
            ),
          ]),
          if (detail != null) ...[
            const SizedBox(height: AppTokens.space1),
            Text(detail, style: TextStyle(color: extras.muted)),
          ],
          if (_service.lastError != null) ...[
            const SizedBox(height: AppTokens.space1),
            Text(_service.lastError!,
                style: TextStyle(color: extras.danger, fontSize: 12)),
          ],
          const SizedBox(height: AppTokens.space2),
          Wrap(
            spacing: AppTokens.space2,
            runSpacing: AppTokens.space2,
            children: [
              if (!_permitted)
                FilledButton.icon(
                  onPressed: () async {
                    final status = await Permission.bluetoothConnect.request();
                    if (status.isPermanentlyDenied) await openAppSettings();
                    await _refresh();
                  },
                  icon: const Icon(Icons.bluetooth),
                  label: const Text('Allow Bluetooth'),
                ),
              OutlinedButton.icon(
                onPressed: _service.openBluetoothSettings,
                icon: const Icon(Icons.settings_bluetooth),
                label: const Text('Bluetooth settings'),
              ),
              OutlinedButton.icon(
                onPressed: () => _refresh(),
                icon: const Icon(Icons.refresh),
                label: const Text('Refresh'),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _phonesPanel(BuildContext context) {
    final muted = context.appExtras.muted;
    final format = DateFormat('d MMM, HH:mm');
    return _panel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _title(context, 'Paired phones'),
          const SizedBox(height: AppTokens.space1),
          if (_phones.isEmpty)
            Text(
              'No paired phone. Pair the other phone in Bluetooth settings, '
              'then come back.',
              style: TextStyle(color: muted),
            ),
          for (final phone in _phones)
            ListTile(
              contentPadding: EdgeInsets.zero,
              dense: true,
              leading: const Icon(Icons.smartphone, size: 20),
              title: Text(phone.name),
              subtitle: Text(
                switch (_service.lastSyncedWith(phone.address)) {
                  null => 'Never synced',
                  final at => 'Last synced ${format.format(at)}',
                },
              ),
              trailing: _service.isSyncing(phone.address)
                  ? const SizedBox(
                      width: 20,
                      height: 20,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : FilledButton.tonal(
                      onPressed: _service.isEnabled
                          ? () => _service.syncWith(phone)
                          : null,
                      child: const Text('Sync'),
                    ),
            ),
          const Divider(),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('Sync automatically'),
            subtitle: Text(
              'Every few minutes with phones synced before, while ALEX is '
              'open on both.',
              style: TextStyle(color: muted, fontSize: 12),
            ),
            value: _service.autoSync,
            onChanged: _service.setAutoSync,
          ),
        ],
      ),
    );
  }

  Widget _howPanel(BuildContext context) {
    final muted = context.appExtras.muted;
    const steps = [
      'Turn on Bluetooth on both phones.',
      'Pair them once in the phone\'s Bluetooth settings.',
      'Open ALEX on both phones (same shop).',
      'Tap Sync next to the other phone. Both phones get each other\'s '
          'changes.',
    ];
    return _panel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _title(context, 'How it works'),
          const SizedBox(height: AppTokens.space1),
          for (var i = 0; i < steps.length; i++)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child:
                  Text('${i + 1}. ${steps[i]}', style: TextStyle(color: muted)),
            ),
          const SizedBox(height: AppTokens.space1),
          Text(
            'No Wi-Fi or internet needed. Only phones of this shop can sync.',
            style: TextStyle(color: muted, fontSize: 12),
          ),
        ],
      ),
    );
  }

  Widget _logPanel(BuildContext context) {
    final muted = context.appExtras.muted;
    return _panel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _title(context, 'Activity'),
          const SizedBox(height: AppTokens.space1),
          for (final line in _service.logs.take(15))
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Text(line, style: TextStyle(color: muted, fontSize: 12)),
            ),
        ],
      ),
    );
  }
}
