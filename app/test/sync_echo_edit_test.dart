import 'package:flutter_test/flutter_test.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/repositories/attachment_repository.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/repositories/edit_conflict.dart';
import 'package:chengtuan_ledger/data/repositories/refund_repository.dart';
import 'package:chengtuan_ledger/data/repositories/savings_repository.dart';

import 'sync_test_helpers.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FakeSyncBackend backend;
  setUp(() => backend = FakeSyncBackend());

  Future<TestDevice> phone(String name) async {
    final d = await createTestDevice(backend, name);
    addTearDown(d.dispose);
    await d.service.login(serverUrl: 'https://ledger.test', username: 'demo', password: 'demo-pass');
    await syncUntilIdle(d);
    return d;
  }

  test('改对方记的账后继续编辑，自己的同步回声不算冲突', () async {
    final a = await phone('aa');
    final b = await phone('bb');
    final id = await addTestBill(a, merchant: '早餐', amountCents: 500, attachmentCount: 0);
    await syncUntilIdle(a);
    await syncUntilIdle(b);
    final uuid = (await BillRepository(a.db).getBill(id))!.uuid;
    final repo = BillRepository(b.db);
    final mine = (await repo.getBills()).singleWhere((x) => x.uuid == uuid);
    await repo.updateTexts(mine.id, note: '第一次');
    final source = (await repo.getBillDetail(mine.id))!;
    await syncUntilIdle(b);
    await repo.checkEditSource(source);
  });

  test('新记带报销的账后马上编辑，自己的同步回声不算冲突', () async {
    final a = await phone('aa');
    final repo = BillRepository(a.db);
    final ledger = await a.db.select(a.db.ledgers).getSingle();
    final id = await a.db.transaction(() async {
      final id = await repo.createBill(ledgerId: ledger.id, type: BillType.expense, amountCents: 500, occurredAt: DateTime.now());
      await repo.updateReimbursement(billId: id, status: ReimburseStatus.pending);
      return id;
    });
    final source = (await repo.getBillDetail(id))!;
    await syncUntilIdle(a);
    await repo.checkEditSource(source);
  });

  test('退款、存钱目标、图片和删除确认同样不受回声影响', () async {
    final a = await phone('aa');
    final b = await phone('bb');
    final id = await addTestBill(a, merchant: '早餐', amountCents: 500, attachmentCount: 2);
    await RefundRepository(a.db).addRefund(billId: id, amountCents: 100, occurredAt: DateTime.now(), reason: 'x');
    final ledger = await a.db.select(a.db.ledgers).getSingle();
    await SavingsRepository(a.db).createGoal(ledgerId: ledger.id, name: '旅行', targetAmountCents: 1000);
    await syncUntilIdle(a);
    await syncUntilIdle(b);
    final uuid = (await BillRepository(a.db).getBill(id))!.uuid;
    final mine = (await BillRepository(b.db).getBills()).singleWhere((x) => x.uuid == uuid);
    final images = AttachmentRepository(b.db);
    final list = await images.getAttachments(AttachmentOwnerType.bill, mine.id);
    await images.reorderAttachments(ownerType: AttachmentOwnerType.bill, ownerId: mine.id, orderedIds: [for (final x in list.reversed) x.id]);
    final shown = await BillRepository(b.db).getDeletionPreview([mine.id]);
    final src = await images.getAttachments(AttachmentOwnerType.bill, mine.id);
    final savings = SavingsRepository(b.db);
    await savings.addEntry(goalId: (await savings.getGoalDetails()).single.goal.id, amountCents: 100, occurredAt: DateTime.now());
    final goal = (await savings.getGoalDetails()).single.goal;
    final refunds = RefundRepository(b.db);
    final r0 = (await refunds.getRefunds(mine.id)).single;
    await refunds.updateRefund(id: r0.id, amountCents: 50, occurredAt: r0.occurredAt, reason: 'y');
    final r = (await refunds.getRefunds(mine.id)).single;
    await syncUntilIdle(b);
    final out = <String>[];
    Future<void> tryIt(String n, Future<void> Function() f) async {
      try { await f(); out.add('$n ok'); } catch (e) { out.add('$n ${e.runtimeType}'); }
    }
    await tryIt('图片', () => images.checkEditSource(AttachmentOwnerType.bill, mine.id, src));
    await tryIt('退款', () => refunds.updateRefund(id: r.id, expected: r, amountCents: 60, occurredAt: r.occurredAt, reason: 'z'));
    await tryIt('存钱', () => savings.updateGoal(id: goal.id, expected: goal, name: 'n', targetAmountCents: 2000));
    expect(out, ['图片 ok', '退款 ok', '存钱 ok']);
    // 退款刚被真的改过，删除确认仍要拦下。
    await expectLater(BillRepository(b.db).batchDeleteBills([mine.id], expected: shown), throwsA(isA<EditConflict>()));
    final again = await BillRepository(b.db).getDeletionPreview([mine.id]);
    await syncUntilIdle(b);
    expect(await BillRepository(b.db).batchDeleteBills([mine.id], expected: again), hasLength(1));
  });

  test('对方真的改了内容仍然报冲突', () async {
    final a = await phone('aa');
    final b = await phone('bb');
    final id = await addTestBill(a, merchant: '早餐', amountCents: 500, attachmentCount: 0);
    await syncUntilIdle(a);
    await syncUntilIdle(b);
    final uuid = (await BillRepository(a.db).getBill(id))!.uuid;
    final mine = (await BillRepository(b.db).getBills()).singleWhere((x) => x.uuid == uuid);
    final source = (await BillRepository(b.db).getBillDetail(mine.id))!;
    await BillRepository(a.db).updateTexts(id, note: '对方改的');
    await syncUntilIdle(a);
    await syncUntilIdle(b);
    await expectLater(BillRepository(b.db).checkEditSource(source), throwsA(isA<EditConflict>()));
  });
}
