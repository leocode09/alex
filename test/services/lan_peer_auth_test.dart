import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:alex/models/product.dart';
import 'package:alex/repositories/product_repository.dart';
import 'package:alex/services/admin/install_id_service.dart';
import 'package:alex/services/lan_sync_service.dart';
import 'package:alex/services/sync_service.dart';

import 'lan_fake_peer.dart';

/// Two real [LanSyncService] instances talking over loopback, each on a
/// free port (0) so parallel test runs never collide.
LanSyncService _device({required String installId, required String key}) {
  return LanSyncService.forTesting(
    access: (_) async => LanAccess.allow(shopId: 'shop-1', key: key),
    deviceId: () async => installId,
    listenPort: 0,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // Runs first: InstallIdService caches its id for the whole isolate.
  test('the app LAN service uses the per-install id', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      'install_id': 'install-uuid-123',
    });
    final service = LanSyncService();
    await service.initialize();
    expect(service.deviceId, 'install-uuid-123');
    expect(service.deviceId, await InstallIdService.ensure());
  });

  test('devices with different shop keys never connect', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final a = _device(installId: 'install-a', key: 'key-one');
    final b = _device(installId: 'install-b', key: 'key-two');
    await a.start();
    await b.start();
    expect(a.isRunning && b.isRunning, isTrue);
    try {
      await a.connectToHost('127.0.0.1', port: b.listenPort);
      await waitFor(
        () => b.logs.any((l) => l.contains('not part of this shop')),
        timeout: const Duration(seconds: 5),
        label: 'B refuses A',
      );
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(a.connectedPeerIds, isEmpty);
      expect(b.connectedPeerIds, isEmpty);
    } finally {
      await a.stop();
      await b.stop();
    }
  });

  test('devices with the same shop key connect and sync', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    await ProductRepository().insertProduct(
      Product(id: 'shared-product', name: 'Shared', price: 10, stock: 1),
    );
    final a = _device(installId: 'install-a', key: 'key-one');
    final b = _device(installId: 'install-b', key: 'key-one');
    await a.start();
    await b.start();
    try {
      await a.connectToHost('127.0.0.1', port: b.listenPort);
      await waitFor(
        () =>
            a.connectedPeerIds.contains('install-b') &&
            b.connectedPeerIds.contains('install-a'),
        timeout: const Duration(seconds: 10),
        label: 'mutual connection',
      );
      // Both send a full snapshot on connect; each must accept the other's.
      await waitFor(
        () =>
            b.actions.any((x) =>
                x.deviceId == 'install-a' &&
                x.message.startsWith('Received sync data')) &&
            a.actions.any((x) =>
                x.deviceId == 'install-b' &&
                x.message.startsWith('Received sync data')),
        timeout: const Duration(seconds: 15),
        label: 'sync data exchanged both ways',
      );
      expect(a.lastError, isNull);
      expect(b.lastError, isNull);
    } finally {
      await a.stop();
      await b.stop();
    }
  });

  test('phones with identical build ids no longer collide', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    await ProductRepository().insertProduct(
      Product(id: 'collide-product', name: 'Collide', price: 10, stock: 1),
    );
    // Both instances live in one process, so SyncService reports the same
    // device id for both — exactly the old "identical phones" situation
    // (androidInfo.id is a firmware build label shared by every unit of a
    // model). The LAN id is the per-install id instead, and outbound data is
    // stamped with it, so the phones still see each other as distinct.
    final sharedBuildId = await SyncService().getDeviceId();
    final a = _device(installId: 'install-a', key: 'key-one');
    final b = _device(installId: 'install-b', key: 'key-one');
    await a.start();
    await b.start();
    try {
      expect(a.deviceId, isNot(b.deviceId));
      await a.connectToHost('127.0.0.1', port: b.listenPort);
      await waitFor(
        () => b.actions.any((x) =>
            x.deviceId == 'install-a' &&
            x.message.startsWith('Received sync data')),
        timeout: const Duration(seconds: 15),
        label: 'B accepts data from A despite the shared build id '
            '($sharedBuildId)',
      );
    } finally {
      await a.stop();
      await b.stop();
    }
  });
}
