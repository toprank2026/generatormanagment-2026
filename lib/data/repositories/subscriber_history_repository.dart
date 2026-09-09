import 'package:generatormanagment/data/db_helper.dart';
import 'package:uuid/uuid.dart';

/// v45 — the effective-dated subscriber history (`subscriber_history`):
/// one row per (subscriber, effective-from month) holding the amps in force
/// from that month onward and whether the subscriber is active from it.
///
/// Rule (shared with `DbHelper.effectiveAmps` / `activeAtMonth` and the
/// backend twin): the row IN FORCE for month M is the one with the greatest
/// `month <= M` (tie-break `updated_at`, `id`). With no rows the subscriber's
/// own `amps` / `status` apply — legacy data keeps its exact meaning.
///
/// This repository never rewrites an earlier month's row: a change at month M
/// writes a row FOR M, and — the first time only — a `'0000-00'` baseline row
/// carrying the previous value so every earlier month keeps it.
class SubscriberHistoryRepository {
  final DbHelper _dbHelper = DbHelper();

  /// Sentinel "since the beginning" month for the baseline row.
  static const String baselineMonth = '0000-00';

  static String _now() => DateTime.now().toUtc().toIso8601String();

  /// True when [subscriberId] has any history row at all.
  Future<bool> hasAny(String subscriberId) async {
    final db = await _dbHelper.database;
    final r = await db.rawQuery(
      'SELECT 1 FROM subscriber_history WHERE subscriber_id = ? LIMIT 1',
      [subscriberId],
    );
    return r.isNotEmpty;
  }

  /// The row in force for [month] (greatest `month <= month`), or null.
  Future<Map<String, Object?>?> inForce(String subscriberId, String month) async {
    final db = await _dbHelper.database;
    final r = await db.rawQuery(
      'SELECT * FROM subscriber_history '
      'WHERE subscriber_id = ? AND month <= ? '
      "ORDER BY month DESC, COALESCE(updated_at, '') DESC, id DESC LIMIT 1",
      [subscriberId, month],
    );
    return r.isEmpty ? null : r.first;
  }

  /// The amps in force for [month], or null when no history row covers it
  /// (meaning: use the subscriber's own `amps`).
  Future<double?> effectiveAmpsFor(String subscriberId, String month) async {
    final db = await _dbHelper.database;
    final r = await db.rawQuery(
      'SELECT amps FROM subscriber_history '
      'WHERE subscriber_id = ? AND amps IS NOT NULL AND month <= ? '
      "ORDER BY month DESC, COALESCE(updated_at, '') DESC, id DESC LIMIT 1",
      [subscriberId, month],
    );
    if (r.isEmpty) return null;
    return (r.first['amps'] as num?)?.toDouble();
  }

  /// True unless the row in force for [month] deactivates the subscriber.
  Future<bool> activeAt(String subscriberId, String month) async {
    final row = await inForce(subscriberId, month);
    if (row == null) return true;
    final a = row['active'];
    if (a == null) return true;
    return (a as num) != 0;
  }

  /// Per-subscriber amps in force for [month] (only subscribers that have a
  /// covering row) — for list rows, so a row's due matches its paid dot.
  Future<Map<String, double>> effectiveAmpsBySubscriber(String month) async {
    final db = await _dbHelper.database;
    final rows = await db.rawQuery(
      'SELECT h.subscriber_id AS sid, h.amps AS amps FROM subscriber_history h '
      'WHERE h.amps IS NOT NULL AND h.month <= ? '
      'AND NOT EXISTS (SELECT 1 FROM subscriber_history h2 '
      '  WHERE h2.subscriber_id = h.subscriber_id AND h2.amps IS NOT NULL '
      '  AND h2.month <= ? AND (h2.month > h.month '
      "    OR (h2.month = h.month AND COALESCE(h2.updated_at, '') > COALESCE(h.updated_at, '')) "
      "    OR (h2.month = h.month AND COALESCE(h2.updated_at, '') = COALESCE(h.updated_at, '') AND h2.id > h.id)))",
      [month, month],
    );
    final map = <String, double>{};
    for (final r in rows) {
      final sid = r['sid'] as String?;
      final a = (r['amps'] as num?)?.toDouble();
      if (sid != null && a != null) map[sid] = a;
    }
    return map;
  }

  /// Writes the row for [month] (insert-or-replace on (subscriber, month)),
  /// preserving `active` unless given. Never touches any other month.
  Future<void> upsert({
    required String subscriberId,
    required String month,
    double? amps,
    int? active,
  }) async {
    final db = await _dbHelper.database;
    final existing = await db.query(
      'subscriber_history',
      where: 'subscriber_id = ? AND month = ?',
      whereArgs: [subscriberId, month],
      limit: 1,
    );
    // v45 review: a NEW row must INHERIT the active state in force at that
    // month, never default to 1 — otherwise an amps edit made at a month after
    // a month-level deactivation silently brings the subscriber back.
    final int inherited =
        (await activeAt(subscriberId, month)) ? 1 : 0;
    final now = _now();
    if (existing.isNotEmpty) {
      final row = existing.first;
      await db.update(
        'subscriber_history',
        {
          'amps': amps ?? row['amps'],
          'active': active ?? row['active'] ?? 1,
          'updated_at': now,
        },
        where: 'id = ?',
        whereArgs: [row['id']],
      );
      return;
    }
    await db.insert('subscriber_history', {
      'id': const Uuid().v4(),
      'subscriber_id': subscriberId,
      'month': month,
      'amps': amps,
      'active': active ?? inherited,
      'created_at': now,
      'updated_at': now,
    });
  }

  /// An amps change made while [month] is selected: the new value applies
  /// from [month] onward; if this is the FIRST history row, a baseline row
  /// first pins [previousAmps] for every earlier month.
  Future<void> recordAmpsChange({
    required String subscriberId,
    required String month,
    required double previousAmps,
    required double newAmps,
  }) async {
    if (!await hasAny(subscriberId)) {
      await upsert(
        subscriberId: subscriberId,
        month: baselineMonth,
        amps: previousAmps,
        active: 1,
      );
    }
    await upsert(subscriberId: subscriberId, month: month, amps: newAmps);
  }

  /// Month-level "delete": the subscriber stays exactly as they were for every
  /// month before [month] and is inactive from [month] onward. The amps in
  /// force are carried on the row so pricing of the deactivation month itself
  /// (if it ever needed it) stays defined.
  Future<void> deactivateFrom({
    required String subscriberId,
    required String month,
    required double currentAmps,
  }) async {
    if (!await hasAny(subscriberId)) {
      await upsert(
        subscriberId: subscriberId,
        month: baselineMonth,
        amps: currentAmps,
        active: 1,
      );
    }
    final double? eff = await effectiveAmpsFor(subscriberId, month);
    await upsert(
      subscriberId: subscriberId,
      month: month,
      amps: eff ?? currentAmps,
      active: 0,
    );
  }
}
