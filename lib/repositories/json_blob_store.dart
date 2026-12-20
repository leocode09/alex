import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import '../models/sync_data.dart';
import '../services/database_helper.dart';
import '../services/diag/freeze_watch.dart';

/// Thrown when a stored collection cannot be read at all (the JSON root is
/// unparseable or not a list). Every write that depends on the current
/// contents aborts instead of saving a partial list over the stored data.
class BlobReadException implements Exception {
  const BlobReadException(this.key, this.cause);

  final String key;
  final Object cause;

  @override
  String toString() => 'Could not read stored "$key": $cause';
}

/// Thrown by a sync import whose merged records are in memory (every read
/// already sees them) but could not be saved. [appliedIds] are the ids the
/// import inserted or replaced: the caller still runs its follow-up steps
/// for them (stock reconcile, baselines, payment repair), because a
/// re-delivery merges against the in-memory list and reports nothing new.
/// The import still fails, so sync cursors do not advance, and the store
/// retries the save at its next write (a re-delivery that changes nothing
/// retries it too, and fails again while storage refuses it).
class SyncSaveException implements Exception {
  const SyncSaveException(this.key, this.appliedIds);

  final String key;
  final List<String> appliedIds;

  @override
  String toString() => 'Could not save synced "$key"';
}

/// Runs a repository write, turning a read failure (stored list unreadable)
/// into `false` so callers report the failure instead of saving over data.
Future<bool> guardBlobWrite(
  String label,
  Future<bool> Function() write,
) async {
  try {
    return await write();
  } on BlobReadException catch (e) {
    if (kDebugMode) debugPrint('$label refused: $e');
    return false;
  }
}

/// Compares names case-insensitively (raw order breaks ties), so lists read
/// "alice, Bob, Zed" instead of "Bob, Zed, alice".
int compareNames(String a, String b) {
  final byLower = a.toLowerCase().compareTo(b.toLowerCase());
  return byLower != 0 ? byLower : a.compareTo(b);
}

/// One collection stored as a JSON list under a single SharedPreferences
/// key, shared by every blob repository.
///
/// Guarantees (see AGENTS.md "Performance architecture"):
///  - The decoded list is cached in memory after the first read; reads
///    return shallow copies.
///  - [mutate] and [replaceAll] update the cache synchronously, so a read
///    right after a write always sees it, and a read-modify-write can never
///    interleave with another one (the change function is synchronous).
///  - Persists are serialized per key and coalesced: each persist writes the
///    latest cache snapshot, so disk can never end up older than memory
///    because two encodes finished out of order. A failed persist keeps the
///    cache (newer writes are not dropped) and is retried by the next write.
///  - Large lists are encoded/decoded off the UI isolate
///    (`encodeJsonList`, which also runs the per-item encode there, and
///    `decodeJson`).
///  - A malformed record is skipped instead of failing the whole read; an
///    unreadable root throws [BlobReadException] and leaves the stored data
///    untouched. Either way the original blob is first copied to a file
///    (`<app documents>/corrupt_<key>_<ms>.json`, the last
///    [backupsKept] distinct ones per key), never into SharedPreferences.
///  - A load waits for queued storage work (persists, the delete of
///    [clear]), so it can never read a value that is about to be replaced.
///  - A persist queued before [clear] never writes, so a write right after
///    the clear is saved after the clear's delete, not removed by it.
class JsonBlobStore<T> {
  JsonBlobStore({
    required this.key,
    required T? Function(Object? raw) decode,
    required Object? Function(T item) encode,
    int Function(T a, T b)? compare,
    this.maxEntries,
    Future<List<T>> Function()? seed,
    StorageHelper? storage,
  })  : _decode = decode,
        _encode = encode,
        _compare = compare,
        _seed = seed,
        _storage = storage ?? StorageHelper() {
    _all.add(this);
  }

  /// Every store made so far (the repositories keep theirs in statics).
  static final List<JsonBlobStore<dynamic>> _all = [];

  /// Waits until every store's queued saves have finished.
  static Future<void> flushAll() async {
    for (final store in List.of(_all)) {
      await store.flush();
    }
  }

  /// Whether a store holds changes not saved yet (a save failed or is
  /// still queued).
  static bool get anyUnsaved => _all.any((store) => store._dirty);

  /// Drops every store's in-memory copy (the data slot changed): the next
  /// read loads the active slot. A save queued before this skips, since
  /// the cache it would write is gone.
  static void resetAllCaches() {
    for (final store in _all) {
      store.resetCache();
    }
  }

  /// Store of map-shaped records (`fromMap` / `toMap`).
  static JsonBlobStore<T> records<T>({
    required String key,
    required T Function(Map<String, dynamic> map) fromMap,
    required Map<String, dynamic> Function(T item) toMap,
    int Function(T a, T b)? compare,
    int? maxEntries,
    Future<List<T>> Function()? seed,
  }) {
    return JsonBlobStore<T>(
      key: key,
      decode: (raw) =>
          raw is Map ? fromMap(Map<String, dynamic>.from(raw)) : null,
      encode: toMap,
      compare: compare,
      maxEntries: maxEntries,
      seed: seed,
    );
  }

  final String key;

  /// When set, only the first [maxEntries] items (in [compare] order) are
  /// kept after every write.
  final int? maxEntries;
  final T? Function(Object? raw) _decode;
  final Object? Function(T item) _encode;
  final int Function(T a, T b)? _compare;

  /// Contents used when nothing was ever stored under [key] (first run).
  final Future<List<T>> Function()? _seed;
  final StorageHelper _storage;

  /// Folder that receives corrupt-blob backups (tests point it elsewhere).
  @visibleForTesting
  static Future<Directory> Function() backupDirectory =
      getApplicationDocumentsDirectory;

  /// Distinct backups kept per key (oldest deleted first).
  static const int backupsKept = 3;

  /// Records decoded between pauses when a stored list is loaded.
  static const int _decodeSlice = 250;

  /// File name prefix of this store's corrupt-blob backups.
  String get backupPrefix =>
      'corrupt_${key.replaceAll(RegExp(r'[^A-Za-z0-9_.-]'), '_')}_';

  List<T>? _cache;
  Future<List<T>>? _loading;

  /// Bumped by every replacement of the cache so a load that started
  /// earlier never overwrites newer data with what it read from disk.
  int _generation = 0;

  Future<bool> _persistTail = Future<bool>.value(true);
  bool _dirty = false;

  /// Bumped by [clear]. A persist queued before a clear must not write: it
  /// would save state set after the clear, which the clear's queued delete
  /// then removes, while the persist queued for that state skips as clean.
  int _clears = 0;

  /// All items (a shallow copy). Throws [BlobReadException] when the stored
  /// value is unreadable.
  Future<List<T>> readAll() async {
    final cached = _cache;
    if (cached != null) return List<T>.of(cached);
    return List<T>.of(await _ensureLoaded());
  }

  /// Atomically applies [change] to a copy of the items. When it returns
  /// true the copy (re-sorted) becomes the new contents and is persisted.
  /// Resolves to false only when the persist failed (also when [change]
  /// changes nothing but an earlier save is still unsaved and fails again,
  /// so a caller never takes unsaved data for saved); throws
  /// [BlobReadException] (without writing anything) when the current
  /// contents cannot be read.
  Future<bool> mutate(bool Function(List<T> items) change) async {
    while (_cache == null) {
      await _ensureLoaded();
    }
    // Copied after the await: another mutation may have run meanwhile.
    final working = List<T>.of(_cache!);
    if (!change(working)) return persistPending();
    _setCache(working);
    return _persist();
  }

  /// Replaces every item without reading the stored value first (sync
  /// replace-all, clearing local data). Resolves to whether it persisted.
  Future<bool> replaceAll(List<T> items) {
    _setCache(List<T>.of(items));
    return _persist();
  }

  /// Removes the stored value and forgets the cache, so the next read starts
  /// from scratch (and seeds again when the store has a seed).
  Future<void> clear() {
    _clears++;
    _generation++;
    _cache = null;
    _loading = null;
    _dirty = false;
    final next = _persistTail.then((_) async {
      try {
        await _storage.deleteData(key);
      } catch (e) {
        _log('clearing failed: $e');
      }
      return true;
    });
    _persistTail = next;
    return next;
  }

  /// Saves the contents again when an earlier save failed (or is still
  /// queued). Resolves to whether the current contents are on disk.
  Future<bool> persistPending() =>
      _dirty ? _persist() : Future<bool>.value(true);

  /// Completes once every persist queued so far has finished.
  Future<void> flush() => _persistTail;

  /// Drops the in-memory cache only; the next read reloads from storage
  /// (tests use it to simulate an app restart).
  void resetCache() {
    _generation++;
    _cache = null;
    _loading = null;
  }

  void _normalize(List<T> items) {
    final compare = _compare;
    if (compare != null) items.sort(compare);
    final max = maxEntries;
    if (max != null && items.length > max) items.removeRange(max, items.length);
  }

  void _setCache(List<T> items) {
    _normalize(items);
    _generation++;
    _loading = null;
    _cache = items;
  }

  Future<List<T>> _ensureLoaded() {
    final inFlight = _loading;
    if (inFlight != null) return inFlight;
    late final Future<List<T>> started;
    started = _load().whenComplete(() {
      if (identical(_loading, started)) _loading = null;
    });
    return _loading = started;
  }

  Future<List<T>> _load() async {
    // Queued storage work first: a persist still writing, or the delete
    // queued by [clear], must land before the stored value is read.
    await _persistTail;
    final generation = _generation;
    final String? raw;
    try {
      raw = await _storage.getData(key);
    } catch (e) {
      throw BlobReadException(key, e);
    }
    FreezeWatch.mark(
        'load $key ${raw == null ? 'empty' : '${raw.length} chars'}');
    final items = <T>[];
    var seeded = false;
    if (raw == null) {
      final seed = _seed;
      if (seed != null) {
        items.addAll(await seed());
        seeded = true;
      }
    } else {
      Object? decoded;
      try {
        decoded = await decodeJson(raw);
      } catch (e) {
        await _backup(raw);
        throw BlobReadException(key, e);
      }
      if (decoded is! List) {
        await _backup(raw);
        throw BlobReadException(key, 'stored value is not a list');
      }
      var skipped = 0;
      var seen = 0;
      for (final entry in decoded) {
        // The UI isolate runs on Android's main thread: let it draw and
        // answer touches between slices of a big list.
        if (++seen % _decodeSlice == 0) {
          await Future<void>.delayed(Duration.zero);
        }
        T? item;
        try {
          item = _decode(entry);
        } catch (_) {
          item = null;
        }
        if (item == null) {
          skipped++;
        } else {
          items.add(item);
        }
      }
      if (skipped > 0) {
        _log('skipped $skipped malformed record(s)');
        await _backup(raw);
      }
    }
    _normalize(items);
    if (generation != _generation) {
      // Written while loading: the newer in-memory value wins.
      return _cache ?? items;
    }
    _cache = items;
    if (seeded) unawaited(_persist());
    return items;
  }

  /// Copies the original blob to a timestamped file before anything can
  /// overwrite it. The same content is not copied twice, and only the last
  /// [backupsKept] files per key are kept.
  Future<void> _backup(String raw) async {
    try {
      final dir = await backupDirectory();
      final prefix = backupPrefix;
      final existing = <File>[
        await for (final entity in dir.list())
          if (entity is File && _isBackup(entity, prefix)) entity,
      ]..sort((a, b) => _fileName(a).compareTo(_fileName(b)));
      if (existing.isNotEmpty && await existing.last.readAsString() == raw) {
        return; // This corruption is already kept.
      }
      final file = File(
        '${dir.path}${Platform.pathSeparator}'
        '$prefix${DateTime.now().millisecondsSinceEpoch}.json',
      );
      await file.writeAsString(raw, flush: true);
      _log('original kept in ${file.path}');
      existing.add(file);
      while (existing.length > backupsKept) {
        await existing.removeAt(0).delete();
      }
    } catch (e) {
      _log('backup failed: $e');
    }
  }

  static String _fileName(File f) => f.uri.pathSegments.last;

  static final RegExp _stamp = RegExp(r'^\d+\.json$');

  static bool _isBackup(File f, String prefix) {
    final name = _fileName(f);
    // `corrupt_<key>_<ms>.json` exactly, so key "a" never matches "a_b".
    return name.startsWith(prefix) &&
        _stamp.hasMatch(name.substring(prefix.length));
  }

  Future<bool> _persist() {
    _dirty = true;
    final clears = _clears;
    final next = _persistTail.then((_) async {
      // Queued before a clear: a persist queued after it saves newer state.
      if (clears != _clears) return true;
      if (!_dirty) return true; // An earlier run already wrote this state.
      final snapshot = _cache;
      if (snapshot == null) return true; // Cleared meanwhile.
      _dirty = false;
      try {
        final encoded = await encodeJsonList(snapshot, _encode);
        if (await _storage.saveData(key, encoded)) return true;
        _log('persist was refused');
      } catch (e) {
        _log('persist failed: $e');
      }
      _dirty = true; // Retried by the next write.
      return false;
    });
    _persistTail = next;
    return next;
  }

  void _log(String message) {
    if (kDebugMode) debugPrint('JsonBlobStore($key): $message');
  }
}

/// Ids of deleted records (sync tombstones) for one collection.
class TombstoneStore {
  TombstoneStore(String key)
      : _store = JsonBlobStore<String>(
          key: key,
          decode: (raw) => raw?.toString(),
          encode: (id) => id,
        );

  final JsonBlobStore<String> _store;

  Future<List<String>> readAll() => _store.readAll();

  /// Records [ids]; resolves to false only when persisting failed.
  Future<bool> addAll(Iterable<String> ids) {
    final fresh = ids.toSet();
    if (fresh.isEmpty) return Future<bool>.value(true);
    return _store.mutate((current) {
      final known = current.toSet();
      final added = fresh.where((id) => !known.contains(id)).toList();
      if (added.isEmpty) return false;
      current.addAll(added);
      return true;
    });
  }

  Future<void> clear() => _store.clear();

  Future<void> flush() => _store.flush();

  /// Drops the in-memory cache; the next read reloads from storage.
  void resetCache() => _store.resetCache();
}

/// A synced collection: the records ([JsonBlobStore]) plus their
/// tombstones ([TombstoneStore]), with the operations every blob repository
/// shares. Repositories keep one static instance (they are instantiated in
/// many places) and expose domain-named wrappers.
class BlobCollection<T> {
  BlobCollection({
    required String key,
    required String deletedKey,
    required T Function(Map<String, dynamic> map) fromMap,
    required Map<String, dynamic> Function(T item) toMap,
    required this.idOf,
    required this.versionOf,
    int Function(T a, T b)? compare,
    int? maxEntries,
    Future<List<T>> Function(Set<String> deletedIds)? seed,
    this.appendOnly = false,
  }) : tombstones = TombstoneStore(deletedKey) {
    store = JsonBlobStore.records<T>(
      key: key,
      fromMap: fromMap,
      toMap: toMap,
      compare: compare,
      maxEntries: maxEntries,
      seed: seed == null
          ? null
          : () async => seed((await tombstones.readAll()).toSet()),
    );
  }

  late final JsonBlobStore<T> store;
  final TombstoneStore tombstones;
  final String Function(T item) idOf;
  final DateTime Function(T item) versionOf;

  /// Immutable ledger: a known id is never replaced by a sync import.
  final bool appendOnly;

  Future<List<T>> getAll() => store.readAll();

  Future<T?> getById(String id) async {
    for (final item in await store.readAll()) {
      if (idOf(item) == id) return item;
    }
    return null;
  }

  /// Adds [item], or replaces the record with the same id.
  Future<bool> save(T item) {
    final id = idOf(item);
    return store.mutate((items) {
      final index = items.indexWhere((e) => idOf(e) == id);
      if (index == -1) {
        items.add(item);
      } else {
        items[index] = item;
      }
      return true;
    });
  }

  /// Replaces the record with the same id. False when there is none (or
  /// persisting failed).
  Future<bool> update(T item) async {
    final id = idOf(item);
    var found = false;
    final saved = await store.mutate((items) {
      final index = items.indexWhere((e) => idOf(e) == id);
      if (index == -1) return false;
      items[index] = item;
      found = true;
      return true;
    });
    return found && saved;
  }

  /// Removes the record and records its tombstone so the deletion reaches
  /// other devices. True when nothing failed (deleting an unknown id is a
  /// no-op).
  Future<bool> delete(String id) async {
    var removed = false;
    final saved = await store.mutate((items) {
      final before = items.length;
      items.removeWhere((e) => idOf(e) == id);
      removed = items.length < before;
      return removed;
    });
    if (!removed) return saved;
    final tombstoned = await tombstones.addAll([id]);
    return saved && tombstoned;
  }

  Future<List<String>> getDeletedIds() => tombstones.readAll();

  /// Applies tombstones from another device. Returns whether any local
  /// record was removed; throws when the change could not be saved.
  Future<bool> applyDeletedIds(List<String> ids) async {
    if (ids.isEmpty) return false;
    final dead = ids.toSet();
    var removed = false;
    final saved = await store.mutate((items) {
      final before = items.length;
      items.removeWhere((e) => dead.contains(idOf(e)));
      removed = items.length < before;
      return removed;
    });
    final recorded = await tombstones.addAll(dead);
    if (!saved || !recorded) {
      throw StateError('Failed to save deletions in ${store.key}.');
    }
    return removed;
  }

  /// Sync import: upserts [incoming] by id (newest [versionOf] wins, append-
  /// only ledgers never replace), never resurrecting tombstoned ids. Atomic
  /// against local edits. Returns the ids inserted or replaced; throws
  /// [SyncSaveException] (carrying those ids) when the merged list could not
  /// be saved, so callers keep their cursor.
  Future<List<String>> upsertFromSync(List<T> incoming) async {
    if (incoming.isEmpty) return const <String>[];
    final dead = (await tombstones.readAll()).toSet();
    var applied = const <String>[];
    final saved = await store.mutate((items) {
      final outcome = SyncMerge.newerWins<T>(
        existing: items,
        incoming: incoming,
        idOf: idOf,
        versionOf: versionOf,
        deletedIds: dead,
        appendOnly: appendOnly,
      );
      if (!outcome.changed) return false;
      items
        ..clear()
        ..addAll(outcome.merged);
      applied = outcome.applied.map(idOf).toList();
      return true;
    });
    if (!saved) throw SyncSaveException(store.key, applied);
    return applied;
  }

  Future<bool> replaceAll(List<T> items) => store.replaceAll(items);

  /// Forgets every record. Tombstones are kept: ids are unique, and keeping
  /// them stops peers from resurrecting deleted records.
  Future<void> clearRecords() => store.clear();

  /// Drops the in-memory caches; the next read reloads from storage.
  void resetCache() {
    store.resetCache();
    tombstones.resetCache();
  }
}
