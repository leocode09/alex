import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../data_slot.dart';
import '../database_helper.dart';

/// Single SQLite database used for the high-volume, unbounded sales ledger.
///
/// Why only sales live here: bounded collections (products, customers,
/// categories, ...) stay on the SharedPreferences-backed blob repositories.
/// Sales are the one collection that keeps growing as the shop trades, so
/// they get per-row storage plus a retention policy that evicts old,
/// backed-up rows. `SaleRepository` keeps the decoded ledger in memory, so
/// the table is read in full once per process and otherwise only written.
///
/// The schema keeps the full `Sale.toMap()` JSON in a `data` column for
/// model fidelity, plus a few columns used by the sync / retention
/// bookkeeping (`updated_at`, `amount_due`, `backed_up`).
class AppDatabase {
  AppDatabase._internal();

  static final AppDatabase instance = AppDatabase._internal();

  static const String dbFileName = 'alex_pos.db';

  /// v2: `sale_items` is no longer written or indexed (nothing read it).
  /// The empty table itself is kept so an older app version installed over
  /// this one (which still writes it) keeps working.
  static const int _schemaVersion = 2;

  // Tables.
  static const String tableSales = 'sales';
  static const String tableSaleItems = 'sale_items';
  static const String tableDeletedSaleIds = 'deleted_sale_ids';
  static const String tableMeta = 'app_meta';

  // Meta keys.
  static const String metaSalesMigrated = 'sales_migrated_v1';
  static const String metaRetentionFromMs = 'sales_retention_from_ms';

  /// SharedPreferences keys of the pre-SQLite ledger. Older app versions
  /// also kept writing them after the SQLite migration (when a SQLite write
  /// failed) and never removed them.
  static const String legacySalesKey = 'sales';
  static const String legacyDeletedSaleIdsKey = 'deleted_sale_ids';

  /// SharedPreferences keys `SaleRepository` writes only while SQLite cannot
  /// be opened. Everything in them is merged at the next successful open.
  static const String fallbackSalesKey = 'sales_fallback';
  static const String fallbackDeletedSaleIdsKey = 'deleted_sale_ids_fallback';

  Database? _db;
  Completer<Database>? _opening;
  String? _pathOverride;
  Directory? _archiveDirOverride;

  Future<Database> get database async {
    final existing = _db;
    if (existing != null) return existing;

    final inFlight = _opening;
    if (inFlight != null) return inFlight.future;

    final completer = Completer<Database>();
    // A failed open is reported to every caller awaiting it; with none
    // waiting it must not surface as an uncaught error.
    completer.future.ignore();
    _opening = completer;
    try {
      final db = await _open();
      await _migrateLegacyLedger(db);
      _db = db;
      completer.complete(db);
      return db;
    } catch (e, st) {
      _opening = null;
      completer.completeError(e, st);
      rethrow;
    }
  }

  /// Tests: closes the current database and opens [path] next (for example
  /// `inMemoryDatabasePath`) and archives legacy blobs into [archiveDir].
  @visibleForTesting
  Future<void> debugReset({String? path, Directory? archiveDir}) async {
    final db = _db;
    _db = null;
    _opening = null;
    _pathOverride = path;
    _archiveDirOverride = archiveDir;
    if (db != null && db.isOpen) await db.close();
  }

  /// Closes the database because the data slot is changing; the next use
  /// opens the active slot's file. Waits for an open in progress.
  Future<void> close() async {
    final opening = _opening;
    if (_db == null && opening != null) {
      try {
        await opening.future;
      } catch (_) {}
    }
    final db = _db;
    _db = null;
    _opening = null;
    if (db != null && db.isOpen) await db.close();
  }

  Future<Database> _open() async {
    final factory = _resolveFactory();
    final override = _pathOverride;
    // Each data slot (one per shop on an owner's phone) has its own file.
    final path = override == null
        ? _join(await factory.getDatabasesPath(),
            DataSlot.databaseFileName(dbFileName))
        : override == inMemoryDatabasePath
            ? override
            : DataSlot.databaseFileName(override);
    return factory.openDatabase(
      path,
      options: OpenDatabaseOptions(
        version: _schemaVersion,
        // A fresh in-memory database per test open.
        singleInstance: override == null,
        onConfigure: (db) async {
          await db.execute('PRAGMA foreign_keys = ON');
        },
        onCreate: (db, version) => _createSchema(db),
        onUpgrade: (db, oldVersion, newVersion) async {
          if (oldVersion < 2) await _retireSaleItems(db);
        },
      ),
    );
  }

  DatabaseFactory _resolveFactory() {
    // Android/iOS ship the native sqflite plugin. Desktop (and tests) use the
    // FFI implementation. Web is not a runtime target for this POS app.
    if (!kIsWeb &&
        (Platform.isWindows || Platform.isLinux || Platform.isMacOS)) {
      sqfliteFfiInit();
      return databaseFactoryFfi;
    }
    return databaseFactory;
  }

  String _join(String base, String file) {
    if (base.endsWith('/') || base.endsWith('\\')) {
      return '$base$file';
    }
    final sep = base.contains('\\') ? '\\' : '/';
    return '$base$sep$file';
  }

  Future<void> _createSchema(Database db) async {
    await db.execute('''
      CREATE TABLE $tableSales (
        id TEXT PRIMARY KEY,
        created_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL,
        customer_id TEXT,
        payment_method TEXT,
        employee_id TEXT,
        total REAL NOT NULL DEFAULT 0,
        amount_paid REAL NOT NULL DEFAULT 0,
        amount_due REAL NOT NULL DEFAULT 0,
        backed_up INTEGER NOT NULL DEFAULT 0,
        data TEXT NOT NULL
      )
    ''');
    await db.execute(
      'CREATE INDEX idx_sales_created_at ON $tableSales(created_at)',
    );
    await db.execute(
      'CREATE INDEX idx_sales_customer ON $tableSales(customer_id)',
    );
    await db.execute(
      'CREATE INDEX idx_sales_due ON $tableSales(amount_due)',
    );

    // Unused since v2; created only so an older app version installed over
    // this one can still write it (see [_schemaVersion]).
    await db.execute('''
      CREATE TABLE $tableSaleItems (
        sale_id TEXT NOT NULL,
        product_id TEXT,
        product_name TEXT,
        quantity INTEGER NOT NULL DEFAULT 0,
        base_units INTEGER NOT NULL DEFAULT 0,
        subtotal REAL NOT NULL DEFAULT 0,
        cost_price REAL,
        created_at INTEGER NOT NULL
      )
    ''');

    await db.execute('''
      CREATE TABLE $tableDeletedSaleIds (
        id TEXT PRIMARY KEY
      )
    ''');

    await db.execute('''
      CREATE TABLE $tableMeta (
        key TEXT PRIMARY KEY,
        value TEXT
      )
    ''');
  }

  /// v1 → v2: empties `sale_items` and drops its indexes.
  Future<void> _retireSaleItems(Database db) async {
    await db.execute('DROP INDEX IF EXISTS idx_items_sale');
    await db.execute('DROP INDEX IF EXISTS idx_items_product');
    await db.execute('DROP INDEX IF EXISTS idx_items_created');
    await db.execute('DELETE FROM $tableSaleItems');
  }

  // ======================= LEGACY LEDGER =======================

  /// Merges the SharedPreferences sale blobs into SQLite, then takes them
  /// out of SharedPreferences (on Android every prefs commit rewrites the
  /// whole file, so a multi-MB blob slows every other save).
  ///
  /// Runs at every open but only does work while a blob exists. Every
  /// readable record is merged in one transaction, newest `updatedAt` wins:
  ///  - a row SQLite holds is replaced (and queued for upload) only when the
  ///    blob version is newer, e.g. a repayment recorded while SQLite could
  ///    not open;
  ///  - a row SQLite lacks is inserted, unless it is tombstoned or was
  ///    created before the retention watermark (evicted on purpose).
  /// The fallback blobs are merged in full. The legacy blob too on the first
  /// migration; once migrated, a legacy row SQLite lacks is inserted only
  /// when it is newer than every legacy row SQLite still holds (older app
  /// versions wrote it after a failed SQLite write). Older missing rows were
  /// deleted, evicted, or belonged to another shop: older versions cleared
  /// another shop's sales from SQLite only, leaving them in the blob.
  /// The migrated flag is written in the same transaction. Then the blobs
  /// are archived to files in the app documents folder (kept for manual
  /// recovery) and removed from prefs; when that fails, or a blob cannot be
  /// parsed, the blobs stay and this retries at the next open.
  /// Never throws.
  Future<void> _migrateLegacyLedger(Database db) async {
    try {
      final storage = StorageHelper();
      const keys = [
        legacySalesKey,
        legacyDeletedSaleIdsKey,
        fallbackSalesKey,
        fallbackDeletedSaleIdsKey,
      ];
      var any = false;
      for (final key in keys) {
        if (await storage.hasData(key)) any = true;
      }
      if (!any) return;
      await _mergeBlobs(db, storage);
      await _archiveBlobs(storage, keys);
    } catch (e) {
      if (kDebugMode) debugPrint('AppDatabase: legacy ledger migration: $e');
    }
  }

  Future<void> _mergeBlobs(Database db, StorageHelper storage) async {
    final legacySales = await _decodeBlob(storage, legacySalesKey);
    final fallbackSales = await _decodeBlob(storage, fallbackSalesKey);
    final deleted = <String>{
      for (final key in [legacyDeletedSaleIdsKey, fallbackDeletedSaleIdsKey])
        ...(await _decodeBlob(storage, key)).map((id) => id.toString()),
    };

    await db.transaction((txn) async {
      final migrated = await _readMeta(txn, metaSalesMigrated) == '1';
      final watermarkRaw = await _readMeta(txn, metaRetentionFromMs);
      final watermarkMs =
          watermarkRaw == null ? null : int.tryParse(watermarkRaw);
      final deadRows = await txn.query(tableDeletedSaleIds, columns: ['id']);
      final dead = {
        ...deleted,
        for (final r in deadRows) r['id'] as String,
      };
      final heldRows =
          await txn.query(tableSales, columns: ['id', 'updated_at']);
      final held = <String, int>{
        for (final r in heldRows)
          r['id'] as String: (r['updated_at'] as int?) ?? 0,
      };

      var skipped = 0;
      List<Map<String, Object?>> rowsOf(List<dynamic> blob) {
        final rows = <Map<String, Object?>>[];
        for (final raw in blob) {
          try {
            rows.add(saleRow(Map<String, dynamic>.from(raw as Map),
                backedUp: false));
          } catch (_) {
            skipped++;
          }
        }
        return rows;
      }

      final batch = txn.batch();
      for (final id in deleted) {
        batch.insert(
          tableDeletedSaleIds,
          {'id': id},
          conflictAlgorithm: ConflictAlgorithm.ignore,
        );
      }

      void merge(List<Map<String, Object?>> rows, {int? insertAfterMs}) {
        for (final row in rows) {
          final id = row['id'] as String;
          if (dead.contains(id)) continue;
          final createdMs = row['created_at'] as int;
          final updatedMs = row['updated_at'] as int;
          final known = held[id];
          if (known == null) {
            if (watermarkMs != null && createdMs < watermarkMs) continue;
            if (insertAfterMs != null && createdMs <= insertAfterMs) continue;
          } else if (updatedMs <= known) {
            continue;
          }
          batch.insert(
            tableSales,
            row,
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
          held[id] = updatedMs;
        }
      }

      final legacyRows = rowsOf(legacySales);
      int? legacyFloor;
      if (migrated && legacyRows.isNotEmpty) {
        // Newest legacy row SQLite still holds; none held => insert nothing.
        legacyFloor = 1 << 62;
        var newestHeld = -1;
        for (final row in legacyRows) {
          final created = row['created_at'] as int;
          if (held.containsKey(row['id']) && created > newestHeld) {
            newestHeld = created;
          }
        }
        if (newestHeld >= 0) legacyFloor = newestHeld;
      }
      merge(legacyRows, insertAfterMs: legacyFloor);
      merge(rowsOf(fallbackSales));

      batch.insert(
        tableMeta,
        {'key': metaSalesMigrated, 'value': '1'},
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
      await batch.commit(noResult: true);
      if (skipped > 0 && kDebugMode) {
        debugPrint('AppDatabase: skipped $skipped unreadable legacy sale(s).');
      }
    });
  }

  /// The list stored under [key] ([] when absent). Throws when the stored
  /// value is not a JSON list, so nothing is marked migrated or removed.
  Future<List<dynamic>> _decodeBlob(StorageHelper storage, String key) async {
    final raw = await storage.getData(key);
    if (raw == null || raw.isEmpty) return const [];
    final decoded = await decodeJson(raw);
    if (decoded is! List) throw FormatException('$key is not a list');
    return decoded;
  }

  Future<void> _archiveBlobs(StorageHelper storage, List<String> keys) async {
    final dir = _archiveDirOverride ?? await getApplicationDocumentsDirectory();
    for (final key in keys) {
      final raw = await storage.getData(key);
      if (raw == null) continue;
      final file = File(_join(dir.path, 'legacy_${key}_backup.json'));
      await file.writeAsString(raw, flush: true);
      await storage.deleteData(key);
    }
  }

  // ======================= ROWS =======================

  /// Table row for a sale given its `toMap()` form. Shared by the legacy
  /// migration and the repository so column extraction stays identical.
  static Map<String, Object?> saleRow(
    Map<String, dynamic> map, {
    required bool backedUp,
  }) {
    final id = map['id']?.toString();
    if (id == null || id.isEmpty) {
      throw const FormatException('sale without id');
    }
    final total = (map['total'] as num?)?.toDouble() ?? 0.0;
    final amountPaid = (map['amountPaid'] as num?)?.toDouble() ?? total;
    final due = (total - amountPaid) > 0 ? (total - amountPaid) : 0.0;
    final createdAtMs = _parseMs(map['createdAt']);
    final updatedAtMs =
        map['updatedAt'] != null ? _parseMs(map['updatedAt']) : createdAtMs;
    return {
      'id': id,
      'created_at': createdAtMs,
      'updated_at': updatedAtMs,
      'customer_id': map['customerId'],
      'payment_method': map['paymentMethod'],
      'employee_id': map['employeeId'],
      'total': total,
      'amount_paid': amountPaid,
      'amount_due': due,
      'backed_up': backedUp ? 1 : 0,
      'data': jsonEncode(map),
    };
  }

  /// Upserts a sale (given its `toMap()` form) into [batch].
  void writeSaleMapToBatch(
    Batch batch,
    Map<String, dynamic> map, {
    required bool backedUp,
  }) {
    batch.insert(
      tableSales,
      saleRow(map, backedUp: backedUp),
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  static int _parseMs(dynamic isoOrMs) {
    if (isoOrMs is int) return isoOrMs;
    if (isoOrMs is num) return isoOrMs.toInt();
    if (isoOrMs is String) {
      final parsed = DateTime.tryParse(isoOrMs);
      if (parsed != null) return parsed.millisecondsSinceEpoch;
    }
    return DateTime.now().millisecondsSinceEpoch;
  }

  // ======================= META =======================

  static Future<String?> _readMeta(DatabaseExecutor db, String key) async {
    final rows = await db.query(
      tableMeta,
      columns: ['value'],
      where: 'key = ?',
      whereArgs: [key],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return rows.first['value'] as String?;
  }

  Future<String?> getMeta(String key) async => _readMeta(await database, key);

  Future<void> setMeta(String key, String value) async {
    final db = await database;
    await db.insert(
      tableMeta,
      {'key': key, 'value': value},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }
}
