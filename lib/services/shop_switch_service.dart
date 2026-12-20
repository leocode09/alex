import 'dart:async';

import 'package:flutter/foundation.dart';

import '../models/account_state.dart';
import '../models/owned_shop.dart';
import '../providers/receipt_provider.dart';
import '../repositories/json_blob_store.dart';
import '../repositories/product_repository.dart';
import '../repositories/sale_repository.dart';
import 'bluetooth_sync_service.dart';
import 'cloud/account_service.dart';
import 'data_slot.dart';
import 'database_helper.dart';
import 'db/app_database.dart';
import 'pin_service.dart';
import 'receipt_print_service.dart';
import 'shop_pin_service.dart';
import 'stock_baseline_store.dart';
import 'sync_coordinator.dart';
import 'sync_event_bus.dart';
import 'sync_service.dart';

/// Thrown when the current shop's data could not be saved before a switch.
/// Nothing was switched.
class ShopSwitchException implements Exception {
  const ShopSwitchException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// The storage half of a shop switch: saves every queued write of the
/// active data slot, closes the sales database, drops every in-memory copy
/// of shop data and makes the target slot active (see [DataSlot]).
class ShopDataSlots {
  const ShopDataSlots._();

  /// Saves, then switches to [next]'s slot. Callers stop the sync
  /// transports first; this holds the catalog lock and the sync import
  /// queue while it runs. Throws [ShopSwitchException] (switching nothing)
  /// when the current data cannot be saved.
  static Future<void> switchTo(ShopSelection next) =>
      SyncService.runExclusive(() => ProductRepository().runLocked(() async {
            await _saveEverything();
            await AppDatabase.instance.close();
            await SyncService.resetForDataSlot();
            await ReceiptPrintService.resetForDataSlot();
            // From here to the slot change nothing awaits: no write can land
            // in between with a copy of the previous shop's data.
            JsonBlobStore.resetAllCaches();
            SaleRepository.resetForDataSlot();
            StockBaselineStore.instance.resetCache();
            StorageHelper.resetFolder();
            await DataSlot.select(next);
            // Code formatting money outside widgets follows the new shop.
            await ReceiptSettings.restoreMoneyFormat();
          }));

  static Future<void> _saveEverything() async {
    for (var round = 0; round < 3; round++) {
      await JsonBlobStore.flushAll();
      await StorageHelper.drain();
      if (!JsonBlobStore.anyUnsaved && !ReceiptPrintService.hasUnsaved) {
        return;
      }
    }
    throw const ShopSwitchException(
        'Some changes in this shop could not be saved, so the shop was not '
        'switched. Check the phone storage and try again.');
  }
}

/// Owners of several shops switch this phone between them. Each shop keeps
/// its own data on the phone ([DataSlot]), so a switch is quick, works
/// offline and never mixes the two shops' products, sales or settings.
class ShopSwitchService {
  ShopSwitchService._();
  static final ShopSwitchService instance = ShopSwitchService._();

  /// True while a switch runs (the UI shows progress and refuses another).
  final ValueNotifier<bool> switching = ValueNotifier<bool>(false);

  /// Switches to [target]. Returns null when done, else why it did not.
  Future<String?> switchTo(OwnedShop target) async {
    final account = AccountService().current;
    final uid = account.uid;
    final from = account.linkedShopId;
    if (uid == null || from == null || !account.isOwner) {
      return 'Only a shop owner can switch shops.';
    }
    if (target.id == from) return null;
    if (switching.value) return 'Already switching shops.';
    switching.value = true;
    try {
      // The target's PIN first (bounded): the owner keeps working with it
      // instead of being asked to create one.
      final pin = await ShopPinService()
          .fetch(target.id)
          .timeout(const Duration(seconds: 8),
              onTimeout: () => const ShopPinFetchResult.error('timeout'))
          .catchError((Object _) => const ShopPinFetchResult.error('failed'));
      await SyncCoordinator.instance.runWithTransportsStopped(() async {
        await BluetoothSyncService().setShop(null);
        final home = DataSlot.selection?.homeShopId ??
            await SyncService().localDataShopId() ??
            from;
        await ShopDataSlots.switchTo(
            ShopSelection(homeShopId: home, activeShopId: target.id, uid: uid));
        await PinService().prepareShopSwitch(target.id, pin);
        AccountService().selectShop(target);
        // The plan applied when this returns must already see the new shop
        // (the account stream reaches the coordinator a moment later).
        SyncCoordinator.instance.updateAccount(AccountService().current);
        SyncEventBus.instance.emit(reason: 'shop_switched');
      });
      return null;
    } on ShopSwitchException catch (e) {
      return e.message;
    } catch (e) {
      debugPrint('ShopSwitchService: switch failed: $e');
      return 'Could not switch shops. Try again.';
    } finally {
      switching.value = false;
    }
  }

  /// Whether [account] may switch shops (an approved owner).
  static bool canSwitch(AccountState account) =>
      account.isOwner &&
      account.linkedShopId != null &&
      account.stage == AccountStage.approved;
}
