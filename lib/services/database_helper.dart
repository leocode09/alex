import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'data_slot.dart';

/// Collections with more entries than this are encoded off the UI thread.
const int _encodeComputeThreshold = 300;

/// Raw JSON strings longer than this are encoded/decoded off the UI thread.
const int _jsonComputeCharThreshold = 100000;

/// Encodes [value] to JSON, offloading to a background isolate via [compute]
/// when the payload is large. [value] must be JSON-safe (maps/lists/strings/
/// nums/bools/null) so it can cross the isolate boundary.
Future<String> encodeJson(Object? value) async {
  final bool isLarge =
      (value is List && value.length > _encodeComputeThreshold) ||
          (value is String && value.length > _jsonComputeCharThreshold);
  if (isLarge) {
    return compute(jsonEncode, value);
  }
  return jsonEncode(value);
}

/// Encodes [items] as a JSON list of `toJson(item)`. A large list is sent to
/// a background isolate as it is and both the per-item `toJson` and the
/// encode run there, so the UI isolate pays only for copying the objects
/// (about 0.7 ms for 4000 movements on a desktop, against about 5 ms for
/// building the maps first and copying those). [toJson] must be sendable: a
/// closure that captures nothing but sendable values. If the list cannot be
/// sent, it is encoded here instead.
Future<String> encodeJsonList<T>(
  List<T> items,
  Object? Function(T item) toJson,
) async {
  if (items.length > _encodeComputeThreshold) {
    try {
      return await compute(_listEncoder<T>(toJson), items);
    } catch (e) {
      // Unsendable list or a record that cannot be encoded: the encode
      // below reports a real data error.
      if (kDebugMode) debugPrint('encodeJsonList: encoding here ($e)');
    }
  }
  return jsonEncode([for (final item in items) toJson(item)]);
}

// Static so the closure captures only [toJson] (it is sent to an isolate).
String Function(List<T> items) _listEncoder<T>(
  Object? Function(T item) toJson,
) =>
    (items) => jsonEncode([for (final item in items) toJson(item)]);

/// Decodes [raw] JSON, offloading to a background isolate via [compute] when
/// the string is large.
Future<dynamic> decodeJson(String raw) async {
  if (raw.length > _jsonComputeCharThreshold) {
    return compute(jsonDecode, raw);
  }
  return jsonDecode(raw);
}

/// String values (the blob repositories' storage), one file per key.
///
/// Each key is a file in `<app support>/store/` written atomically (a
/// temporary file renamed over the old one). They used to live in
/// SharedPreferences, which on Android is one XML file holding every value:
/// each save rewrote all of it, several MB for a busy shop (the movement
/// log, products, customers, the cloud sync bookkeeping...), several times
/// per sale, and every value also crossed the platform channel. A value
/// still in SharedPreferences (written by an older version) is read from
/// there once, moved to its file and removed from SharedPreferences.
///
/// Operations on one key run one at a time in call order, so a read always
/// sees the last save before it. Web, and tests unless they set
/// [debugDirectory], keep using SharedPreferences.
///
/// There is deliberately no "clear everything": SharedPreferences also
/// holds the install id, account, PIN and sync state. Wiping local business
/// data goes through `LocalDataWiper`.
class StorageHelper {
  static final StorageHelper _instance = StorageHelper._internal();

  factory StorageHelper() {
    return _instance;
  }

  StorageHelper._internal();

  /// The package caches the instance itself (and tests that reset
  /// SharedPreferences get the new one).
  Future<SharedPreferences> get prefs => SharedPreferences.getInstance();

  /// Tests: when set and it returns true for a key, [saveData] refuses the
  /// write (as SharedPreferences does when storage is full).
  @visibleForTesting
  static bool Function(String key)? debugRefuseSave;

  /// Tests: store files in this folder. Without it, tests (and web) use
  /// SharedPreferences only.
  @visibleForTesting
  static Directory? debugDirectory;

  /// Tests: forget the folder and the queues (after changing
  /// [debugDirectory]).
  @visibleForTesting
  static void debugReset() {
    _folder = null;
    _tails.clear();
  }

  static Future<Directory?>? _folder;
  static final Map<String, Future<void>> _tails = {};

  static bool get _filesSupported {
    if (kIsWeb) return false;
    if (debugDirectory != null) return true;
    // `flutter test` sets FLUTTER_TEST: tests reset SharedPreferences
    // between cases and expect every store to start empty.
    return !Platform.environment.containsKey('FLUTTER_TEST');
  }

  /// The store folder, or null when values stay in SharedPreferences (web,
  /// tests, or no usable app folder).
  static Future<Directory?> _directory() => _folder ??= () async {
        if (!_filesSupported) return null;
        try {
          final base = debugDirectory ?? await getApplicationSupportDirectory();
          final dir = Directory([base.path, ...DataSlot.storeFolder]
              .join(Platform.pathSeparator));
          await dir.create(recursive: true);
          return dir;
        } catch (e) {
          if (kDebugMode) debugPrint('StorageHelper: using prefs ($e)');
          return null;
        }
      }();

  /// The active data slot changed (DataSlot.select): find the folder
  /// again. Call [drain] first so no queued operation lands in the wrong
  /// slot.
  static void resetFolder() {
    _folder = null;
  }

  /// Completes once every operation queued so far has finished.
  static Future<void> drain() async {
    while (_tails.isNotEmpty) {
      await Future.wait(List<Future<void>>.of(_tails.values));
    }
  }

  /// The SharedPreferences key of [key]: blobs kept in preferences (web,
  /// tests) are named per data slot; values an older version left there
  /// belong to the home slot.
  static String _prefsKey(String key) => DataSlot.key(key);

  static File _file(Directory dir, String key) => File(
      '${dir.path}${Platform.pathSeparator}${Uri.encodeComponent(key)}.json');

  /// Runs [task] after every earlier operation on [key].
  static Future<T> _serial<T>(String key, Future<T> Function() task) {
    final previous = _tails[key] ?? Future<void>.value();
    final result = previous.then((_) => task());
    final tail = result.then<void>((_) {}, onError: (_) {});
    _tails[key] = tail;
    tail.then((_) {
      if (identical(_tails[key], tail)) _tails.remove(key);
    });
    return result;
  }

  static Future<void> _writeFile(File file, String data) async {
    final tmp = File('${file.path}.tmp');
    await tmp.writeAsString(data, flush: true);
    await tmp.rename(file.path);
  }

  // Every operation on a key is queued the moment it is called (before any
  // await), so the queue order is the call order.

  // Save data as JSON string
  Future<bool> saveData(String key, String jsonData) async {
    if (debugRefuseSave?.call(key) ?? false) return false;
    if (!_filesSupported) {
      return (await prefs).setString(_prefsKey(key), jsonData);
    }
    return _serial(key, () async {
      final dir = await _directory();
      final storage = await prefs;
      if (dir == null) return storage.setString(_prefsKey(key), jsonData);
      try {
        await _writeFile(_file(dir, key), jsonData);
      } catch (e) {
        if (kDebugMode) debugPrint('StorageHelper: saving $key failed: $e');
        return false;
      }
      // The file is now the newer copy: drop an older version's value.
      if (DataSlot.isHome && storage.containsKey(key)) {
        await storage.remove(key);
      }
      return true;
    });
  }

  // Get data as JSON string
  Future<String?> getData(String key) async {
    if (!_filesSupported) return (await prefs).getString(_prefsKey(key));
    return _serial(key, () async {
      final dir = await _directory();
      final storage = await prefs;
      if (dir == null) return storage.getString(_prefsKey(key));
      final file = _file(dir, key);
      if (await file.exists()) return file.readAsString();
      if (!DataSlot.isHome) return null;
      final legacy = storage.getString(key);
      if (legacy != null) {
        // Saved by an older version: move it to its file. Should that
        // fail, it stays in SharedPreferences and the next read retries.
        try {
          await _writeFile(file, legacy);
          await storage.remove(key);
        } catch (e) {
          if (kDebugMode) debugPrint('StorageHelper: moving $key failed: $e');
        }
      }
      return legacy;
    });
  }

  // Delete data
  Future<bool> deleteData(String key) async {
    if (!_filesSupported) return (await prefs).remove(_prefsKey(key));
    return _serial(key, () async {
      final dir = await _directory();
      final storage = await prefs;
      if (dir == null) return storage.remove(_prefsKey(key));
      final file = _file(dir, key);
      if (await file.exists()) await file.delete();
      if (DataSlot.isHome && storage.containsKey(key)) {
        await storage.remove(key);
      }
      return true;
    });
  }

  // Check if key exists
  Future<bool> hasData(String key) async {
    if (!_filesSupported) return (await prefs).containsKey(_prefsKey(key));
    return _serial(key, () async {
      final dir = await _directory();
      final storage = await prefs;
      if (dir == null) return storage.containsKey(_prefsKey(key));
      return await _file(dir, key).exists() ||
          (DataSlot.isHome && storage.containsKey(key));
    });
  }
}
