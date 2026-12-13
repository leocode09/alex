import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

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

/// String values in SharedPreferences (the blob repositories' storage).
///
/// There is deliberately no "clear everything": SharedPreferences also
/// holds the install id, account, PIN and sync state. Wiping local business
/// data goes through `LocalDataWiper`.
class StorageHelper {
  static final StorageHelper _instance = StorageHelper._internal();
  static SharedPreferences? _prefs;

  factory StorageHelper() {
    return _instance;
  }

  StorageHelper._internal();

  Future<SharedPreferences> get prefs async {
    if (_prefs != null) return _prefs!;
    _prefs = await SharedPreferences.getInstance();
    return _prefs!;
  }

  /// Tests: when set and it returns true for a key, [saveData] refuses the
  /// write (as SharedPreferences does when storage is full).
  @visibleForTesting
  static bool Function(String key)? debugRefuseSave;

  // Save data as JSON string
  Future<bool> saveData(String key, String jsonData) async {
    if (debugRefuseSave?.call(key) ?? false) return false;
    final storage = await prefs;
    return await storage.setString(key, jsonData);
  }

  // Get data as JSON string
  Future<String?> getData(String key) async {
    final storage = await prefs;
    return storage.getString(key);
  }

  // Delete data
  Future<bool> deleteData(String key) async {
    final storage = await prefs;
    return await storage.remove(key);
  }

  // Check if key exists
  Future<bool> hasData(String key) async {
    final storage = await prefs;
    return storage.containsKey(key);
  }
}
