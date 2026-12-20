import 'dart:async';
import 'dart:io';

import 'package:esc_pos_utils/esc_pos_utils.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/sale.dart';
import '../providers/receipt_provider.dart';
import '../repositories/customer_repository.dart';
import '../utils/money_format.dart';
import 'bonus_rule_service.dart';
import 'receipt_document.dart';

class PrinterService {
  // Persisted id/name of the last printer we connected to, so we can silently
  // reconnect before a print instead of forcing the cashier back through the
  // scan dialog every time the BLE link drops.
  static const String _kLastPrinterId = 'printer_last_remote_id';
  static const String _kLastPrinterName = 'printer_last_name';

  BluetoothDevice? _connectedDevice;
  BluetoothCharacteristic? _writeCharacteristic;
  bool _useWriteWithoutResponse = false;

  StreamSubscription<BluetoothConnectionState>? _connectionSub;

  /// Bytes per BLE write. Fixed at 20 (the default BLE MTU of 23 minus
  /// the 3-byte ATT header): cheap thermal printers silently drop bytes
  /// from bigger bursts sent without response, so a larger MTU-based size
  /// stays off until it has been tested on real printers.
  static const int chunkSize = 20;

  /// Print jobs run one at a time: back-to-back auto-prints, or an
  /// auto-print plus a manual reprint, must not interleave BLE writes.
  Future<void> _jobTail = Future<void>.value();

  /// One shared reconnect for concurrent callers.
  Future<void>? _readying;

  Future<T> _enqueue<T>(Future<T> Function() job) {
    final result = _jobTail.then((_) => job());
    _jobTail = result.then<void>((_) {}, onError: (_) {});
    return result;
  }

  /// Whether a printer was ever paired on this device (auto-print stays
  /// silent in shops without one).
  Future<bool> hasKnownPrinter() async {
    if (_connectedDevice != null) return true;
    final prefs = await SharedPreferences.getInstance();
    return (prefs.getString(_kLastPrinterId) ?? '').isNotEmpty;
  }

  bool get isConnected =>
      _connectedDevice != null && _connectedDevice!.isConnected;

  Stream<List<ScanResult>> get scanResults => FlutterBluePlus.scanResults;
  Stream<BluetoothAdapterState> get adapterState =>
      FlutterBluePlus.adapterState;

  Future<bool> checkPermissions() async {
    if (Platform.isAndroid) {
      final scanStatus = await Permission.bluetoothScan.request();
      final connectStatus = await Permission.bluetoothConnect.request();
      final locationStatus = await Permission.location.request();

      return scanStatus.isGranted &&
          connectStatus.isGranted &&
          locationStatus.isGranted;
    }
    return true;
  }

  Future<void> startScan() async {
    if (await checkPermissions()) {
      // Check if bluetooth is on
      if (FlutterBluePlus.adapterStateNow != BluetoothAdapterState.on) {
        try {
          if (Platform.isAndroid) {
            await FlutterBluePlus.turnOn();
          }
        } catch (e) {
          debugPrint('Could not turn on Bluetooth: $e');
        }
      }

      await FlutterBluePlus.startScan(
        timeout: const Duration(seconds: 10),
        androidUsesFineLocation: true,
      );
    } else {
      throw Exception('Bluetooth permissions not granted');
    }
  }

  Future<void> stopScan() async {
    await FlutterBluePlus.stopScan();
  }

  Future<void> connect(BluetoothDevice device) async {
    try {
      await stopScan();
      await device.connect(autoConnect: false);
      _connectedDevice = device;

      // Request MTU for faster transmission (optional, may fail on some
      // devices). Writes stay at [chunkSize] whatever is negotiated.
      if (Platform.isAndroid) {
        try {
          await device.requestMtu(512);
        } catch (e) {
          debugPrint('MTU request failed (non-critical): $e');
        }
      }

      // Small delay to ensure connection is stable before discovering services
      await Future.delayed(const Duration(milliseconds: 500));

      await _findWriteCharacteristic(device);

      // Remember this printer so later prints can auto-reconnect to it.
      await _rememberDevice(device);

      // Listen for disconnection
      await _connectionSub?.cancel();
      _connectionSub = device.connectionState.listen((state) {
        if (state == BluetoothConnectionState.disconnected) {
          _connectedDevice = null;
          _writeCharacteristic = null;
          _useWriteWithoutResponse = false;
        }
      });
    } catch (e) {
      debugPrint('Connection error: $e');
      rethrow;
    }
  }

  Future<void> disconnect() async {
    await _connectionSub?.cancel();
    _connectionSub = null;
    if (_connectedDevice != null) {
      await _connectedDevice!.disconnect();
      _connectedDevice = null;
      _writeCharacteristic = null;
      _useWriteWithoutResponse = false;
    }
  }

  /// Bluetooth address of the printer this device prints to, or null.
  /// Bluetooth shop sync leaves it out, so it never dials the printer.
  static Future<String?> rememberedPrinterAddress() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final id = (prefs.getString(_kLastPrinterId) ?? '').trim();
      return id.isEmpty ? null : id.toUpperCase();
    } catch (_) {
      return null;
    }
  }

  /// Name of the printer this device last used, or null.
  Future<String?> lastPrinterName() async {
    final prefs = await SharedPreferences.getInstance();
    if ((prefs.getString(_kLastPrinterId) ?? '').isEmpty) return null;
    final name = prefs.getString(_kLastPrinterName) ?? '';
    return name.isEmpty ? 'Bluetooth printer' : name;
  }

  /// Disconnects and forgets the remembered printer (auto-print stops).
  Future<void> forgetPrinter() async {
    await disconnect();
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_kLastPrinterId);
    await prefs.remove(_kLastPrinterName);
  }

  Future<void> _rememberDevice(BluetoothDevice device) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_kLastPrinterId, device.remoteId.str);
      await prefs.setString(_kLastPrinterName, device.platformName);
    } catch (e) {
      debugPrint('Could not persist last printer: $e');
    }
  }

  /// The last printer we connected to, reconstructed from its saved id, or
  /// null if we have never connected on this device.
  Future<BluetoothDevice?> _lastKnownDevice() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final id = prefs.getString(_kLastPrinterId);
      if (id == null || id.isEmpty) return null;
      return BluetoothDevice.fromId(id);
    } catch (e) {
      debugPrint('Could not load last printer: $e');
      return null;
    }
  }

  /// Connect with a few retries — cheap thermal printers routinely refuse the
  /// first BLE connect attempt after going idle.
  Future<void> _connectWithRetry(BluetoothDevice device,
      {int attempts = 3}) async {
    for (var attempt = 1; attempt <= attempts; attempt++) {
      try {
        await connect(device);
        return;
      } catch (e) {
        debugPrint('Connect attempt $attempt/$attempts failed: $e');
        if (attempt == attempts) rethrow;
        await Future.delayed(Duration(milliseconds: 400 * attempt));
      }
    }
  }

  /// Ensure there is a live connection with a usable write characteristic
  /// before printing. Transparently reconnects to the current or last-used
  /// printer when the link has dropped — the common cause of "it stopped
  /// printing". Throws only when no printer has ever been connected.
  Future<void> _ensureReady() =>
      _readying ??= _ensureReadyNow().whenComplete(() => _readying = null);

  Future<void> _ensureReadyNow() async {
    final current = _connectedDevice;
    if (current != null &&
        current.isConnected &&
        _writeCharacteristic != null) {
      return;
    }

    // Fall back to the last-known printer when we have no live handle.
    final device = current ?? await _lastKnownDevice();
    if (device == null) {
      throw Exception('Printer not connected');
    }

    await _connectWithRetry(device);

    if (_writeCharacteristic == null) {
      await _findWriteCharacteristic(device);
    }
  }

  // Known thermal printer service and characteristic UUIDs
  static const List<String> _knownPrinterServiceUuids = [
    '0000ff00-0000-1000-8000-00805f9b34fb', // Common Chinese printers
    '49535343-fe7d-4ae5-8fa9-9fafd205e455', // ISSC Serial Port Service
    'e7810a71-73ae-499d-8c15-faa9aef0c3f2', // Some thermal printers
    '000018f0-0000-1000-8000-00805f9b34fb', // Some ESC/POS printers
  ];

  static const List<String> _knownPrinterCharacteristicUuids = [
    '0000ff02-0000-1000-8000-00805f9b34fb', // Common Chinese printers write characteristic
    '49535343-8841-43f4-a8d4-ecbe34729bb3', // ISSC write characteristic
    'bef8d6c9-9c21-4c9e-b632-bd58c1009f9f', // Some thermal printers
    '00002af1-0000-1000-8000-00805f9b34fb', // Some ESC/POS printers
  ];

  bool _isKnownPrinterService(String uuid) {
    final lowerUuid = uuid.toLowerCase();
    return _knownPrinterServiceUuids
        .any((known) => lowerUuid.contains(known.toLowerCase()));
  }

  bool _isKnownPrinterCharacteristic(String uuid) {
    final lowerUuid = uuid.toLowerCase();
    return _knownPrinterCharacteristicUuids
        .any((known) => lowerUuid.contains(known.toLowerCase()));
  }

  Future<void> _findWriteCharacteristic(BluetoothDevice device) async {
    List<BluetoothService> services = await device.discoverServices();

    BluetoothCharacteristic? fallbackCharacteristic;
    bool fallbackUseWithoutResponse = false;

    // Log all services and characteristics for debugging
    for (var service in services) {
      debugPrint('Service: ${service.uuid}');
      for (var characteristic in service.characteristics) {
        debugPrint(
            '  Characteristic: ${characteristic.uuid}, props: ${characteristic.properties}');
      }
    }

    // First pass: Look for known printer characteristics
    for (var service in services) {
      final isKnownService = _isKnownPrinterService(service.uuid.toString());

      for (var characteristic in service.characteristics) {
        try {
          final props = characteristic.properties;
          final isKnownChar =
              _isKnownPrinterCharacteristic(characteristic.uuid.toString());
          final isWritable = props.write || props.writeWithoutResponse;

          if (!isWritable) continue;

          // If this is a known printer characteristic, use it immediately
          if (isKnownChar || isKnownService) {
            _writeCharacteristic = characteristic;
            _useWriteWithoutResponse = props.writeWithoutResponse;
            debugPrint(
                'Using known printer characteristic: ${characteristic.uuid} (writeWithoutResponse: $_useWriteWithoutResponse)');
            return;
          }

          // Store as fallback if it's writable
          if (fallbackCharacteristic == null || props.writeWithoutResponse) {
            fallbackCharacteristic = characteristic;
            fallbackUseWithoutResponse = props.writeWithoutResponse;
          }
        } catch (e) {
          continue;
        }
      }
    }

    // Use fallback if no known characteristic found
    if (fallbackCharacteristic != null) {
      _writeCharacteristic = fallbackCharacteristic;
      _useWriteWithoutResponse = fallbackUseWithoutResponse;
      debugPrint(
          'Using fallback characteristic: ${fallbackCharacteristic.uuid} (writeWithoutResponse: $_useWriteWithoutResponse)');
      return;
    }

    throw Exception('No write characteristic found');
  }

  /// Prints [sale] as one queued job that also numbers the copy: the
  /// next print number is read, the receipt printed (with a REPRINT label
  /// from the second copy on) and the number recorded, all inside the job.
  /// So an auto-print and a manual Print fired together can never both
  /// claim the original. Returns the number printed.
  Future<int> printNumbered(
    Sale sale,
    ReceiptSettings settings, {
    required Future<int> Function() nextNumber,
    required Future<void> Function(int printNumber) markPrinted,
  }) =>
      _enqueue(() async {
        final number = await nextNumber();
        final override = debugPrintOverride;
        if (override != null) {
          await override(sale, settings, number);
        } else {
          await _printReceiptNow(sale, settings, number);
        }
        await markPrinted(number);
        return number;
      });

  /// Tests replace the Bluetooth print with this.
  @visibleForTesting
  Future<void> Function(Sale sale, ReceiptSettings settings, int printNumber)?
      debugPrintOverride;

  Future<void> _printReceiptNow(
    Sale sale,
    ReceiptSettings settings,
    int printNumber,
  ) async {
    await _ensureReady();

    final customerId = sale.customerId;
    final customer = customerId == null
        ? null
        : await CustomerRepository().getCustomerById(customerId);
    final bonusRule = await BonusRuleService().load();
    final document = ReceiptDocument.build(
      sale,
      settings,
      customer: customer,
      bonusRuleEnabled: bonusRule.enabled,
      money: MoneyFormat.current.printable,
      fallbackShopName: accountShopName(),
      printNumber: printNumber,
    );

    final profile = await CapabilityProfile.load();
    final generator = Generator(PaperSize.mm58, profile);
    final bytes = <int>[
      ...receiptBytes(generator, document),
      ...generator.feed(2),
      ...generator.cut(),
    ];

    // Send bytes to printer using the appropriate write method
    await _sendBytesToPrinter(bytes);
  }

  /// ESC/POS for [document] on 32-character, 58 mm paper.
  @visibleForTesting
  static List<int> receiptBytes(Generator generator, ReceiptDocument document) {
    final bytes = <int>[];
    for (final line in document.lines) {
      switch (line) {
        case ReceiptTitle(:final text):
          // Double height, single width: double width clips on 58 mm.
          bytes.addAll(generator.text(
            text,
            styles: const PosStyles(
              align: PosAlign.center,
              height: PosTextSize.size2,
              bold: true,
            ),
          ));
        case ReceiptCentered(:final text, :final bold):
          bytes.addAll(generator.text(
            text,
            styles: PosStyles(align: PosAlign.center, bold: bold),
          ));
        case ReceiptText(:final text, :final indent):
          bytes.addAll(generator.text('${'  ' * indent}$text'));
        case ReceiptMeta(:final date, :final reference):
          bytes.addAll(generator.row([
            PosColumn(text: date, width: 8),
            PosColumn(
              text: reference,
              width: 4,
              styles: const PosStyles(align: PosAlign.right),
            ),
          ]));
        case ReceiptPair(:final label, :final value, :final emphasis):
          final bold = emphasis != ReceiptEmphasis.normal;
          final height = emphasis == ReceiptEmphasis.total
              ? PosTextSize.size2
              : PosTextSize.size1;
          bytes.addAll(generator.row([
            PosColumn(
              text: label,
              width: 6,
              styles: PosStyles(bold: bold, height: height),
            ),
            PosColumn(
              text: value,
              width: 6,
              styles: PosStyles(
                align: PosAlign.right,
                bold: bold,
                height: height,
              ),
            ),
          ]));
        case ReceiptItemLine(:final name, :final detail, :final amount):
          if (detail == null) {
            bytes.addAll(generator.row([
              PosColumn(
                text: name,
                width: 8,
                styles: const PosStyles(bold: true),
              ),
              PosColumn(
                text: amount,
                width: 4,
                styles: const PosStyles(align: PosAlign.right, bold: true),
              ),
            ]));
          } else {
            bytes.addAll(
                generator.text(name, styles: const PosStyles(bold: true)));
            bytes.addAll(generator.row([
              PosColumn(text: '  $detail', width: 8),
              PosColumn(
                text: amount,
                width: 4,
                styles: const PosStyles(align: PosAlign.right),
              ),
            ]));
          }
        case ReceiptDivider():
          bytes.addAll(generator.hr(ch: '-'));
      }
    }
    return bytes;
  }

  /// Prints [document] as it is (a day's sales, not one sale: no print
  /// number), queued like every other job.
  Future<void> printDocument(ReceiptDocument document) => _enqueue(() async {
        final override = debugDocumentPrintOverride;
        if (override != null) return override(document);
        await _ensureReady();
        final profile = await CapabilityProfile.load();
        final generator = Generator(PaperSize.mm58, profile);
        await _sendBytesToPrinter([
          ...receiptBytes(generator, document),
          ...generator.feed(2),
          ...generator.cut(),
        ]);
      });

  /// Tests replace the Bluetooth print of [printDocument] with this.
  @visibleForTesting
  Future<void> Function(ReceiptDocument document)? debugDocumentPrintOverride;

  /// Test print function to verify printer connectivity
  Future<void> testPrint() => _enqueue(_testPrintNow);

  Future<void> _testPrintNow() async {
    await _ensureReady();

    final profile = await CapabilityProfile.load();
    final generator = Generator(PaperSize.mm58, profile);
    List<int> bytes = [];

    bytes += generator.text('*** TEST PRINT ***',
        styles: const PosStyles(
          align: PosAlign.center,
          bold: true,
          height: PosTextSize.size2,
          width: PosTextSize.size2,
        ));
    bytes += generator.feed(1);
    bytes += generator.text('Printer is working!',
        styles: const PosStyles(align: PosAlign.center));
    bytes += generator.feed(1);
    bytes += generator.text(DateTime.now().toString(),
        styles: const PosStyles(align: PosAlign.center));
    bytes += generator.feed(3);
    bytes += generator.cut();

    await _sendBytesToPrinter(bytes);
  }

  /// Sends bytes to the connected printer in chunks.
  ///
  /// If the whole transfer fails (the link dropped between connecting and
  /// writing — the usual cause of a missed receipt), reconnect once and resend
  /// before giving up.
  Future<void> _sendBytesToPrinter(List<int> bytes) async {
    try {
      await _writeAllChunks(bytes);
    } catch (e) {
      debugPrint('Print failed ($e); reconnecting and retrying once...');
      _writeCharacteristic = null;
      await _ensureReady();
      await _writeAllChunks(bytes);
    }
  }

  Future<void> _writeAllChunks(List<int> bytes) async {
    if (_writeCharacteristic == null) {
      throw Exception('Write characteristic not available');
    }

    // ESC/POS initialize command - reset printer to default state
    final initCommand = [0x1B, 0x40]; // ESC @

    // Prepend initialization command
    final dataToSend = [...initCommand, ...bytes];

    debugPrint('Sending ${dataToSend.length} bytes to printer...');
    debugPrint('Using characteristic: ${_writeCharacteristic!.uuid}');
    debugPrint('Write without response: $_useWriteWithoutResponse');

    for (var i = 0; i < dataToSend.length; i += chunkSize) {
      var end = (i + chunkSize < dataToSend.length)
          ? i + chunkSize
          : dataToSend.length;
      final chunk = dataToSend.sublist(i, end);

      try {
        // Try writeWithoutResponse first if supported, as it's more reliable for printers
        await _writeCharacteristic!.write(
          chunk,
          withoutResponse: _useWriteWithoutResponse,
        );
        // Longer delay between chunks for reliability
        await Future.delayed(const Duration(milliseconds: 50));
      } catch (e) {
        debugPrint('Error writing chunk at offset $i: $e');
        // Try with the opposite write mode as fallback
        try {
          await _writeCharacteristic!.write(
            chunk,
            withoutResponse: !_useWriteWithoutResponse,
          );
          await Future.delayed(const Duration(milliseconds: 50));
        } catch (e2) {
          debugPrint('Fallback write also failed: $e2');
          throw Exception('Failed to print: $e');
        }
      }
    }

    debugPrint('Print data sent successfully');
    // Final delay to ensure all data is processed
    await Future.delayed(const Duration(milliseconds: 200));
  }
}
