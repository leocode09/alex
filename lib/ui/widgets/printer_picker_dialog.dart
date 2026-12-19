import 'package:flutter/material.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../providers/printer_provider.dart';
import '../../services/bluetooth_sync_service.dart';

/// Scans for Bluetooth receipt printers and connects to the one tapped.
/// The printer is remembered for later prints.
class PrinterDialog extends ConsumerStatefulWidget {
  const PrinterDialog({super.key});

  @override
  ConsumerState<PrinterDialog> createState() => _PrinterDialogState();
}

class _PrinterDialogState extends ConsumerState<PrinterDialog> {
  bool _isConnecting = false;
  String? _error;

  /// Paired phones and computers (the ones Bluetooth shop sync uses): never
  /// printers, so the list leaves them out.
  Set<String> _shopDeviceAddresses = const {};
  Set<String> _shopDeviceNames = const {};

  @override
  void initState() {
    super.initState();
    _startScan();
    _loadShopDevices();
  }

  Future<void> _loadShopDevices() async {
    try {
      final phones = await BluetoothSyncService().pairedPhones();
      if (!mounted) return;
      setState(() {
        _shopDeviceAddresses = {
          for (final p in phones) p.address.toUpperCase(),
        };
        _shopDeviceNames = {
          for (final p in phones)
            if (p.name.trim().isNotEmpty) p.name.trim(),
        };
      });
    } catch (_) {}
  }

  bool _isShopDevice(BluetoothDevice device) =>
      _shopDeviceAddresses.contains(device.remoteId.str.toUpperCase()) ||
      _shopDeviceNames.contains(device.platformName.trim());

  Future<void> _startScan() async {
    try {
      setState(() => _error = null);
      await ref.read(printerServiceProvider).startScan();
    } catch (e) {
      if (mounted) {
        setState(() => _error = e.toString());
      }
    }
  }

  @override
  void dispose() {
    // Use read to avoid watching in dispose
    ref.read(printerServiceProvider).stopScan();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final printerService = ref.watch(printerServiceProvider);

    return AlertDialog(
      title: const Text('Select Printer'),
      content: SizedBox(
        width: double.maxFinite,
        height: 300,
        child: Column(
          children: [
            if (_error != null)
              Padding(
                padding: const EdgeInsets.all(8.0),
                child: Text(_error!, style: const TextStyle(color: Colors.red)),
              ),
            if (_isConnecting)
              const Expanded(child: Center(child: CircularProgressIndicator()))
            else
              Expanded(
                child: StreamBuilder<BluetoothAdapterState>(
                  stream: printerService.adapterState,
                  initialData: BluetoothAdapterState.unknown,
                  builder: (context, stateSnapshot) {
                    if (stateSnapshot.data != BluetoothAdapterState.on) {
                      return Center(
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            const Icon(Icons.bluetooth_disabled,
                                size: 48, color: Colors.grey),
                            const SizedBox(height: 16),
                            Text(
                                'Bluetooth is ${stateSnapshot.data?.name ?? "unknown"}'),
                            if (stateSnapshot.data == BluetoothAdapterState.off)
                              TextButton(
                                onPressed: _startScan,
                                child: const Text('Turn On & Scan'),
                              ),
                          ],
                        ),
                      );
                    }

                    return StreamBuilder<List<ScanResult>>(
                      stream: printerService.scanResults,
                      builder: (context, snapshot) {
                        if (!snapshot.hasData) {
                          return const Center(
                              child: CircularProgressIndicator());
                        }

                        final results = snapshot.data!
                            .where((r) =>
                                r.device.platformName.isNotEmpty &&
                                !_isShopDevice(r.device))
                            .toList();

                        if (results.isEmpty) {
                          return Center(
                            child: Column(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                const Text('No devices found'),
                                TextButton(
                                  onPressed: _startScan,
                                  child: const Text('Retry Scan'),
                                ),
                              ],
                            ),
                          );
                        }

                        return ListView.builder(
                          itemCount: results.length,
                          itemBuilder: (context, index) {
                            final result = results[index];
                            final device = result.device;
                            return ListTile(
                              leading: const Icon(Icons.print),
                              title: Text(device.platformName),
                              subtitle: Text(device.remoteId.toString()),
                              onTap: () async {
                                final navigator = Navigator.of(context);
                                final messenger =
                                    ScaffoldMessenger.of(context);
                                setState(() => _isConnecting = true);
                                try {
                                  await printerService.connect(device);
                                  if (!mounted) return;
                                  navigator.pop();
                                  messenger.showSnackBar(
                                    SnackBar(
                                        content: Text(
                                            'Connected to ${device.platformName}')),
                                  );
                                } catch (e) {
                                  if (mounted) {
                                    setState(() {
                                      _isConnecting = false;
                                      _error = 'Connection failed: $e';
                                    });
                                  }
                                }
                              },
                            );
                          },
                        );
                      },
                    );
                  },
                ),
              ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Close'),
        ),
      ],
    );
  }
}
