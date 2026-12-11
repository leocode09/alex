import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:alex/models/category.dart';
import 'package:alex/repositories/category_repository.dart';
import 'package:alex/repositories/json_blob_store.dart';
import 'package:alex/services/database_helper.dart';

/// In-memory storage that can fail or delay writes and counts them.
class _FakeStorage implements StorageHelper {
  final Map<String, String> data = {};
  final List<String> writes = [];
  bool failWrites = false;
  Completer<void>? gate;

  @override
  Future<SharedPreferences> get prefs => throw UnimplementedError();

  @override
  Future<bool> saveData(String key, String jsonData) async {
    final pending = gate;
    if (pending != null) await pending.future;
    if (failWrites) return false;
    writes.add(jsonData);
    data[key] = jsonData;
    return true;
  }

  @override
  Future<String?> getData(String key) async => data[key];

  @override
  Future<bool> deleteData(String key) async => data.remove(key) != null;

  @override
  Future<bool> hasData(String key) async => data.containsKey(key);
}

class _Rec {
  const _Rec(this.id, this.v);
  final String id;
  final int v;
}

JsonBlobStore<_Rec> _store(
  _FakeStorage storage, {
  Future<List<_Rec>> Function()? seed,
  int? maxEntries,
}) {
  return JsonBlobStore<_Rec>(
    key: 'recs',
    storage: storage,
    seed: seed,
    maxEntries: maxEntries,
    compare: (a, b) => a.id.compareTo(b.id),
    decode: (raw) {
      final map = raw as Map;
      return _Rec(map['id'] as String, (map['v'] as num).toInt());
    },
    encode: (r) => {'id': r.id, 'v': r.v},
  );
}

/// A mutation that appends [rec].
bool Function(List<_Rec>) _add(_Rec rec) => (items) {
      items.add(rec);
      return true;
    };

/// Backup files of `recs` in [dir], oldest first.
List<File> _backups(Directory dir) => dir
    .listSync()
    .whereType<File>()
    .where((f) => f.uri.pathSegments.last.startsWith('corrupt_recs_'))
    .toList()
  ..sort((a, b) => a.path.compareTo(b.path));

List<Map<String, dynamic>> _stored(_FakeStorage storage) =>
    (jsonDecode(storage.data['recs']!) as List).cast<Map<String, dynamic>>();

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('JsonBlobStore', () {
    late Directory backupDir;
    final defaultBackupDir = JsonBlobStore.backupDirectory;

    setUp(() {
      backupDir = Directory.systemTemp.createTempSync('blob_backup_test');
      JsonBlobStore.backupDirectory = () async => backupDir;
    });

    tearDown(() {
      JsonBlobStore.backupDirectory = defaultBackupDir;
      backupDir.deleteSync(recursive: true);
    });

    test('a malformed record is skipped and the blob backed up to a file',
        () async {
      final storage = _FakeStorage()
        ..data['recs'] = jsonEncode([
          {'id': 'a', 'v': 1},
          {'id': 'b'}, // no version: decode throws
          'junk',
        ]);
      final store = _store(storage);
      final items = await store.readAll();
      expect(items.map((r) => r.id), ['a']);
      expect(_backups(backupDir), hasLength(1));
      expect(_backups(backupDir).single.readAsStringSync(), contains('junk'));
      // Nothing is copied into SharedPreferences.
      expect(storage.data.keys, ['recs']);

      // Writing works and the backup keeps the original.
      await store.mutate(_add(const _Rec('c', 1)));
      expect(_stored(storage).map((m) => m['id']), ['a', 'c']);
      expect(_backups(backupDir).single.readAsStringSync(), contains('junk'));
    });

    test('each distinct corruption gets its own backup, the last 3 kept',
        () async {
      final storage = _FakeStorage();
      final store = _store(storage);
      for (var i = 0; i < 5; i++) {
        storage.data['recs'] = jsonEncode([
          {'id': 'a', 'v': 1},
          'junk-$i',
        ]);
        store.resetCache();
        await store.readAll();
        // The same corruption read again is not copied twice.
        store.resetCache();
        await store.readAll();
        await Future<void>.delayed(const Duration(milliseconds: 2));
      }
      final kept = _backups(backupDir);
      expect(kept, hasLength(JsonBlobStore.backupsKept));
      expect(kept.first.readAsStringSync(), contains('junk-2'));
      expect(kept.last.readAsStringSync(), contains('junk-4'));
    });

    test('a write that changes nothing retries an unsaved one', () async {
      final storage = _FakeStorage();
      final store = _store(storage);
      storage.failWrites = true;
      expect(await store.mutate(_add(const _Rec('a', 1))), isFalse);
      // The record is in memory; a no-op write still reports it unsaved.
      expect((await store.readAll()).map((r) => r.id), ['a']);
      expect(await store.mutate((_) => false), isFalse);
      expect(await store.persistPending(), isFalse);

      storage.failWrites = false;
      expect(await store.mutate((_) => false), isTrue);
      expect(_stored(storage).map((m) => m['id']), ['a']);
      // Nothing left to save: no further write.
      final writes = storage.writes.length;
      expect(await store.persistPending(), isTrue);
      expect(storage.writes.length, writes);
    });

    test('a large list is encoded in the background and reads back',
        () async {
      final storage = _FakeStorage();
      final store = _store(storage);
      final many = [
        for (var i = 0; i < 1000; i++) _Rec('r${i.toString().padLeft(4, '0')}', i),
      ];
      expect(await store.replaceAll(many), isTrue);
      expect(_stored(storage), hasLength(1000));
      store.resetCache();
      final read = await store.readAll();
      expect(read.map((r) => r.v), [for (var i = 0; i < 1000; i++) i]);
    });

    test('a read right after clear never brings back the cleared data',
        () async {
      final storage = _FakeStorage()
        ..data['recs'] = jsonEncode([
          {'id': 'a', 'v': 1},
        ]);
      final store = _store(storage);
      await store.readAll();

      // A persist is still writing when the store is cleared and read.
      final gate = storage.gate = Completer<void>();
      final writing = store.mutate(_add(const _Rec('b', 1)));
      await Future<void>.delayed(Duration.zero);
      final cleared = store.clear();
      final read = store.readAll();
      storage.gate = null;
      gate.complete();
      await writing;
      await cleared;

      expect(await read, isEmpty);
      expect(storage.data.containsKey('recs'), isFalse);
      await store.mutate(_add(const _Rec('c', 1)));
      expect(_stored(storage).map((m) => m['id']), ['c']);
    });

    test('replaceAll right after clear survives a persist queued before it',
        () async {
      final storage = _FakeStorage()
        ..data['recs'] = jsonEncode([
          {'id': 'a', 'v': 1},
        ]);
      final store = _store(storage);
      await store.readAll();

      // One persist is writing and another is queued behind it when the
      // store is cleared and replaced.
      final gate = storage.gate = Completer<void>();
      final writing = store.mutate(_add(const _Rec('b', 1)));
      await Future<void>.delayed(Duration.zero);
      final queued = store.mutate(_add(const _Rec('c', 1)));
      final cleared = store.clear();
      final replaced = store.replaceAll(const [_Rec('x', 1)]);
      storage.gate = null;
      gate.complete();
      await writing;
      await queued;
      await cleared;
      expect(await replaced, isTrue);

      expect(_stored(storage).map((m) => m['id']), ['x']);
      store.resetCache();
      expect((await store.readAll()).map((r) => r.id), ['x']);
    });

    test('an unreadable root throws and no write overwrites it', () async {
      final storage = _FakeStorage()..data['recs'] = '{not json';
      final store = _store(storage);
      await expectLater(store.readAll(), throwsA(isA<BlobReadException>()));
      await expectLater(
        store.mutate(_add(const _Rec('x', 1))),
        throwsA(isA<BlobReadException>()),
      );
      expect(storage.data['recs'], '{not json');
      // Read twice (read and mutate), backed up once.
      expect(_backups(backupDir), hasLength(1));
      expect(_backups(backupDir).single.readAsStringSync(), '{not json');
      expect(
        await guardBlobWrite('test', () async {
          return store.mutate((items) => true);
        }),
        isFalse,
      );
    });

    test('a root that is not a list is treated as unreadable', () async {
      final storage = _FakeStorage()..data['recs'] = '{"id":"a"}';
      await expectLater(
          _store(storage).readAll(), throwsA(isA<BlobReadException>()));
      expect(storage.data['recs'], '{"id":"a"}');
    });

    test('writes are visible at once and disk always ends at the latest',
        () async {
      final storage = _FakeStorage();
      final store = _store(storage);
      await store.readAll();
      storage.gate = Completer<void>();
      final first = store.mutate(_add(const _Rec('a', 1)));
      final second =
          store.mutate(_add(const _Rec('b', 1)));
      final third = store.mutate((items) {
        items[0] = const _Rec('a', 2);
        return true;
      });
      // Reads see every write before anything reached disk.
      final now = await store.readAll();
      expect(now.map((r) => '${r.id}${r.v}'), ['a2', 'b1']);
      storage.gate!.complete();
      expect(await Future.wait([first, second, third]), [true, true, true]);
      // Coalesced: later persists find nothing new to write.
      expect(storage.writes.length, lessThan(3));
      expect(_stored(storage).map((m) => '${m['id']}${m['v']}'), ['a2', 'b1']);
    });

    test('concurrent mutations right after a cold start are all kept',
        () async {
      final storage = _FakeStorage()
        ..data['recs'] = jsonEncode([
          {'id': 'a', 'v': 1}
        ]);
      final store = _store(storage);
      await Future.wait([
        for (final id in ['b', 'c', 'd'])
          store.mutate(_add(_Rec(id, 1))),
      ]);
      expect((await store.readAll()).map((r) => r.id), ['a', 'b', 'c', 'd']);
      expect(_stored(storage).length, 4);
    });

    test('a failed persist keeps memory and is retried by the next write',
        () async {
      final storage = _FakeStorage();
      final store = _store(storage);
      storage.failWrites = true;
      expect(
          await store.mutate(_add(const _Rec('a', 1))),
          isFalse);
      expect((await store.readAll()).single.id, 'a');
      storage.failWrites = false;
      expect(
          await store.mutate(_add(const _Rec('b', 1))),
          isTrue);
      expect(_stored(storage).map((m) => m['id']), ['a', 'b']);
    });

    test('the seed runs only when nothing was ever stored', () async {
      final storage = _FakeStorage();
      var seeds = 0;
      Future<List<_Rec>> seed() async {
        seeds++;
        return const [_Rec('s', 1)];
      }

      final store = _store(storage, seed: seed);
      expect((await store.readAll()).single.id, 's');
      await store.flush();
      await store.mutate((items) {
        items.clear();
        return true;
      });
      store.resetCache(); // App restart.
      expect(await store.readAll(), isEmpty);
      expect(seeds, 1);

      await store.clear();
      expect((await store.readAll()).single.id, 's');
      expect(seeds, 2);
    });

    test('maxEntries trims in sort order', () async {
      final store = _store(_FakeStorage(), maxEntries: 2);
      await store.replaceAll(const [_Rec('c', 1), _Rec('a', 1), _Rec('b', 1)]);
      expect((await store.readAll()).map((r) => r.id), ['a', 'b']);
    });
  });

  // The repository caches are static, so these tests share state and run
  // in order: tombstones written by one stay for the next.
  group('CategoryRepository', () {
    setUp(() async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      await CategoryRepository().clearLocal();
    });

    test('defaults are seeded on first run only', () async {
      final repo = CategoryRepository();
      expect(await repo.getAllCategories(), isNotEmpty);
      for (final c in await repo.getAllCategories()) {
        expect(c.updatedAt, CategoryRepository.defaultsVersion);
      }
    });

    test('a tombstoned default is not re-seeded after a wipe', () async {
      final repo = CategoryRepository();
      final first = (await repo.getAllCategories()).first;
      await repo.deleteCategory(first.id);
      await repo.clearLocal();
      final ids = (await repo.getAllCategories()).map((c) => c.id);
      expect(ids, isNot(contains(first.id)));
    });

    test('sync never resurrects a deleted category', () async {
      final repo = CategoryRepository();
      final now = DateTime.now();
      final c = Category(id: 'cat-x', name: 'X', createdAt: now, updatedAt: now);
      await repo.insertCategory(c);
      await repo.deleteCategory('cat-x');
      final applied = await repo.upsertFromSync([
        Category(
          id: 'cat-x',
          name: 'X again',
          createdAt: now,
          updatedAt: now.add(const Duration(minutes: 1)),
        ),
      ]);
      expect(applied, isEmpty);
      expect(await repo.getCategoryById('cat-x'), isNull);
    });

    test('deleting the last category keeps the list empty', () async {
      final repo = CategoryRepository();
      expect(await repo.getAllCategories(), isNotEmpty);
      for (final c in await repo.getAllCategories()) {
        expect(await repo.deleteCategory(c.id), isTrue);
      }
      expect(await repo.getAllCategories(), isEmpty);
      // Stored as an empty list (not absent), so a restart does not seed.
      expect(await StorageHelper().getData('categories'), '[]');
      expect(await repo.getDeletedCategoryIds(), isNotEmpty);
    });
  });
}
