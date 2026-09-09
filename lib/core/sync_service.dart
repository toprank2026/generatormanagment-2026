import 'package:sqflite/sqflite.dart';
import 'package:generatormanagment/core/logger.dart';
import 'package:generatormanagment/data/db_helper.dart';
import 'package:generatormanagment/core/session_cache.dart';
import 'package:generatormanagment/data/repositories/sync_repository.dart';

/// Drains the local change-capture outbox (written by SQLite triggers) and
/// pushes the affected rows to the server mirror, then clears the drained
/// entries. The device DB is never modified by sync, so triggers don't recurse.
class SyncService {
  static final SyncService _instance = SyncService._internal();
  factory SyncService() => _instance;
  SyncService._internal();

  final DbHelper _db = DbHelper();
  final SyncRepository _repo = SyncRepository();

  static const int batchSize = 200;

  /// Number of distinct pending items (entity + row) awaiting upload.
  Future<int> pendingCount() async {
    final db = await _db.database;
    final r = await db.rawQuery(
      'SELECT COUNT(*) c FROM (SELECT DISTINCT entity, local_id FROM sync_outbox)',
    );
    return Sqflite.firstIntValue(r) ?? 0;
  }

  /// Pushes all currently-pending changes. Returns the number of records sent.
  /// Captures the current max seq first so concurrent writes during the push
  /// are not lost (only drained rows up to that seq are deleted afterwards).
  Future<int> push() async {
    final db = await _db.database;

    final maxSeqRow = await db.rawQuery('SELECT MAX(seq) m FROM sync_outbox');
    final int maxSeq = Sqflite.firstIntValue(maxSeqRow) ?? 0;
    if (maxSeq == 0) return 0;

    // Latest op per (entity, local_id) within the captured window.
    final pending = await db.rawQuery(
      '''
      SELECT entity, local_id,
             (SELECT op FROM sync_outbox o2
               WHERE o2.entity = o1.entity AND o2.local_id = o1.local_id
                 AND o2.seq <= ?
               ORDER BY o2.seq DESC LIMIT 1) AS op
      FROM sync_outbox o1
      WHERE o1.seq <= ?
      GROUP BY entity, local_id
      ''',
      [maxSeq, maxSeq],
    );

    final nowIso = DateTime.now().toUtc().toIso8601String();
    final List<Map<String, dynamic>> records = [];
    for (final row in pending) {
      final entity = row['entity'] as String;
      final localId = '${row['local_id']}';
      final op = row['op'] as String?;
      final pk = DbHelper.syncedTables[entity];
      if (pk == null) continue;

      Map<String, dynamic>? data;
      if (op != 'delete') {
        final found = await db.query(entity, where: '$pk = ?', whereArgs: [localId], limit: 1);
        if (found.isNotEmpty) data = found.first;
      }
      records.add({
        'entity': entity,
        'localId': localId,
        'deleted': data == null,
        'updatedAt': nowIso,
        if (data != null) 'data': data,
      });
    }

    if (records.isEmpty) {
      await db.delete('sync_outbox', where: 'seq <= ?', whereArgs: [maxSeq]);
      return 0;
    }

    // Push in batches; only clear the outbox after all batches succeed.
    for (var i = 0; i < records.length; i += batchSize) {
      final end = (i + batchSize < records.length) ? i + batchSize : records.length;
      await _repo.push(records.sublist(i, end));
    }
    await db.delete('sync_outbox', where: 'seq <= ?', whereArgs: [maxSeq]);
    Log.d('SyncService: pushed ${records.length} records');
    return records.length;
  }

  /// v42 (forward-compatible pull): the real column set of each local table,
  /// read once per process via `PRAGMA table_info`. The mirror is a WHOLE-ROW
  /// store, so a server row written by a NEWER app version carries columns this
  /// (older) install's schema does not have yet — and `insert` with an unknown
  /// column throws, which used to abort the ENTIRE pull transaction (every
  /// entity, every retry, silently: the documented v40 "old-APK pull freeze").
  /// Filtering the incoming map to the columns that actually exist degrades
  /// that to "the unknown column is ignored". When the schemas match — the
  /// normal case — the map is unchanged and behaviour is identical.
  final Map<String, Set<String>> _columnsCache = {};

  Future<Set<String>> _columnsOf(DatabaseExecutor db, String table) async {
    final cached = _columnsCache[table];
    if (cached != null) return cached;
    final info = await db.rawQuery('PRAGMA table_info($table)');
    final cols = info
        .map((r) => (r['name'] ?? '').toString())
        .where((c) => c.isNotEmpty)
        .toSet();
    // Never cache an empty result (a missing table would poison the cache).
    if (cols.isNotEmpty) _columnsCache[table] = cols;
    return cols;
  }

  /// Pulls this account's data from the server mirror and writes it into local
  /// SQLite (upsert by primary key; tombstones delete the local row). The writes
  /// fire the change-capture triggers, so any outbox rows they create are removed
  /// inside the same transaction — a pull must never turn into a re-push.
  /// Returns the number of records applied.
  ///
  /// v42: forward-compatible + per-record isolated. Unknown columns are dropped
  /// (see [_columnsOf]) and a record that still fails to write is SKIPPED rather
  /// than aborting the batch, so one malformed/incompatible mirror row can no
  /// longer freeze all synchronization for the whole account.
  Future<int> pull({String? since, String? receiptsMonth}) async {
    final records = await _repo.pull(since: since, receiptsMonth: receiptsMonth);
    return _applyRecords(records);
  }

  /// v45 — the FULL restore for a new / empty device: every entity and ALL
  /// receipts (no month scope), walked page by page so a large account never
  /// has to fit one response inside the client timeout. Each page is applied
  /// in its own transaction by the same code path as [pull]. Returns the total
  /// number of records applied.
  static const int fullPullPageSize = 500;
  Future<int> pullFull() async {
    int total = 0;
    String? cursor;
    int guard = 0;
    while (true) {
      final page = await _repo.pullPage(limit: fullPullPageSize, cursor: cursor);
      total += await _applyRecords(page.records);
      cursor = page.nextCursor;
      if (cursor == null) break;
      if (++guard > 10000) break; // never spin forever on a misbehaving server
    }
    // v45 review: defence in depth for the legacy price shapes above, and
    // the persisted completion flag — set ONLY here, after EVERY page landed.
    final db = await _db.database;
    await db.delete('monthly_prices',
        where: "id IS NULL OR id NOT LIKE '%|%|%'");
    await _markInitialSync(true);
    Log.d('SyncService: full pull applied $total records');
    return total;
  }

  /// v45 — true when the device holds NO business data at all (a fresh
  /// install, an interrupted first pull, or a cleared local DB): the signal
  /// that a full restore is needed even though the session is cached.
  Future<bool> isLocalEmpty() async {
    final db = await _db.database;
    for (final t in const ['subscribers', 'boards', 'receipts', 'expenses']) {
      final r = await db.rawQuery('SELECT 1 FROM $t LIMIT 1');
      if (r.isNotEmpty) return false;
    }
    return true;
  }

  /// v45 — the persisted "initial sync completed" flag, BEST-EFFORT: a
  /// preferences failure (no plugin in a plain Dart test, a storage hiccup)
  /// must never abort a wipe or a restore; at worst one extra resume runs.
  Future<void> _markInitialSync(bool done) async {
    try {
      await SessionCache().setInitialSyncDone(done);
    } catch (e) {
      Log.w('SyncService: initial-sync flag not persisted: $e');
    }
  }

  /// Applies pulled mirror records (shared by [pull] and [pullFull]).
  Future<int> _applyRecords(List<Map<String, dynamic>> records) async {
    if (records.isEmpty) return 0;

    final db = await _db.database;
    int applied = 0;
    int skipped = 0;
    await db.transaction((txn) async {
      final seqRow = await txn.rawQuery('SELECT MAX(seq) m FROM sync_outbox');
      final int seqBefore = Sqflite.firstIntValue(seqRow) ?? 0;

      for (final rec in records) {
        final entity = '${rec['entity']}';
        final pk = DbHelper.syncedTables[entity];
        if (pk == null) continue;
        final localId = '${rec['localId']}';
        final deleted = rec['deleted'] == true;

        try {
          if (deleted) {
            await txn.delete(entity, where: '$pk = ?', whereArgs: [localId]);
            applied++;
            continue;
          }
          final data = rec['data'];
          if (data is Map) {
            final cols = await _columnsOf(txn, entity);
            final row = <String, dynamic>{};
            data.forEach((k, v) {
              final key = '$k';
              // Empty cols = PRAGMA gave nothing back; fall back to the raw map
              // rather than writing an empty row.
              if (cols.isEmpty || cols.contains(key)) row[key] = v;
            });
            if (row.isEmpty) continue;
            // v45 review: a mirror record whose primary key is missing, empty
            // or different from its localId can only come from a never-
            // tombstoned LEGACY row (pre-v5 month-keyed monthly_prices land
            // with a NULL pk and multiply on every pull; v5 two-part ids
            // duplicate the current three-part row). Skip-and-count, exactly
            // like a record that fails to write.
            final Object? pkVal = row[pk];
            if (pkVal == null || '$pkVal'.isEmpty || '$pkVal' != localId) {
              skipped++;
              continue;
            }
            if (entity == 'monthly_prices' &&
                '|'.allMatches(localId).length < 2) {
              skipped++;
              continue;
            }
            await txn.insert(
              entity,
              row,
              conflictAlgorithm: ConflictAlgorithm.replace,
            );
            applied++;
          }
        } catch (e) {
          // Per-record isolation: never let one row abort the whole pull.
          skipped++;
          Log.d('SyncService: pull skipped $entity/$localId — $e');
        }
      }

      // Drop the outbox rows this pull just generated so it isn't re-pushed.
      await txn.delete('sync_outbox', where: 'seq > ?', whereArgs: [seqBefore]);
    });

    Log.d('SyncService: pulled $applied records'
        '${skipped > 0 ? ' ($skipped skipped)' : ''}');
    return applied;
  }

  /// v12 (item 4): wipe EVERY local table (business + users + accountants +
  /// settlements + outbox + …), not just the synced business ones. Used by
  /// logout so nothing of the previous account survives on the device.
  Future<void> wipeAllLocalData() async {
    await _db.wipeAllTables();
    await _markInitialSync(false); // v45: restore pending
    Log.d('SyncService: ALL local data wiped');
  }

  /// Wipes all local business data and clears the outbox (so the wipe is NOT
  /// pushed to the server — the server mirror is left intact and can be pulled
  /// back). Used by Settings → "delete local data".
  Future<void> deleteLocalData() async {
    final db = await _db.database;
    await db.transaction((txn) async {
      for (final table in DbHelper.syncedTables.keys) {
        await txn.delete(table);
      }
      await txn.delete('sync_outbox');
    });
    await _markInitialSync(false); // v45: restore pending
    Log.d('SyncService: local business data cleared');
  }
}
