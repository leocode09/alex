import 'dart:async';
import 'dart:io';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:esc_pos_utils/esc_pos_utils.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../models/sale.dart';
import 'package:intl/intl.dart';

import '../providers/receipt_provider.dart';
import '../repositories/customer_repository.dart';
import 'bonus_rule_service.dart';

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

  BluetoothDevice? get connectedDevice => _connectedDevice;
  bool get isConnected =>
      _connectedDevice != null && _connectedDevice!.isConnected;

  Stream<List<ScanResult>> get scanResults => FlutterBluePlus.scanResults;
  Stream<bool> get isScanning => FlutterBluePlus.isScanning;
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
          print('Could not turn on Bluetooth: $e');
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

      // Request MTU for faster transmission (optional, may fail on some devices)
      if (Platform.isAndroid) {
        try {
          await device.requestMtu(512);
        } catch (e) {
          print('MTU request failed (non-critical): $e');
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
      print('Connection error: $e');
      rethrow;
    }
  }

  Future<void> disconnect() async {
    if (_connectedDevice != null) {
      await _connectedDevice!.disconnect();
      _connectedDevice = null;
      _writeCharacteristic = null;
      _useWriteWithoutResponse = false;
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
    await _connectionSub?.cancel();
    _connectionSub = null;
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
      print('Could not persist last printer: $e');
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
      print('Could not load last printer: $e');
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
        print('Connect attempt $attempt/$attempts failed: $e');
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
      print('Service: ${service.uuid}');
      for (var characteristic in service.characteristics) {
        print(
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
            print(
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
      print(
          'Using fallback characteristic: ${fallbackCharacteristic.uuid} (writeWithoutResponse: $_useWriteWithoutResponse)');
      return;
    }

    throw Exception('No write characteristic found');
  }

  Future<void> printReceipt(
    Sale sale,
    ReceiptSettings settings, {
    int printNumber = 1,
  }) =>
      _enqueue(() => _printReceiptNow(sale, settings, printNumber));

  Future<void> _printReceiptNow(
    Sale sale,
    ReceiptSettings settings,
    int printNumber,
  ) async {
    await _ensureReady();

    final profile = await CapabilityProfile.load();
    final generator = Generator(PaperSize.mm58, profile);
    List<int> bytes = [];

    // ===== HEADER =====
    // Shop name in double-height bold (single line for impact, no wasted
    // double-width which often clips on 58mm). Address/phone are joined into
    // a single centered line where possible to save paper.
    bytes += generator.text(
      settings.shopName.toUpperCase(),
      styles: const PosStyles(
        align: PosAlign.center,
        height: PosTextSize.size2,
        bold: true,
      ),
    );
    final addressParts = <String>[
      if (settings.addressLine1.isNotEmpty) settings.addressLine1,
      if (settings.addressLine2.isNotEmpty) settings.addressLine2,
    ];
    if (addressParts.isNotEmpty) {
      bytes += generator.text(
        addressParts.join(' · '),
        styles: const PosStyles(align: PosAlign.center),
      );
    }
    if (settings.phone.isNotEmpty) {
      bytes += generator.text(
        settings.phone,
        styles: const PosStyles(align: PosAlign.center),
      );
    }

    // ===== META: date · id, with print label inline when reprint =====
    bytes += generator.hr(ch: '-');
    final dateFormat = DateFormat('d MMM y HH:mm');
    bytes += generator.row([
      PosColumn(text: dateFormat.format(sale.createdAt), width: 8),
      PosColumn(
        text: '#${sale.id.substring(0, 6)}',
        width: 4,
        styles: const PosStyles(align: PosAlign.right),
      ),
    ]);
    if (printNumber > 1) {
      bytes += generator.text(
        'REPRINT #$printNumber',
        styles: const PosStyles(align: PosAlign.center, bold: true),
      );
    }

    // ===== PARTIES (only when present) =====
    final sellerLabel = sale.employeeId.trim();
    final hasSeller =
        sellerLabel.isNotEmpty && sellerLabel != 'default-employee';

    String? customerName;
    String? customerPhone;
    String? customerEmail;
    if (sale.customerId != null) {
      final rawId = sale.customerId!;
      final looksLikeId = rawId.startsWith('cust_');
      customerName = rawId;
      if (looksLikeId) {
        final customer = await CustomerRepository().getCustomerById(rawId);
        if (customer != null) {
          customerName = customer.name;
          customerPhone = customer.phone;
          customerEmail = customer.email;
        } else if (sale.customerNameSnapshot != null) {
          customerName = sale.customerNameSnapshot;
        }
      }
    }

    if (hasSeller || customerName != null) {
      bytes += generator.hr(ch: '-');
      if (hasSeller && customerName != null) {
        // Pack seller and customer onto a single row when both are short
        // enough; otherwise fall back to two compact lines.
        final sellerText = 'Seller: $sellerLabel';
        final customerText = 'Customer: $customerName';
        if (sellerText.length + customerText.length + 2 <= 32) {
          bytes += generator.row([
            PosColumn(text: sellerText, width: 6),
            PosColumn(
              text: customerText,
              width: 6,
              styles: const PosStyles(align: PosAlign.right),
            ),
          ]);
        } else {
          bytes += generator.text(sellerText);
          bytes += generator.text(customerText);
        }
      } else if (hasSeller) {
        bytes += generator.text('Seller: $sellerLabel');
      } else if (customerName != null) {
        bytes += generator.text('Customer: $customerName');
      }
      if ((customerPhone ?? '').isNotEmpty) {
        bytes += generator.text('  $customerPhone');
      }
      if ((customerEmail ?? '').isNotEmpty) {
        bytes += generator.text('  $customerEmail');
      }
    }

    // ===== ITEMS =====
    bytes += generator.hr(ch: '-');
    for (var i = 0; i < sale.items.length; i++) {
      final item = sale.items[i];
      final numberedName = '${i + 1}. ${item.productName}';
      // Compact single-line for quantity 1 with no per-unit discount; the
      // unit price equals the line subtotal so showing both is redundant.
      final canSingleLine = item.quantity == 1 &&
          (item.discount == null || item.discount == 0);
      if (canSingleLine) {
        bytes += generator.row([
          PosColumn(
            text: numberedName,
            width: 8,
            styles: const PosStyles(bold: true),
          ),
          PosColumn(
            text: '\$${item.subtotal.toStringAsFixed(2)}',
            width: 4,
            styles: const PosStyles(align: PosAlign.right, bold: true),
          ),
        ]);
      } else {
        bytes += generator.text(
          numberedName,
          styles: const PosStyles(bold: true),
        );
        bytes += generator.row([
          PosColumn(
            text: '  ${item.quantity} x \$${item.price.toStringAsFixed(2)}',
            width: 8,
          ),
          PosColumn(
            text: '\$${item.subtotal.toStringAsFixed(2)}',
            width: 4,
            styles: const PosStyles(align: PosAlign.right),
          ),
        ]);
      }
    }

    // ===== TOTALS =====
    bytes += generator.hr(ch: '-');

    if (sale.creditApplied > 0) {
      bytes += generator.row([
        PosColumn(text: 'Subtotal', width: 6),
        PosColumn(
          text: '\$${(sale.total + sale.creditApplied).toStringAsFixed(2)}',
          width: 6,
          styles: const PosStyles(align: PosAlign.right),
        ),
      ]);
      bytes += generator.row([
        PosColumn(text: 'Credit applied', width: 6),
        PosColumn(
          text: '-\$${sale.creditApplied.toStringAsFixed(2)}',
          width: 6,
          styles: const PosStyles(align: PosAlign.right),
        ),
      ]);
    }

    bytes += generator.row([
      PosColumn(
        text: 'TOTAL',
        width: 6,
        styles: const PosStyles(bold: true, height: PosTextSize.size2),
      ),
      PosColumn(
        text: '\$${sale.total.toStringAsFixed(2)}',
        width: 6,
        styles: const PosStyles(
          align: PosAlign.right,
          bold: true,
          height: PosTextSize.size2,
        ),
      ),
    ]);

    // Payment line (skipped for Cash since Cash Received is shown below)
    final isCash =
        sale.paymentMethod == 'Cash' && sale.cashReceived != null;
    if (!isCash) {
      bytes += generator.row([
        PosColumn(text: sale.paymentMethod, width: 6),
        PosColumn(
          text: '\$${sale.amountPaid.toStringAsFixed(2)}',
          width: 6,
          styles: const PosStyles(align: PosAlign.right),
        ),
      ]);
    } else {
      bytes += generator.row([
        PosColumn(text: 'Cash Received', width: 6),
        PosColumn(
          text: '\$${sale.cashReceived!.toStringAsFixed(2)}',
          width: 6,
          styles: const PosStyles(align: PosAlign.right),
        ),
      ]);
      if (sale.change != null && sale.change! > 0) {
        bytes += generator.row([
          PosColumn(
            text: 'Change Due',
            width: 6,
            styles: const PosStyles(bold: true),
          ),
          PosColumn(
            text: '\$${sale.change!.toStringAsFixed(2)}',
            width: 6,
            styles: const PosStyles(align: PosAlign.right, bold: true),
          ),
        ]);
      }
    }

    // Pay Later / partial-payment summary: print Paid + Amount Due rows
    // whenever the customer still owes money on this sale, regardless of
    // payment method. Skip if the cash branch already covered the math.
    final hasUnpaidBalance = !sale.isPaidInFull;
    if (hasUnpaidBalance && !isCash) {
      bytes += generator.row([
        PosColumn(text: 'Paid', width: 6),
        PosColumn(
          text: '\$${sale.amountPaid.toStringAsFixed(2)}',
          width: 6,
          styles: const PosStyles(align: PosAlign.right),
        ),
      ]);
      bytes += generator.row([
        PosColumn(
          text: 'Amount Due',
          width: 6,
          styles: const PosStyles(bold: true),
        ),
        PosColumn(
          text: '\$${sale.amountDue.toStringAsFixed(2)}',
          width: 6,
          styles: const PosStyles(align: PosAlign.right, bold: true),
        ),
      ]);
    } else if (hasUnpaidBalance && isCash) {
      // Cash undercharge → still surface the outstanding balance.
      bytes += generator.row([
        PosColumn(
          text: 'Amount Due',
          width: 6,
          styles: const PosStyles(bold: true),
        ),
        PosColumn(
          text: '\$${sale.amountDue.toStringAsFixed(2)}',
          width: 6,
          styles: const PosStyles(align: PosAlign.right, bold: true),
        ),
      ]);
    }

    // ===== REWARDS (compact, only when active) =====
    final bonusRule = await BonusRuleService().load();
    if (bonusRule.enabled &&
        sale.customerId != null &&
        (sale.bonusEarned > 0 ||
            sale.customerCreditBalanceAfter > 0 ||
            sale.customerTotalSpentAfter > 0)) {
      bytes += generator.hr(ch: '-');
      bytes += generator.text(
        'REWARDS',
        styles: const PosStyles(align: PosAlign.center, bold: true),
      );
      if (sale.bonusEarned > 0) {
        bytes += generator.row([
          PosColumn(text: 'Bonus earned', width: 7),
          PosColumn(
            text: '+\$${sale.bonusEarned.toStringAsFixed(2)}',
            width: 5,
            styles: const PosStyles(align: PosAlign.right, bold: true),
          ),
        ]);
      }
      if (sale.customerCreditBalanceAfter > 0 ||
          sale.bonusEarned > 0 ||
          sale.creditApplied > 0) {
        bytes += generator.row([
          PosColumn(text: 'Credit balance', width: 7),
          PosColumn(
            text: '\$${sale.customerCreditBalanceAfter.toStringAsFixed(2)}',
            width: 5,
            styles: const PosStyles(align: PosAlign.right),
          ),
        ]);
      }
      if (sale.customerTotalSpentAfter > 0) {
        bytes += generator.row([
          PosColumn(text: 'Lifetime spent', width: 7),
          PosColumn(
            text: '\$${sale.customerTotalSpentAfter.toStringAsFixed(2)}',
            width: 5,
            styles: const PosStyles(align: PosAlign.right),
          ),
        ]);
      }
    }

    // ===== FOOTER =====
    bytes += generator.hr(ch: '-');
    bytes += generator.text(
      settings.footerMessage,
      styles: const PosStyles(align: PosAlign.center, bold: true),
    );

    bytes += generator.feed(2);
    bytes += generator.cut();

    // Send bytes to printer using the appropriate write method
    await _sendBytesToPrinter(bytes);
  }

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
      print('Print failed ($e); reconnecting and retrying once...');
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

    print('Sending ${dataToSend.length} bytes to printer...');
    print('Using characteristic: ${_writeCharacteristic!.uuid}');
    print('Write without response: $_useWriteWithoutResponse');

    // Use a smaller chunk size for better compatibility
    // Many thermal printers work better with smaller chunks
    const int chunkSize = 20;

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
        print('Error writing chunk at offset $i: $e');
        // Try with the opposite write mode as fallback
        try {
          await _writeCharacteristic!.write(
            chunk,
            withoutResponse: !_useWriteWithoutResponse,
          );
          await Future.delayed(const Duration(milliseconds: 50));
        } catch (e2) {
          print('Fallback write also failed: $e2');
          throw Exception('Failed to print: $e');
        }
      }
    }

    print('Print data sent successfully');
    // Final delay to ensure all data is processed
    await Future.delayed(const Duration(milliseconds: 200));
  }
}
