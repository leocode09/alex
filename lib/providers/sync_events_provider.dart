import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../services/sync_event_bus.dart';

/// Every (coalesced) change notification. Prefer [syncChangesProvider],
/// which only fires for the collections a provider actually reads.
final syncEventsProvider = StreamProvider<SyncEvent>((ref) {
  return SyncEventBus.instance.stream;
});

/// Revision counter for one collection (a `SyncCollections` name or
/// [SyncEvent.settings]). It only changes when an event touches that
/// collection, so `ref.watch(syncChangesProvider(SyncCollections.sales))`
/// reloads the sales list after a sales import and not after a category
/// import.
final syncChangesProvider =
    StreamProvider.family<int, String>((ref, collection) {
  var revision = 0;
  return SyncEventBus.instance.stream
      .where((event) => event.touches(collection))
      .map((_) => ++revision);
});

