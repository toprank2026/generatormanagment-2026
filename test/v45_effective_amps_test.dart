import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:generatormanagment/core/sync_service.dart';
import 'package:generatormanagment/data/db_helper.dart';
import 'package:generatormanagment/data/models/billing_models.dart';
import 'package:generatormanagment/data/models/core_models.dart';
import 'package:generatormanagment/data/repositories/billing_repositories.dart';
import 'package:generatormanagment/data/repositories/core_repositories.dart';
import 'package:generatormanagment/data/repositories/subscriber_history_repository.dart';

/// Flash v45 — effective-dated amps + month-level deactivation.
///
/// Core rule: each accounting month keeps the data approved for it; a change
/// applies to the selected month and later months only; history is never
/// re-priced. The money queries (paid/unpaid, remaining, amps aggregates) are
/// exercised through the SAME repository calls the screens use.
void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });
  setUp(() async {
    await DbHelper.resetForTest();
    DbHelper.testPath = inMemoryDatabasePath;
  });
  tearDown(() async {
    await DbHelper.resetForTest();
    DbHelper.testPath = null;
  });

  const aug = '2026-08';
  const sep = '2026-09';
  const oct = '2026-10';
  const nov = '2026-11';
  const main = DbHelper.kMainBranchId;
  final subs = SubscriberRepository();
  final prices = MonthlyPriceRepository();
  final receipts = ReceiptRepository();
  final history = SubscriberHistoryRepository();

  Future<void> price(String month) => prices.insert(MonthlyPrice(
        month: month,
        pricePerAmp: 1000,
        branchId: main,
        category: SubscriberCategory.standard,
      ));

  Future<void> addSub(String id, double amps) => subs.insert(Subscriber(
        id: id,
        name: id,
        amps: amps,
        boardId: 'b',
        circuitId: 'c-$id',
        category: SubscriberCategory.standard,
        branchId: main,
        billingStartMonth: aug,
      ));

  Future<void> pay(String uuid, String subId, String month, double cash,
          {required double amps}) =>
      receipts.insertWithAllocatedNumber(
          Receipt(
            uuid: uuid,
            receiptNo: 0,
            subscriberId: subId,
            month: month,
            ampsSnapshot: amps,
            priceSnapshot: 1000,
            paidAmount: cash,
            remainingAfter: 0,
            branchId: main,
            issuedAt: '$month-05T00:00:00.000Z',
          ),
          branchId: main);

  Future<double> remaining(String month) =>
      subs.remainingFeesTotal(month: month, branchId: main);
  Future<int> paidCount(String month) =>
      subs.countByPaymentStatus(month: month, isPaid: true, branchId: main);
  Future<int> unpaidCount(String month) =>
      subs.countByPaymentStatus(month: month, isPaid: false, branchId: main);

  test('schema v16: subscriber_history exists and is a synced table', () async {
    final db = await DbHelper().database;
    final t = await db.rawQuery(
        "SELECT name FROM sqlite_master WHERE type='table' AND name='subscriber_history'");
    expect(t.length, 1);
    expect(DbHelper.syncedTables['subscriber_history'], 'id');
    // its outbox trigger exists (the sync infra picked the new table up)
    final trg = await db.rawQuery(
        "SELECT name FROM sqlite_master WHERE type='trigger' AND tbl_name='subscriber_history'");
    expect(trg, isNotEmpty, reason: 'change-capture triggers for the new table');
  });

  test('an amps change applies from the selected month ONWARD; earlier months keep the old value',
      () async {
    for (final m in [aug, sep, oct]) {
      await price(m);
    }
    await addSub('A', 10);
    await pay('rA', 'A', aug, 10000, amps: 10);

    expect(await remaining(aug), 0, reason: 'August paid at 10A');
    expect(await remaining(sep), 10000, reason: 'September 10A x 1000');

    // Meter upgrade recorded while SEPTEMBER is selected: 10A -> 15A.
    await history.recordAmpsChange(
        subscriberId: 'A', month: sep, previousAmps: 10, newAmps: 15);
    // the app also keeps subscribers.amps as the current value
    final a = (await subs.getById('A'))!;
    a.amps = 15;
    await subs.update(a);

    expect(await remaining(aug), 0,
        reason: 'August is NOT re-priced: still 10A, still fully paid');
    expect(await paidCount(aug), 1);
    expect(await remaining(sep), 15000, reason: 'September bills the new 15A');
    expect(await remaining(oct), 15000, reason: 'and it continues into October');

    // The effective amps API used by the detail screen agrees.
    expect(await history.effectiveAmpsFor('A', aug), 10);
    expect(await history.effectiveAmpsFor('A', sep), 15);
    expect(await history.effectiveAmpsFor('A', oct), 15);
    // The per-row map used by the list agrees too.
    expect((await history.effectiveAmpsBySubscriber(aug))['A'], 10);
    expect((await history.effectiveAmpsBySubscriber(sep))['A'], 15);
  });

  test('a chain of changes: each month keeps the value that was in force for it',
      () async {
    for (final m in [aug, sep, oct, nov]) {
      await price(m);
    }
    await addSub('A', 10);
    await history.recordAmpsChange(
        subscriberId: 'A', month: sep, previousAmps: 10, newAmps: 15);
    await history.recordAmpsChange(
        subscriberId: 'A', month: nov, previousAmps: 15, newAmps: 20);
    final a = (await subs.getById('A'))!;
    a.amps = 20;
    await subs.update(a);

    expect(await remaining(aug), 10000, reason: 'August: 10A');
    expect(await remaining(sep), 15000, reason: 'September: 15A');
    expect(await remaining(oct), 15000, reason: 'October: still 15A');
    expect(await remaining(nov), 20000, reason: 'November: 20A');
    // amps aggregates per month follow the same rule
    expect((await subs.ampsByCategory(branchId: main, month: aug))['standard'], 10);
    expect((await subs.ampsByCategory(branchId: main, month: oct))['standard'], 15);
    expect((await subs.ampsByCategory(branchId: main, month: nov))['standard'], 20);
    // all-time (no month) keeps the live value — pre-v45 behaviour
    expect((await subs.ampsByCategory(branchId: main))['standard'], 20);
  });

  test('a subscriber with NO history prices every month on their own amps (legacy rows unchanged)',
      () async {
    await price(aug);
    await price(sep);
    await addSub('L', 8);
    expect(await remaining(aug), 8000);
    expect(await remaining(sep), 8000);
    expect(await history.effectiveAmpsFor('L', sep), isNull);
  });

  test('month-level deactivation: earlier months keep the subscriber, later months drop them',
      () async {
    for (final m in [aug, sep, oct, nov]) {
      await price(m);
    }
    await addSub('D', 10);
    await pay('rD', 'D', aug, 10000, amps: 10);
    expect(await paidCount(aug), 1);
    expect(await unpaidCount(sep), 1);

    // "Delete" while OCTOBER is selected -> inactive from October onward.
    await history.deactivateFrom(subscriberId: 'D', month: oct, currentAmps: 10);

    expect(await paidCount(aug), 1, reason: 'August: still there, still paid');
    expect(await unpaidCount(sep), 1, reason: 'September: still billed');
    expect(await remaining(sep), 10000);
    expect(await unpaidCount(oct), 0, reason: 'October: no longer part of billing');
    expect(await paidCount(oct), 0);
    expect(await remaining(oct), 0);
    expect(await unpaidCount(nov), 0, reason: 'and it stays off in November');
    expect(await subs.countByBranch(branchId: main, month: sep), 1);
    expect(await subs.countByBranch(branchId: main, month: oct), 0);
    expect((await subs.ampsByCategory(branchId: main, month: sep))['standard'], 10);
    expect((await subs.ampsByCategory(branchId: main, month: oct)), isEmpty);
    expect(await history.activeAt('D', sep), true);
    expect(await history.activeAt('D', oct), false);
    // the subscriber row itself is untouched (its earlier months depend on it)
    expect(await subs.getById('D'), isNotNull);
  });

  test('isLocalEmpty(): true on a fresh DB, false once any business row exists',
      () async {
    expect(await SyncService().isLocalEmpty(), true);
    await addSub('X', 5);
    expect(await SyncService().isLocalEmpty(), false);
  });

  // ===========================================================================
  // v45 ADVERSARIAL-REVIEW REGRESSIONS
  // ===========================================================================

  test('review: a deactivated subscriber holding a receipt in the month stays '
      'visible in it (the active rule sits INSIDE the receipt safety valve)',
      () async {
    for (final m in [oct, nov]) {
      await price(m);
    }
    await addSub('S', 10);
    // An older client billed S in November AFTER the deactivation took effect.
    await history.deactivateFrom(subscriberId: 'S', month: nov, currentAmps: 10);
    await pay('rNov', 'S', nov, 10000, amps: 10);

    // Without the safety valve S would be in NEITHER list — money with no row.
    expect(await paidCount(nov), 1,
        reason: 'a receipt-holder is never hidden from its own month');
    expect(await unpaidCount(nov), 0);
    expect(await subs.countByBranch(branchId: main, month: nov), 1);
  });

  test('review: the board grid honours the month-level delete (badge clears)',
      () async {
    for (final m in [oct, nov]) {
      await price(m);
    }
    await addSub('B1', 10);
    final before = await subs.paymentCountsByBoard(month: oct, branchId: main);
    expect(before['b']?.unpaid, 1, reason: 'October: still billed');

    await history.deactivateFrom(subscriberId: 'B1', month: nov, currentAmps: 10);
    final octAfter = await subs.paymentCountsByBoard(month: oct, branchId: main);
    expect(octAfter['b']?.unpaid, 1, reason: 'October is unchanged');
    final novAfter = await subs.paymentCountsByBoard(month: nov, branchId: main);
    expect(novAfter['b']?.unpaid ?? 0, 0,
        reason: 'November: the badge must not count a deactivated subscriber');
  });

  test('review: a socket freed by a month-level delete can be re-let, and the '
      'earlier month still shows it occupied', () async {
    await addSub('Old', 10);
    expect(
        await subs.isCircuitTaken('c-Old', branchId: main, activeInMonth: oct),
        true);
    await history.deactivateFrom(subscriberId: 'Old', month: nov, currentAmps: 10);
    expect(
        await subs.isCircuitTaken('c-Old', branchId: main, activeInMonth: nov),
        false,
        reason: 'November: the socket is free for a new customer');
    expect(
        await subs.isCircuitTaken('c-Old', branchId: main, activeInMonth: oct),
        true,
        reason: 'October: still occupied — history is untouched');
    // Omitting the month keeps the pre-v45 behaviour exactly.
    expect(await subs.isCircuitTaken('c-Old', branchId: main), true);
    expect((await subs.takenCircuitIds(branchId: main, activeInMonth: nov)),
        isNot(contains('c-Old')));
    expect((await subs.takenCircuitIds(branchId: main)), contains('c-Old'));
  });

  test('review: inactiveAtMonthIds marks the deactivated months only', () async {
    await addSub('D', 10);
    await history.deactivateFrom(subscriberId: 'D', month: nov, currentAmps: 10);
    expect(await subs.inactiveAtMonthIds(month: oct, branchId: main), isEmpty);
    expect(await subs.inactiveAtMonthIds(month: nov, branchId: main),
        contains('D'));
  });

  test('review 2: a deactivated subscriber stays OUT of an UNPRICED month '
      '(activeAtMonth must not read a NULL mp.month)', () async {
    await price(oct); // October priced; November deliberately NOT priced
    await addSub('U', 10);
    await history.deactivateFrom(subscriberId: 'U', month: nov, currentAmps: 10);

    // The unpaid branch fires precisely when the price is NULL, so a predicate
    // that degraded to "active" put the subscriber straight back into the list.
    expect(await unpaidCount(nov), 0,
        reason: 'unpriced November must not resurrect a deactivated subscriber');
    expect(await paidCount(nov), 0);
    expect(await subs.countByBranch(branchId: main, month: nov), 0);
    final board = await subs.paymentCountsByBoard(month: nov, branchId: main);
    expect(board['b']?.unpaid ?? 0, 0, reason: 'board badge agrees');
    // October (priced, before the deactivation) is untouched.
    expect(await unpaidCount(oct), 1);
  });

  test('review 2: an amps edit AFTER a deactivation does not silently '
      're-activate the subscriber', () async {
    for (final m in [oct, nov]) {
      await price(m);
    }
    await addSub('R', 10);
    await history.deactivateFrom(subscriberId: 'R', month: oct, currentAmps: 10);
    expect(await history.activeAt('R', nov), false);

    // An ordinary amps edit while NOVEMBER is selected must NOT bring them back.
    await history.recordAmpsChange(
        subscriberId: 'R', month: nov, previousAmps: 10, newAmps: 15);
    expect(await history.activeAt('R', nov), false,
        reason: 'a new row inherits the active state in force');
    expect(await unpaidCount(nov), 0);
    // ...and the amps it recorded still apply if they are ever re-activated.
    expect(await history.effectiveAmpsFor('R', nov), 15);
  });

  test('review 2: the arrears notice never lists months at-or-after a '
      'deactivation', () async {
    for (final m in [aug, sep, oct, nov]) {
      await price(m);
    }
    await addSub('P', 10);
    // The v42 evidence guard only claims a month this DEVICE holds receipts
    // for, so another subscriber's receipts provide that evidence.
    await addSub('E', 10);
    for (final m in [aug, sep, oct]) {
      await pay('rE-$m', 'E', m, 10000, amps: 10);
    }
    // P is unpaid throughout (real arrears), then deactivated from October.
    await history.deactivateFrom(subscriberId: 'P', month: oct, currentAmps: 10);

    final months =
        await subs.previousUnpaidMonths('P', beforeMonth: nov, branchId: main);
    final listed = months.map((m) => m.month).toList();
    expect(listed, contains(aug), reason: 'a genuinely unpaid month still shows');
    expect(listed, contains(sep));
    expect(listed, isNot(contains(oct)),
        reason: 'October is not this subscriber billing at all');
  });
}
