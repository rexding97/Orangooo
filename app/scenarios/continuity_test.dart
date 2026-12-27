import 'dart:io';
import 'dart:math';

import 'package:chengtuan_ledger/ai/agent_actions.dart';
import 'package:chengtuan_ledger/ai/assistant_api.dart';
import 'package:chengtuan_ledger/data/backup/ledger_backup.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/media/media_store.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/repositories/refund_repository.dart';
import 'package:chengtuan_ledger/data/repositories/savings_repository.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_test/flutter_test.dart';

import '../test/p2p_test_helpers.dart' as peer;
import 'fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tmp;
  final at = DateTime(2026, 12, 1);
  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('continuity');
    addTearDown(() => tmp.delete(recursive: true));
  });
  for (final remove in [false, true]) {
    test('V21 助手恢复存取流水时目标已删除=$remove', () async {
      final db = (await ScenarioPhone.create(tmp, 'save')).db;
      final savings = SavingsRepository(db);
      final goal = await savings.createGoal(
        ledgerId: (await db.select(db.ledgers).getSingle()).id,
        name: '旅行',
        targetAmountCents: 20000,
      );
      final entry = await savings.addEntry(
        goalId: goal,
        amountCents: 500,
        occurredAt: at,
      );
      final agent = AgentActionExecutor(db);
      const name = 'config.update';
      final plan = await agent.prepare(
        AgentAction(
          id: 'a',
          name: name,
          risk: agentActionRisk(name),
          arguments: {
            'changes': [
              {'do': 'savings.entry_delete', 'entry_id': entry},
            ],
          },
        ),
      );
      final result = await agent.execute(plan);
      expect(
        (await db.select(db.savingsEntries).getSingle()).deletedAt,
        isNotNull,
      );
      if (remove) await savings.deleteGoal(goal);
      try {
        await agent.undo(result.undo);
      } on AgentActionException {
        if (!remove) rethrow;
      }
      expect(
        (await db.select(db.savingsEntries).getSingle()).deletedAt,
        remove ? isNotNull : isNull,
      );
    });
  }
  test('V22 覆盖恢复前后只读清点旧原图与有效引用', () async {
    final a = await ScenarioPhone.create(tmp, 'old');
    final b = await ScenarioPhone.create(tmp, 'new');
    final old = await a.bill('old', 101);
    final fresh = await b.bill('new', 202);
    File original(String sha) =>
        a.store.originalFile('media/originals/${sha.substring(0, 2)}/$sha.png');
    expect(await MediaStore.isIntact(original(old), old), isTrue);
    final zip = File('${tmp.path}/new.zip');
    await LedgerBackupService(db: b.db, mediaStore: b.store).exportTo(zip);
    await LedgerBackupService(db: a.db, mediaStore: a.store).importFile(zip);
    final live = (await a.db.select(a.db.attachments).get())
        .where((r) => r.deletedAt == null)
        .map((r) => r.sha256);
    expect(live, [fresh]);
    expect(
      await MediaStore.isIntact(
        a.store.originalFile(
          (await a.db.select(a.db.attachments).getSingle()).originalPath,
        ),
        fresh,
      ),
      isTrue,
    );
    debugPrint('V22 old_unreferenced=${original(old).existsSync()}');
  });
  test('V23 三端超退后改正一笔，离线端重连并反序重放', () async {
    final devices = <peer.P2pDevice>[];
    for (final name in ['A', 'B', 'C']) {
      final d = await peer.P2pDevice.open(name);
      addTearDown(d.close);
      devices.add(d);
    }
    final db = devices.first.db;
    await BillRepository(db).createBill(
      ledgerId: (await db.select(db.ledgers).getSingle()).id,
      type: BillType.expense,
      amountCents: 10000,
      occurredAt: at,
    );
    await peer.settle(devices);
    for (final d in devices) {
      await RefundRepository(d.db).addRefund(
        billId: (await d.db.select(d.db.bills).getSingle()).id,
        amountCents: 4000,
        occurredAt: at,
      );
    }
    await peer.settle(devices);
    expect((await BillRepository(db).getOverBills()).single.overCents, 2000);
    final id = (await db.select(db.refunds).get()).first.id;
    await RefundRepository(db)
        .updateRefund(id: id, amountCents: 1000, occurredAt: at, reason: '核对');
    await peer.settle(devices.take(2).toList());
    expect(await BillRepository(devices.last.db).getOverBills(), hasLength(1));
    await peer.pull(devices.last, devices.first, limit: 1, stopAfter: 1);
    await peer.settle(devices.reversed.toList());
    final before = await devices.last.snapshot();
    await peer.settle(devices);
    for (final d in devices) {
      expect(await d.snapshot(), before);
      expect(await d.db.select(d.db.refunds).get(), hasLength(3));
      final repo = BillRepository(d.db);
      expect(await repo.getOverBills(), isEmpty);
      expect(
        (await repo.getMonthSummary(
          start: at,
          end: DateTime(2027),
        )).expenseNetCents,
        1000,
      );
    }
  });
  test('V24 物理完整性通过时能识别逻辑悬空的退款', () async {
    final db = (await ScenarioPhone.create(tmp, 'health')).db;
    final id = await BillRepository(db).createBill(
      ledgerId: (await db.select(db.ledgers).getSingle()).id,
      type: BillType.expense,
      amountCents: 1000,
      occurredAt: at,
    );
    await RefundRepository(db)
        .addRefund(billId: id, amountCents: 500, occurredAt: at);
    Future<int> dangling() async =>
        (await db
                .customSelect(
                  'SELECT r.id FROM refunds r LEFT JOIN bills b ON b.id=r.bill_id WHERE r.deleted_at IS NULL AND (b.id IS NULL OR b.deleted_at IS NOT NULL)',
                )
                .get())
            .length;
    expect(await dangling(), 0);
    await db.customStatement('UPDATE bills SET deleted_at=123 WHERE id=?', [
      id,
    ]);
    expect(
      (await db.customSelect('PRAGMA integrity_check').getSingle())
          .data
          .values
          .single,
      'ok',
    );
    expect(await db.customSelect('PRAGMA foreign_key_check').get(), isEmpty);
    expect(await dangling(), 1);
  });
  for (final seed in [21, 26, 30]) {
    test('V26 固定随机序列逐步对账 seed=$seed', () async {
      final db = (await ScenarioPhone.create(tmp, 'model')).db;
      final random = Random(seed);
      final repo = BillRepository(db);
      final refunds = RefundRepository(db);
      final ledger = (await db.select(db.ledgers).getSingle()).id;
      final net = <int, int>{};
      final income = <int>{};
      final removed = <int, int>{};
      for (var step = 0; step < 300; step++) {
        final op = random.nextInt(6);
        if (net.isEmpty || op < 2) {
          final amount = 1 + random.nextInt(50000);
          final id = await repo.createBill(
            ledgerId: ledger,
            type: op == 1 ? BillType.income : BillType.expense,
            amountCents: amount,
            occurredAt: at,
          );
          net[id] = amount;
          if (op == 1) income.add(id);
        } else {
          final id = net.keys.elementAt(random.nextInt(net.length));
          final value = net[id]!;
          if (op == 2 && value > 0) {
            final refund = 1 + random.nextInt(value);
            await refunds.addRefund(
              billId: id,
              amountCents: refund,
              occurredAt: at,
            );
            net[id] = value - refund;
          } else if (op == 3) {
            await repo.softDeleteBill(id);
            removed[id] = net.remove(id)!;
          } else if (op == 4 && removed.isNotEmpty) {
            final old = removed.keys.first;
            expect(await repo.restoreBills([old]), 1);
            net[old] = removed.remove(old)!;
          } else {
            await expectLater(
              refunds.addRefund(
                billId: id,
                amountCents: value + 1,
                occurredAt: at,
              ),
              throwsA(isA<RefundLimitError>()),
            );
          }
        }
        int sum(bool inc) => net.entries
            .where((e) => income.contains(e.key) == inc)
            .fold(0, (s, e) => s + e.value);
        final month = await repo.getMonthSummary(
          start: at,
          end: DateTime(2027),
        );
        expect(
          (month.incomeCents, month.expenseNetCents),
          (sum(true), sum(false)),
          reason: 'seed=$seed step=$step',
        );
      }
    }, timeout: const Timeout(Duration(minutes: 2)));
  }

  test('V26 月末跨年退款、报销和转账对账', () async {
    final db = (await ScenarioPhone.create(tmp, 'year')).db;
    final repo = BillRepository(db);
    final ledger = (await db.select(db.ledgers).getSingle()).id;
    final next = DateTime(2027);
    Future<int> add(BillType type, int value) => repo.createBill(
      ledgerId: ledger,
      type: type,
      amountCents: value,
      occurredAt: DateTime(2026, 12, 31, 23, 59),
    );
    final expense = await add(BillType.expense, 10000);
    final income = await add(BillType.income, 5000);
    await add(BillType.transfer, 8000);
    final refunds = RefundRepository(db);
    await refunds.addRefund(
      billId: expense,
      amountCents: 3000,
      occurredAt: next,
    );
    await refunds.addRefund(
      billId: income,
      amountCents: 1000,
      occurredAt: next,
    );
    await repo.updateReimbursement(
      billId: expense,
      status: ReimburseStatus.done,
      reimbursedCents: 2000,
      reimbursedAt: next,
    );
    final m = await repo.getMonthSummary(start: at, end: next);
    expect(
      (
        m.expenseNetCents,
        m.incomeCents,
        m.balanceCents,
        m.refundedCents,
        m.reimbursedCents,
      ),
      (5000, 4000, -1000, 4000, 2000),
    );
    expect(
      (await repo.getMonthSummary(
        start: next,
        end: DateTime(2027, 2),
      )).billCount,
      0,
    );
  });
  test('V30 损坏压缩包拒绝后连续恢复同一副本', () async {
    final a = await ScenarioPhone.create(tmp, 'source');
    final b = await ScenarioPhone.create(tmp, 'target');
    final sha = await a.bill('source', 10000);
    final bill = await a.db.select(a.db.bills).getSingle();
    await RefundRepository(a.db)
        .addRefund(billId: bill.id, amountCents: 3200, occurredAt: at);
    await b.bill('target', 500);
    final zip = File('${tmp.path}/valid.zip');
    await LedgerBackupService(db: a.db, mediaStore: a.store).exportTo(zip);
    final bad = File('${tmp.path}/bad.zip')
      ..writeAsBytesSync(zip.readAsBytesSync().take(20).toList());
    final restore = LedgerBackupService(db: b.db, mediaStore: b.store);
    await expectLater(
      restore.importFile(bad),
      throwsA(isA<LedgerBackupFormatException>()),
    );
    expect((await b.db.select(b.db.bills).getSingle()).amount, 500);
    for (var i = 0; i < 2; i++) {
      await restore.importFile(zip);
      expect((await b.db.select(b.db.bills).getSingle()).uuid, bill.uuid);
      expect((await b.db.select(b.db.refunds).getSingle()).amount, 3200);
      expect(
        (await BillRepository(
          b.db,
        ).getMonthSummary(start: at, end: DateTime(2027))).expenseNetCents,
        6800,
      );
      final attachment = await b.db.select(b.db.attachments).getSingle();
      expect(
        await MediaStore.isIntact(
          b.store.originalFile(attachment.originalPath),
          sha,
        ),
        isTrue,
      );
    }
  });
}
