import 'dart:convert';

import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/repositories/refund_repository.dart';
import 'package:chengtuan_ledger/sync/sync_models.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_test/flutter_test.dart';

import '../test/sync_test_helpers.dart';

class Disconnect extends FakeSyncBackend {
  bool drop = false;
  @override
  PushResult push(List<SyncRecord> incoming) {
    final res = super.push(incoming);
    if (drop) online = false;
    return res;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('S03 配额不足后推送成功，下一次请求断网，再恢复配额', () async {
    final backend = Disconnect();
    final a = await createTestDevice(backend, 'full');
    addTearDown(a.dispose);
    await a.service.login(
      serverUrl: 'https://ledger.test',
      username: 'demo',
      password: 'demo-pass',
    );
    await syncUntilIdle(a);
    backend.storageFull = true;
    await addTestBill(
      a,
      merchant: '测试',
      amountCents: 900,
      attachmentCount: 1,
      memberId: await myMemberId(a),
    );
    final att = (await a.db.select(a.db.attachments).get()).single;
    await a.service.engine.metaSet(
      'thumb_upload_pending',
      jsonEncode([att.sha256]),
    );
    backend.drop = true;
    await syncUntilIdle(a);
    debugPrint(
      'interrupted: pending=${await a.service.engine.pendingCount()} state=${a.service.state} retry=${await a.service.engine.metaGet("blobs_waiting_for_space")}',
    );
    expect(backend.online, isFalse);
    expect(backend.recordsForTable('attachments'), hasLength(1));
    backend.drop = false;
    backend.online = true;
    backend.storageFull = false;
    for (int i = 0; i < 3; i++) {
      await syncUntilIdle(a);
    }
    debugPrint(
      'original=${backend.blobs.containsKey(att.sha256)} thumb=${backend.blobs.containsKey("${att.sha256}#thumb")} error=${a.service.lastError}',
    );
    expect(backend.blobs.containsKey(att.sha256), true);
  });
  test('A02 两台设备离线各退 60 元，合并后不得静默出现负支出', () async {
    final backend = FakeSyncBackend();
    Future<TestDevice> phone(String name) async {
      final d = await createTestDevice(backend, name);
      addTearDown(d.dispose);
      await d.service.login(
        serverUrl: 'https://ledger.test',
        username: 'demo',
        password: 'demo-pass',
      );
      await syncUntilIdle(d);
      return d;
    }

    final a = await phone('first');
    await addTestBill(
      a,
      merchant: '晚餐',
      amountCents: 10000,
      attachmentCount: 0,
    );
    await syncUntilIdle(a);
    final b = await phone('second');
    backend.online = false;
    for (final d in [a, b]) {
      final bill = (await activeBills(d)).single;
      await RefundRepository(d.db).addRefund(
        billId: bill.id,
        amountCents: 6000,
        occurredAt: DateTime(2026, 12, 19),
      );
    }
    backend.online = true;
    for (final d in [a, b, a, b]) {
      await syncUntilIdle(d);
      expect(d.service.lastError, isNull);
    }
    final nets = <int>[];
    for (final d in [a, b]) {
      final items = await BillRepository(d.db)
          .getMonthSummary(start: DateTime(2026, 12), end: DateTime(2027));
      nets.add(items.expenseNetCents);
      // 2026-12-27 用户定的规则：两笔退款都保留，超额按 0 计并标「待核对」，每端都查得出差额。
      final over = await BillRepository(d.db).getOverBills();
      expect(over.single.overCents, 2000);
    }
    debugPrint('A02 monthly net cents: $nets');
    expect(nets.first, nets.last);
    expect(nets.first, greaterThanOrEqualTo(0), reason: '超过原金额的合并结果必须显式处理');
  });
}
