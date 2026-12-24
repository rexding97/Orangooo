// 真实服务端联调：设置 LEDGER_E2E_URL 时才运行，否则跳过。
//   LEDGER_E2E_URL=http://127.0.0.1:8080 LEDGER_E2E_PASS_A=… LEDGER_E2E_PASS_B=… \
//     flutter test test/sync_e2e_real_server_test.dart
// 手动端到端测试：服务端需预先创建两个测试用户且账本为空，通过环境变量提供地址与密码。
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/media/media_store.dart';
import 'package:chengtuan_ledger/data/repositories/attachment_repository.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
import 'package:chengtuan_ledger/sync/sync_api.dart';
import 'package:chengtuan_ledger/sync/sync_service.dart';

import 'sync_test_helpers.dart'
    show AttachForTest, TestDevice, FakeSyncApiFactory, FakeSyncBackend, activeBills, myMemberId, addTestBill, activeMembers;

final _url = Platform.environment['LEDGER_E2E_URL'];
final _passA = Platform.environment['LEDGER_E2E_PASS_A'] ?? '';
final _passB = Platform.environment['LEDGER_E2E_PASS_B'] ?? '';

Future<TestDevice> _realDevice(String name) async {
  final dir = await Directory.systemTemp.createTemp('chengtuan_e2e_${name}_');
  final store = MediaStore(Directory('${dir.path}/support'));
  await store.ensureDirectories();
  final db = AppDatabase(NativeDatabase.memory(), deviceId: 'e2e-device-$name');
  await seedIfNeeded(db, now: DateTime(2026, 12, 1));
  SharedPreferences.setMockInitialValues({});
  final prefs = await SharedPreferences.getInstance();
  final service = SyncService(
    db: db,
    mediaStore: store,
    prefs: prefs,
    apiFactory: const HttpSyncApiFactory(),
    enableAutoTriggers: false,
  );
  await service.init();
  return TestDevice(
    name: name,
    dir: dir,
    store: store,
    db: db,
    service: service,
    // TestDevice 需要一个 fake factory 字段；真实联调不使用它。
    factory: FakeSyncApiFactory(FakeSyncBackend(seedDefaultUsers: false)),
  );
}

Future<void> _edit(TestDevice d, Bill bill, int cents, String note) =>
    BillRepository(d.db).updateBill(
      id: bill.id,
      type: bill.type,
      amountCents: cents,
      categoryId: bill.categoryId,
      account: bill.account,
      occurredAt: bill.occurredAt,
      note: note,
      merchant: bill.merchant,
      memberId: bill.memberId,
    );

void main() {
  final skip = _url == null ? '未设置 LEDGER_E2E_URL，跳过真实服务端联调' : null;

  test('真实服务端：A 记 3 笔带图 → B 拉到；同改冲突后改的赢；删除级联', () async {
    final a = await _realDevice('A');
    final b = await _realDevice('B');
    try {
      await a.service.login(serverUrl: _url!, username: 'demo', password: _passA);
      expect(a.service.loggedIn, isTrue, reason: 'A 登录失败：${a.service.lastError}');
      final aMe = await myMemberId(a);
      expect(aMe, isNotNull);

      // 验收 1：A 记 3 笔共 4 张图 → 推送 → B 登录拉取。
      await addTestBill(a, merchant: '早餐店', amountCents: 1200, attachmentCount: 1, memberId: aMe);
      await addTestBill(a, merchant: '便利店', amountCents: 2500, attachmentCount: 1, memberId: aMe);
      final vegId = await addTestBill(a, merchant: '菜市场', amountCents: 3600, attachmentCount: 2, memberId: aMe);
      await a.service.syncNow();
      expect(a.service.state, SyncState.idle, reason: 'A 同步失败：${a.service.lastError}');
      expect(a.service.pendingCount, 0);

      await b.service.login(serverUrl: _url!, username: 'xiaotuan', password: _passB);
      expect(b.service.loggedIn, isTrue, reason: 'B 登录失败：${b.service.lastError}');
      final bBills = await activeBills(b);
      expect(bBills.map((x) => x.merchant).toSet(), {'早餐店', '便利店', '菜市场'});
      final bMembers = await activeMembers(b);
      expect(bMembers.map((m) => m.name).toSet(), containsAll(['Demo', '小团']));

      final bAtt = AttachmentRepository(b.db);
      var thumbs = 0;
      for (final bill in bBills) {
        for (final att in await bAtt.getAttachments(AttachmentOwnerType.bill, bill.id)) {
          expect(b.store.thumbFile(att.thumbPath).existsSync(), isTrue);
          thumbs++;
        }
      }
      expect(thumbs, 4);
      final firstAtt = (await bAtt.getAttachments(AttachmentOwnerType.bill, bBills.first.id)).first;
      await b.service.ensureOriginal(firstAtt);
      expect(b.store.originalFile(firstAtt.originalPath).existsSync(), isTrue);

      // 验收 2：A 先改、B 后改同一笔 → 两边最终都是 B 的版本。
      final aVeg = (await activeBills(a)).firstWhere((x) => x.id == vegId);
      await _edit(a, aVeg, 3700, 'A 改');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final bVeg = (await activeBills(b)).firstWhere((x) => x.merchant == '菜市场');
      await _edit(b, bVeg, 3900, 'B 改');
      await a.service.syncNow();
      await b.service.syncNow();
      await a.service.syncNow();
      final aFinal = (await activeBills(a)).firstWhere((x) => x.merchant == '菜市场');
      final bFinal = (await activeBills(b)).firstWhere((x) => x.merchant == '菜市场');
      expect(aFinal.amount, 3900);
      expect(bFinal.amount, 3900);
      expect(aFinal.note, 'B 改');

      // 验收 3：A 删除「早餐店」→ B 上消失。
      final aBreakfast = (await activeBills(a)).firstWhere((x) => x.merchant == '早餐店');
      await BillRepository(a.db).softDeleteBill(aBreakfast.id);
      await a.service.syncNow();
      await b.service.syncNow();
      expect((await activeBills(b)).map((x) => x.merchant), isNot(contains('早餐店')));
      expect(a.service.pendingCount, 0);
      expect(b.service.pendingCount, 0);
    } finally {
      await a.dispose();
      await b.dispose();
    }
  }, skip: skip, timeout: const Timeout(Duration(minutes: 2)));
}
