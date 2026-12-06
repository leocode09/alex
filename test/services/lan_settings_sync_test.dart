import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:alex/models/shop_app_settings.dart';
import 'package:alex/models/sync_data.dart';
import 'package:alex/services/lan_sync_service.dart';
import 'package:alex/services/shop_app_settings_service.dart';

import 'lan_fake_peer.dart';

const _shopKey = 'settings-test-shop-key';

/// Own file (own process): the only local records are the default
/// categories, whose fixed version keeps them out of every delta — so a
/// settings edit is the only change to share.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('a settings-only change reaches peers, and is applied from them',
      () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final service = LanSyncService.forTesting(
      access: (_) async =>
          const LanAccess.allow(shopId: 'shop-settings', key: _shopKey),
      deviceId: () async => 'service-device',
      listenPort: 0,
    );
    await service.initialize();
    await service.start();
    final peer = await LanFakePeer.connect(
      id: 'settings_peer',
      key: _shopKey,
      port: service.listenPort,
    );
    try {
      await waitFor(
        () => service.logs.any((l) => l.contains('Shared full sync data')),
        timeout: const Duration(seconds: 10),
        label: 'connect snapshot sent',
      );
      expect(peer.sawSyncContaining('"shopAppSettings"'), isFalse);

      // The owner edits shop settings: nothing else changed.
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        'shop_app_settings_updated_at',
        DateTime.now().toIso8601String(),
      );
      final before = peer.received.length;
      service.triggerSync(reason: 'settings_changed');
      await waitFor(
        () => peer.sawSyncContaining('"shopAppSettings"', skip: before),
        timeout: const Duration(seconds: 10),
        label: 'settings-only delta reaches the peer',
      );

      // Inbound: a settings-only payload (no records) is applied too.
      final newer = DateTime.now().add(const Duration(minutes: 5));
      peer.send({
        'type': 'sync_data',
        'messageId': 'settings_peer-1',
        'protocolVersion': 2,
        'fromId': 'settings_peer',
        'sentAt': DateTime.now().toIso8601String(),
        'data': SyncData(
          products: const [],
          categories: const [],
          customers: const [],
          employees: const [],
          expenses: const [],
          sales: const [],
          stores: const [],
          shopAppSettings: ShopAppSettings(
            receipt: const {'footer': 'From the owner'},
            updatedAt: newer,
          ),
          deviceId: 'settings_peer',
        ).toJson(),
      });
      await waitFor(
        () async => (await ShopAppSettingsService().loadLocal())
            .updatedAt
            .isAtSameMomentAs(newer),
        timeout: const Duration(seconds: 10),
        label: 'settings-only payload applied',
      );
    } finally {
      await peer.close();
      await service.stop();
    }
  }, timeout: const Timeout(Duration(minutes: 1)));
}
