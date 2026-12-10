import 'package:flutter_test/flutter_test.dart';

import 'package:alex/models/sync_data.dart';
import 'package:alex/services/sync_event_bus.dart';

Future<void> _afterWindow() => Future<void>.delayed(
    SyncEventBus.coalesceWindow + const Duration(milliseconds: 50));

void main() {
  test('a burst of emits is delivered once with the union of collections',
      () async {
    final events = <SyncEvent>[];
    final sub = SyncEventBus.instance.stream.listen(events.add);
    addTearDown(sub.cancel);
    SyncEventBus.instance
      ..emit(reason: 'a', collections: {SyncCollections.products})
      ..emit(reason: 'b', collections: {SyncCollections.sales})
      ..emit(reason: 'a', collections: {SyncCollections.products});
    await Future<void>.delayed(Duration.zero);
    expect(events, isEmpty);
    await _afterWindow();
    expect(events, hasLength(1));
    final event = events.single;
    expect(event.reason, 'a,b');
    expect(
        event.collections, {SyncCollections.products, SyncCollections.sales});
    expect(event.touches(SyncCollections.products), isTrue);
    expect(event.touches(SyncCollections.customers), isFalse);
  });

  test('an unscoped emit in the burst makes the event touch everything',
      () async {
    final events = <SyncEvent>[];
    final sub = SyncEventBus.instance.stream.listen(events.add);
    addTearDown(sub.cancel);
    SyncEventBus.instance
      ..emit(collections: {SyncCollections.sales})
      ..emit(reason: 'all');
    await _afterWindow();
    expect(events.single.collections, isEmpty);
    expect(events.single.touches(SyncEvent.settings), isTrue);

    // A later emit starts a new window.
    SyncEventBus.instance.emit(collections: {SyncEvent.settings});
    SyncEventBus.instance.debugFlush();
    await Future<void>.delayed(Duration.zero);
    expect(events, hasLength(2));
    expect(events.last.touches(SyncCollections.products), isFalse);
    expect(events.last.touches(SyncEvent.settings), isTrue);
  });
}
