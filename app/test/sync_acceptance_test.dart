import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/repositories/attachment_repository.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/repositories/category_repository.dart';
import 'package:chengtuan_ledger/data/repositories/refund_repository.dart';
import 'package:chengtuan_ledger/data/repositories/tag_repository.dart';
import 'package:chengtuan_ledger/sync/sync_models.dart';
import 'package:chengtuan_ledger/sync/sync_service.dart';

import 'sync_test_helpers.dart';

const _server = 'https://ledger.test';

Future<void> waitUntil(
  bool Function() condition, {
  Duration timeout = const Duration(seconds: 6),
  Duration step = const Duration(milliseconds: 20),
  String? reason,
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('等待超时${reason == null ? '' : '：$reason'}');
    }
    await Future<void>.delayed(step);
  }
}

SyncRecord? _serverRecord(FakeSyncBackend backend, String table, String uuid) {
  for (final r in backend.recordsForTable(table)) {
    if (r.uuid == uuid) return r;
  }
  return null;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('验收 1：A 离线记 3 笔带图，上线同步后 B 拉到 3 笔且缩略图可见', () async {
    final backend = FakeSyncBackend();
    TestDevice? cleanupA;
    TestDevice? cleanupB;
    try {
      final a = await createTestDevice(backend, 'A');
      cleanupA = a;
      await a.service.login(
        serverUrl: _server,
        username: 'demo',
        password: 'demo-pass',
      );
      expect(a.service.loggedIn, isTrue);
      expect(a.service.state, SyncState.idle);
      expect(a.service.memberUuid, 'member-demo');
      expect(a.service.ledgerUuid, 'ledger-home');
      expect(a.service.pendingCount, 0);
      final aMembers = await activeMembers(a);
      expect(aMembers.map((m) => m.uuid).toSet(), {'member-demo', 'member-xiaotuan'});
      final aMe = await myMemberId(a);

      // 离线记 3 笔账（共 4 张图）。
      backend.online = false;
      await addTestBill(a, merchant: '早餐店', amountCents: 1200, attachmentCount: 1, memberId: aMe);
      await addTestBill(a, merchant: '便利店', amountCents: 2500, attachmentCount: 1, memberId: aMe);
      await addTestBill(a, merchant: '菜市场', amountCents: 3600, attachmentCount: 2, memberId: aMe);
      await a.service.syncNow();
      expect(a.service.state, SyncState.offline);
      expect(a.service.pendingCount, greaterThan(0));
      expect((await activeBills(a)).length, 3);

      backend.online = true;
      await a.service.syncNow();
      expect(a.service.state, SyncState.idle);
      expect(a.service.pendingCount, 0);
      final pushedBills = backend.recordsForTable('bills').where((r) => !r.isDeleted).toList();
      expect(pushedBills.length, 3);
      final aAttachments = await a.db.select(a.db.attachments).get();
      expect(aAttachments.length, 4);
      for (final att in aAttachments) {
        expect(backend.blobs.containsKey(att.sha256), isTrue, reason: '原图 blob 应已上传');
        expect(backend.blobs.containsKey('${att.sha256}#thumb'), isTrue, reason: '缩略图 blob 应已上传');
      }

      // B 首次登录并拉取。
      final b = await createTestDevice(backend, 'B');
      cleanupB = b;
      await b.service.login(
        serverUrl: _server,
        username: 'xiaotuan',
        password: 'tt-pass',
      );
      expect(b.service.loggedIn, isTrue);
      expect(b.service.state, SyncState.idle);
      expect(b.service.memberUuid, 'member-xiaotuan');
      expect(b.service.ledgerUuid, 'ledger-home');
      expect(b.service.pendingCount, 0);

      final bBills = await activeBills(b);
      expect(bBills.map((x) => x.merchant).toSet(), {'早餐店', '便利店', '菜市场'});
      expect(bBills.firstWhere((x) => x.merchant == '早餐店').amount, 1200);
      expect(bBills.firstWhere((x) => x.merchant == '便利店').amount, 2500);
      expect(bBills.firstWhere((x) => x.merchant == '菜市场').amount, 3600);

      // 成员映射：B 上是「小团」和「Demo」，小团为默认。
      final bMembers = await activeMembers(b);
      expect(bMembers.map((m) => m.uuid).toSet(), {'member-demo', 'member-xiaotuan'});
      final bMe = bMembers.firstWhere((m) => m.uuid == 'member-xiaotuan');
      final bOther = bMembers.firstWhere((m) => m.uuid == 'member-demo');
      expect(bMe.isDefault, isTrue);
      expect(bOther.isDefault, isFalse);
      expect(bBills.every((x) => x.memberId == bOther.id), isTrue, reason: 'A 记的账在 B 上应挂在 Demo 名下');

      // 分类按名称合并，没有重复。
      final bCats = await CategoryRepository(b.db).getCategories(includeHidden: true);
      expect(bCats.where((c) => c.name == '奶茶' && c.kind == CategoryKind.expense).length, 1);
      expect(bCats.length, 37);

      // 附件已同步；缩略图可读，原图按需下载（此时尚未下载）。
      final bAttRepo = AttachmentRepository(b.db);
      var thumbCount = 0;
      for (final bill in bBills) {
        final atts = await bAttRepo.getAttachments(AttachmentOwnerType.bill, bill.id);
        expect(atts, isNotEmpty);
        for (final att in atts) {
          final thumb = b.store.thumbFile(att.thumbPath);
          expect(thumb.existsSync(), isTrue, reason: '缩略图应已下载：${att.thumbPath}');
          expect(thumb.lengthSync(), greaterThan(0));
          expect(b.store.originalFile(att.originalPath).existsSync(), isFalse);
          thumbCount++;
        }
      }
      expect(thumbCount, 4);

      // 按需下载原图：全屏看图时触发。
      final firstAtt = (await bAttRepo.getAttachments(AttachmentOwnerType.bill, bBills.first.id)).first;
      await b.service.ensureOriginal(firstAtt);
      final original = b.store.originalFile(firstAtt.originalPath);
      expect(original.existsSync(), isTrue);
      expect(original.lengthSync(), greaterThan(0));
    } finally {
      await cleanupA?.dispose();
      await cleanupB?.dispose();
    }
  });

  test('验收 2：A、B 同改同一笔账单，后改的赢且两边一致', () async {
    final backend = FakeSyncBackend();
    TestDevice? cleanupA;
    TestDevice? cleanupB;
    try {
      final a = await createTestDevice(backend, 'A');
      cleanupA = a;
      await a.service.login(serverUrl: _server, username: 'demo', password: 'demo-pass');
      final b = await createTestDevice(backend, 'B');
      cleanupB = b;
      await b.service.login(serverUrl: _server, username: 'xiaotuan', password: 'tt-pass');
      await a.service.syncNow();

      final billId = await addTestBill(
        a,
        merchant: '冲突账单',
        amountCents: 1000,
        attachmentCount: 0,
        memberId: await myMemberId(a),
      );
      await a.service.syncNow();
      await b.service.syncNow();

      final aBill = (await a.db.select(a.db.bills).get()).firstWhere((x) => x.id == billId);
      final bBill = (await b.db.select(b.db.bills).get()).firstWhere((x) => x.uuid == aBill.uuid);
      expect(bBill.amount, 1000);

      backend.online = false;
      final base = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      await a.db.customStatement(
        'UPDATE bills SET amount = ?, note = ?, updated_at = ?, rev = rev + 1 WHERE uuid = ?',
        [2100, 'A 改的', base + 20, aBill.uuid],
      );
      await b.db.customStatement(
        'UPDATE bills SET amount = ?, note = ?, updated_at = ?, rev = rev + 1 WHERE uuid = ?',
        [2200, 'B 改的', base + 10, bBill.uuid],
      );
      expect(
        (await b.db.select(b.db.syncOutbox).get()).any((r) => r.rowUuid == aBill.uuid),
        isTrue,
        reason: '本地修改应进入待推送队列',
      );

      backend.online = true;
      await a.service.syncNow();
      expect(a.service.state, SyncState.idle);
      expect(a.service.lastError, isNull);
      await b.service.syncNow();
      expect(b.service.state, SyncState.idle);
      expect(b.service.lastError, isNull);
      expect(b.service.pendingCount, 0);

      final aFinal = (await a.db.select(a.db.bills).get()).firstWhere((x) => x.uuid == aBill.uuid);
      final bFinal = (await b.db.select(b.db.bills).get()).firstWhere((x) => x.uuid == aBill.uuid);
      expect(aFinal.amount, 2100);
      expect(aFinal.note, 'A 改的');
      expect(bFinal.amount, 2100);
      expect(bFinal.note, 'A 改的');
      expect(bFinal.rev, aFinal.rev);
      expect(bFinal.updatedAt.millisecondsSinceEpoch ~/ 1000, base + 20);

      // 再次同步保持幂等。
      await a.service.syncNow();
      await b.service.syncNow();
      expect(b.service.pendingCount, 0);
      expect(b.service.lastError, isNull);
    } finally {
      await cleanupA?.dispose();
      await cleanupB?.dispose();
    }
  });

  test('验收 3：A 删除账单，B 上账单、退款与附件一起消失', () async {
    final backend = FakeSyncBackend();
    TestDevice? cleanupA;
    TestDevice? cleanupB;
    try {
      final a = await createTestDevice(backend, 'A');
      cleanupA = a;
      await a.service.login(serverUrl: _server, username: 'demo', password: 'demo-pass');
      final b = await createTestDevice(backend, 'B');
      cleanupB = b;
      await b.service.login(serverUrl: _server, username: 'xiaotuan', password: 'tt-pass');
      await a.service.syncNow();

      final billId = await addTestBill(
        a,
        merchant: '要删的账单',
        amountCents: 5000,
        attachmentCount: 1,
        memberId: await myMemberId(a),
      );
      final refundId = await RefundRepository(a.db).addRefund(
        billId: billId,
        amountCents: 1000,
        occurredAt: DateTime(2026, 12, 18, 13),
        reason: '部分退款',
      );
      final bytes = File('assets/demo/demo_3.png').readAsBytesSync();
      final stored = await a.store.importBytes(
        Uint8List.fromList(bytes),
        extension: '.png',
        kind: 'refund',
      );
      final refAttRepo = AttachmentRepository(a.db);
      await refAttRepo.addAttachments(
        ownerType: AttachmentOwnerType.refund,
        ownerId: refundId,
        items: [
          NewAttachment(
            sha256: stored.sha256,
            originalPath: stored.originalPath,
            thumbPath: stored.thumbPath,
            width: stored.width,
            height: stored.height,
            kind: 'refund',
          ),
        ],
      );

      final aBillRow = (await a.db.select(a.db.bills).get()).firstWhere((x) => x.id == billId);
      final aRefundRow = (await a.db.select(a.db.refunds).get()).firstWhere((x) => x.id == refundId);
      final aBillAtts = await refAttRepo.getAttachments(AttachmentOwnerType.bill, billId);
      final aRefundAtts = await refAttRepo.getAttachments(AttachmentOwnerType.refund, refundId);
      expect(aBillAtts.length, 1);
      expect(aRefundAtts.length, 1);
      final attachmentUuids = {...aBillAtts.map((x) => x.uuid), ...aRefundAtts.map((x) => x.uuid)};

      await a.service.syncNow();
      expect(a.service.pendingCount, 0);
      await b.service.syncNow();

      // 删除前：B 上有账单、退款和两笔附件。
      final bBill = (await b.db.select(b.db.bills).get()).firstWhere((x) => x.uuid == aBillRow.uuid);
      expect(bBill.deletedAt, isNull);
      final bRefunds = await RefundRepository(b.db).getRefunds(bBill.id);
      expect(bRefunds.length, 1);
      final bAttRepo = AttachmentRepository(b.db);
      final bBillAtts = await bAttRepo.getAttachments(AttachmentOwnerType.bill, bBill.id);
      final bRefundAtts = await bAttRepo.getAttachments(AttachmentOwnerType.refund, bRefunds.single.id);
      expect(bBillAtts.length, 1);
      expect(bRefundAtts.length, 1);

      // A 软删除（级联退款与附件）→ 同步 → B 同步。
      await BillRepository(a.db).softDeleteBill(billId);
      await a.service.syncNow();
      expect(a.service.pendingCount, 0);
      await b.service.syncNow();
      expect(b.service.state, SyncState.idle);
      expect(b.service.pendingCount, 0);

      final bBillAfter = (await b.db.select(b.db.bills).get()).firstWhere((x) => x.uuid == aBillRow.uuid);
      expect(bBillAfter.deletedAt, isNotNull);
      final bRefundAfter = (await b.db.select(b.db.refunds).get()).firstWhere((x) => x.uuid == aRefundRow.uuid);
      expect(bRefundAfter.deletedAt, isNotNull);
      final bAttsAfter = await b.db.select(b.db.attachments).get();
      for (final uuid in attachmentUuids) {
        final row = bAttsAfter.firstWhere((x) => x.uuid == uuid);
        expect(row.deletedAt, isNotNull, reason: '附件 $uuid 应随账单一起删除');
      }
      expect((await activeBills(b)).any((x) => x.merchant == '要删的账单'), isFalse);
      expect(await RefundRepository(b.db).getRefunds(bBill.id), isEmpty);
      expect(await bAttRepo.getAttachments(AttachmentOwnerType.bill, bBill.id), isEmpty);
      expect(await bAttRepo.getAttachments(AttachmentOwnerType.refund, bRefunds.single.id), isEmpty);
    } finally {
      await cleanupA?.dispose();
      await cleanupB?.dispose();
    }
  });

  test('验收 4：离线照常记账并显示离线，恢复后自动补推；防抖/回前台触发，同一时刻只跑一个同步', () async {
    final backend = FakeSyncBackend();
    TestDevice? cleanupA;
    try {
      final a = await createTestDevice(
        backend,
        'auto',
        enableAutoTriggers: true,
        debounceDuration: const Duration(milliseconds: 60),
        periodicInterval: const Duration(minutes: 15),
        retryDelay: const Duration(milliseconds: 100),
      );
      cleanupA = a;
      await a.service.login(serverUrl: _server, username: 'demo', password: 'demo-pass');
      expect(a.service.state, SyncState.idle);
      expect(a.service.pendingCount, 0);

      final seenStates = <SyncState>{};
      a.service.addListener(() => seenStates.add(a.service.state));

      // 服务停掉：照常记账，防抖触发同步失败 → 离线，待推送保留。
      backend.online = false;
      final aMe = await myMemberId(a);
      await addTestBill(a, merchant: '离线记的账', amountCents: 1800, attachmentCount: 1, memberId: aMe);
      await waitUntil(() => seenStates.contains(SyncState.offline), reason: '应进入离线状态');
      expect(a.service.loggedIn, isTrue);
      expect((await activeBills(a)).map((x) => x.merchant), contains('离线记的账'));
      expect(await a.service.syncEngine.pendingCount(), greaterThan(0));
      expect(backend.recordsForTable('bills').any((r) => r.data['merchant'] == '离线记的账'), isFalse);

      // 服务恢复：后台重试自动补推。
      backend.online = true;
      await waitUntil(
        () =>
            a.service.state == SyncState.idle &&
            a.service.pendingCount == 0 &&
            backend.recordsForTable('bills').any((r) => r.data['merchant'] == '离线记的账'),
        reason: '恢复后应自动补推',
      );
      final att = (await a.db.select(a.db.attachments).get()).single;
      expect(backend.blobs.containsKey(att.sha256), isTrue);
      expect(backend.blobs.containsKey('${att.sha256}#thumb'), isTrue);

      await waitUntil(() => !a.service.syncing);

      // 暂停到后台：不自动同步。
      a.service.onAppPaused();
      await addTestBill(a, merchant: '暂停时记的账', amountCents: 2200, attachmentCount: 0, memberId: aMe);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(backend.recordsForTable('bills').any((r) => r.data['merchant'] == '暂停时记的账'), isFalse);

      // 回到前台：立即补同步。
      a.service.onAppResumed();
      await waitUntil(
        () => backend.recordsForTable('bills').any((r) => r.data['merchant'] == '暂停时记的账'),
        reason: '回前台后应立即同步',
      );
      await waitUntil(() => a.service.state == SyncState.idle && a.service.pendingCount == 0);
      await waitUntil(() => !a.service.syncing);

      // 同一时刻只跑一个同步：并发调用返回同一个 Future。
      final f1 = a.service.syncNow();
      final f2 = a.service.syncNow();
      expect(identical(f1, f2), isTrue);
      await f1;
      await f2;
      await waitUntil(() => !a.service.syncing);
      expect(a.service.state, SyncState.idle);
      expect(a.service.pendingCount, 0);
    } finally {
      await cleanupA?.dispose();
    }
  });

  test('服务器图片空间满了：账单照常同步，图片留在本机并说明；腾出空间后自动补传', () async {
    final backend = FakeSyncBackend();
    final a = await createTestDevice(backend, 'full');
    addTearDown(a.dispose);
    await a.service.login(serverUrl: _server, username: 'demo', password: 'demo-pass');
    final me = await myMemberId(a);

    backend.storageFull = true;
    await addTestBill(a, merchant: '带图的账', amountCents: 900, attachmentCount: 1, memberId: me);
    await a.service.syncNow();
    await waitUntil(() => !a.service.syncing && a.service.pendingCount == 0);
    final att = (await a.db.select(a.db.attachments).get()).single;
    expect(backend.recordsForTable('bills').any((r) => r.data['merchant'] == '带图的账'), isTrue, reason: '账单不受影响');
    expect(backend.blobs.containsKey(att.sha256), isFalse);
    expect(a.service.state, SyncState.idle, reason: '空间满不算同步失败');
    expect(a.service.lastError, contains('图片空间用完了'));
    expect(a.service.lastError, contains('2 张'), reason: '原图和缩略图各一张');

    // 还是满的：再同步一次提示还在，不会把待传的图忘掉。
    await a.service.syncNow();
    await waitUntil(() => !a.service.syncing);
    expect(a.service.lastError, contains('图片空间用完了'));

    backend.storageFull = false;
    await a.service.syncNow();
    await waitUntil(() => !a.service.syncing);
    expect(backend.blobs.containsKey(att.sha256), isTrue);
    expect(backend.blobs.containsKey('${att.sha256}#thumb'), isTrue);
    expect(a.service.lastError, isNull);
  });

  test('空间满以后断网、重启：补传清单还在，腾出空间后照样补传', () async {
    final backend = FakeSyncBackend();
    final a = await createTestDevice(backend, 'full-restart');
    addTearDown(a.dispose);
    await a.service.login(serverUrl: _server, username: 'demo', password: 'demo-pass');
    await syncUntilIdle(a);
    backend.storageFull = true;
    await addTestBill(a, merchant: '橙子的早饭', amountCents: 900, memberId: await myMemberId(a));
    await syncUntilIdle(a);
    final att = (await a.db.select(a.db.attachments).get()).single;

    // 又记一笔：推送出队了，下一步就断网，这一轮走不到结尾。
    await addTestBill(a, merchant: '团子的午饭', amountCents: 1200, memberId: await myMemberId(a));
    backend.afterPush = () => backend.online = false;
    await syncUntilIdle(a);
    expect(a.service.state, SyncState.offline);
    backend
      ..afterPush = null
      ..online = true
      ..storageFull = false;

    final again = SyncService(
      db: a.db,
      mediaStore: a.store,
      prefs: a.service.prefs,
      apiFactory: a.factory,
      enableAutoTriggers: false,
    );
    addTearDown(again.dispose);
    await again.init();
    await again.syncNow();
    expect(backend.blobs.keys, containsAll([att.sha256, '${att.sha256}#thumb']));
    expect(backend.blobs, hasLength(4));
    expect(again.lastError, isNull);
  });

  test('本机原图损坏：账单照常同步，不卡住；修好以后补传', () async {
    final backend = FakeSyncBackend();
    final a = await createTestDevice(backend, 'damaged');
    addTearDown(a.dispose);
    await a.service.login(serverUrl: _server, username: 'demo', password: 'demo-pass');
    await syncUntilIdle(a);
    await addTestBill(a, merchant: '橙子的早饭', amountCents: 900, memberId: await myMemberId(a));
    final att = (await a.db.select(a.db.attachments).get()).single;
    final original = a.store.originalFile(att.originalPath);
    final good = original.readAsBytesSync();
    original.writeAsBytesSync(good.sublist(1));

    await syncUntilIdle(a);
    expect(a.service.state, SyncState.idle);
    expect(a.service.pendingCount, 0);
    expect(backend.blobs.containsKey(att.sha256), isFalse);
    expect(a.service.lastError, contains('1 张图片在这台手机上的文件已损坏'));

    original.writeAsBytesSync(good);
    await syncUntilIdle(a);
    expect(backend.blobs.containsKey(att.sha256), isTrue);
    expect(a.service.lastError, isNull);
  });

  test('首次登录合并：本机账单、自制分类和标签按协议合并，成员映射正确', () async {
    final backend = FakeSyncBackend();
    TestDevice? cleanupA;
    TestDevice? cleanupB;
    try {
      final a = await createTestDevice(backend, 'A');
      cleanupA = a;
      await a.service.login(serverUrl: _server, username: 'demo', password: 'demo-pass');
      final aLedgerId = (await a.db.select(a.db.ledgers).get()).first.id;
      final remoteTagId = await TagRepository(a.db).createTag(ledgerId: aLedgerId, name: '下午茶');
      await a.service.syncNow();
      expect(a.service.pendingCount, 0);
      final remoteTag = (await a.db.select(a.db.tags).get()).firstWhere((t) => t.id == remoteTagId);
      final remoteMilkTea = (await a.db.select(a.db.categories).get()).firstWhere(
            (c) => c.name == '奶茶' && c.kind == CategoryKind.expense,
          );

      // B 在本机已有数据：两笔账单（我 / 她）、一个自制分类及账单、同名标签和独有标签。
      final b = await createTestDevice(backend, 'B');
      cleanupB = b;
      final bLedgerId = (await b.db.select(b.db.ledgers).get()).first.id;
      final bMembers = await activeMembers(b);
      expect(bMembers.length, 2);
      final bLocalMe = bMembers.firstWhere((m) => m.isDefault);
      final bLocalHer = bMembers.firstWhere((m) => !m.isDefault);

      final localBillId = await addTestBill(
        b,
        merchant: 'B 本机账',
        amountCents: 3300,
        attachmentCount: 1,
        memberId: bLocalMe.id,
      );
      final herBillId = await addTestBill(
        b,
        merchant: 'B 她的账',
        amountCents: 4400,
        attachmentCount: 0,
        memberId: bLocalHer.id,
      );
      final localCatId = await CategoryRepository(b.db).createCategory(
        ledgerId: bLedgerId,
        name: 'B 自制',
        kind: CategoryKind.expense,
        iconRef: 'other',
      );
      final customBillId = await BillRepository(b.db).createBill(
        ledgerId: bLedgerId,
        type: BillType.expense,
        amountCents: 1500,
        categoryId: localCatId,
        account: '微信支付',
        occurredAt: DateTime(2026, 12, 18, 9),
        note: '自定义分类',
        merchant: '小店',
        memberId: bLocalMe.id,
      );
      final tagRepo = TagRepository(b.db);
      final localTagId = await tagRepo.createTag(ledgerId: bLedgerId, name: '下午茶');
      final localOnlyTagId = await tagRepo.createTag(ledgerId: bLedgerId, name: '独有标签');
      await tagRepo.setTagsForBill(localBillId, [localTagId, localOnlyTagId]);

      await b.service.login(serverUrl: _server, username: 'xiaotuan', password: 'tt-pass');
      expect(b.service.loggedIn, isTrue);
      expect(b.service.memberUuid, 'member-xiaotuan');
      expect(b.service.ledgerUuid, 'ledger-home');
      expect(b.service.notice, isNull);
      expect(b.service.state, SyncState.idle);
      expect(b.service.pendingCount, 0);

      // 成员：旧「我 / 她」删掉，账单按默认/对方重新挂。
      final membersAfter = await activeMembers(b);
      expect(membersAfter.map((m) => m.uuid).toSet(), {'member-demo', 'member-xiaotuan'});
      final bMe = membersAfter.firstWhere((m) => m.uuid == 'member-xiaotuan');
      final bOther = membersAfter.firstWhere((m) => m.uuid == 'member-demo');
      expect(bMe.isDefault, isTrue);
      expect(bOther.isDefault, isFalse);
      expect(bMe.name, '小团');
      expect(bOther.name, 'Demo');

      final billsAfter = await activeBills(b);
      expect(billsAfter.length, 3);
      final mergedBill = billsAfter.firstWhere((x) => x.id == localBillId);
      final herBill = billsAfter.firstWhere((x) => x.id == herBillId);
      final customBill = billsAfter.firstWhere((x) => x.id == customBillId);
      expect(mergedBill.memberId, bMe.id);
      expect(customBill.memberId, bMe.id);
      expect(herBill.memberId, bOther.id);

      // 分类：同名分类对上远端的（uuid 为远端），本机重复项删除；自制分类保留。
      final catsAfter = await CategoryRepository(b.db).getCategories(includeHidden: true);
      final milkTeaCats =
          catsAfter.where((c) => c.name == '奶茶' && c.kind == CategoryKind.expense).toList();
      expect(milkTeaCats.length, 1);
      expect(milkTeaCats.single.uuid, remoteMilkTea.uuid);
      expect(mergedBill.categoryId, milkTeaCats.single.id);
      final customCat = catsAfter.firstWhere((c) => c.name == 'B 自制');
      expect(customCat.id, localCatId);
      expect(customBill.categoryId, customCat.id);
      expect(catsAfter.length, 38);

      // 标签：同名标签合并到远端，独有标签保留；关联重新指向。
      final tagsAfter = (await b.db.select(b.db.tags).get())
          .where((t) => t.deletedAt == null)
          .toList();
      final afternoonTea = tagsAfter.where((t) => t.name == '下午茶').toList();
      expect(afternoonTea.length, 1);
      expect(afternoonTea.single.uuid, remoteTag.uuid);
      final onlyTag = tagsAfter.firstWhere((t) => t.name == '独有标签');
      final links = (await b.db.select(b.db.billTags).get())
          .where((l) => l.deletedAt == null && l.billId == mergedBill.id)
          .toList();
      expect(links.map((l) => l.tagId).toSet(), {afternoonTea.single.id, onlyTag.id});

      // 本机来源数据已上传服务端，且没有重复分类 / 标签。
      final serverCats = backend
          .recordsForTable('categories')
          .where((r) => !r.isDeleted && r.data['name'] == 'B 自制')
          .toList();
      expect(serverCats.length, 1);
      expect(
        backend.recordsForTable('categories').where((r) => !r.isDeleted).length,
        38,
      );
      expect(
        backend.recordsForTable('tags').where((r) => !r.isDeleted && r.data['name'] == '下午茶').length,
        1,
      );
      expect(
        backend.recordsForTable('tags').where((r) => !r.isDeleted && r.data['name'] == '独有标签').length,
        1,
      );
      final serverBill = _serverRecord(backend, 'bills', mergedBill.uuid);
      expect(serverBill, isNotNull);
      expect(serverBill!.data['member_uuid'], 'member-xiaotuan');
      expect(serverBill.data['category_uuid'], remoteMilkTea.uuid);

      // A 拉取后能看到 B 的本机账单，成员与分类映射正确。
      await a.service.syncNow();
      expect(a.service.state, SyncState.idle);
      final aBills = await activeBills(a);
      final aSyncedBill = aBills.firstWhere((x) => x.merchant == 'B 本机账');
      final aHerBill = aBills.firstWhere((x) => x.merchant == 'B 她的账');
      final aMembers = await activeMembers(a);
      final aTuan = aMembers.firstWhere((m) => m.uuid == 'member-xiaotuan');
      final aDemo = aMembers.firstWhere((m) => m.uuid == 'member-demo');
      expect(aSyncedBill.memberId, aTuan.id);
      expect(aHerBill.memberId, aDemo.id);
      final aCats = await a.db.select(a.db.categories).get();
      final syncedCat = aCats.firstWhere((c) => c.id == aSyncedBill.categoryId);
      expect(syncedCat.name, '奶茶');
      expect(syncedCat.uuid, remoteMilkTea.uuid);
      final aTags = (await a.db.select(a.db.tags).get())
          .where((t) => t.deletedAt == null)
          .toList();
      final aAfternoon = aTags.where((t) => t.name == '下午茶').toList();
      expect(aAfternoon.length, 1);
      expect(aTags.any((t) => t.name == '独有标签'), isTrue);
      final aLinks = (await a.db.select(a.db.billTags).get())
          .where((l) => l.deletedAt == null && l.billId == aSyncedBill.id)
          .toList();
      expect(aLinks.map((l) => l.tagId), contains(aAfternoon.single.id));
      final aBillAtts = await AttachmentRepository(a.db)
          .getAttachments(AttachmentOwnerType.bill, aSyncedBill.id);
      expect(aBillAtts, isNotEmpty);
      expect(a.store.thumbFile(aBillAtts.first.thumbPath).existsSync(), isTrue);
    } finally {
      await cleanupA?.dispose();
      await cleanupB?.dispose();
    }
  });

  test('首次登录合并：对方成员还没建时先挂到自己名下，并给出提示', () async {
    final backend = FakeSyncBackend(seedDefaultUsers: false);
    backend.addUser(
      username: 'demo',
      password: 'demo-pass',
      display: 'Demo',
      memberUuid: 'member-demo',
      userUuid: 'user-demo',
    );
    TestDevice? cleanupA;
    try {
      final a = await createTestDevice(backend, 'solo');
      cleanupA = a;
      final localMembers = await activeMembers(a);
      final localMe = localMembers.firstWhere((m) => m.isDefault);
      final localHer = localMembers.firstWhere((m) => !m.isDefault);
      await addTestBill(a, merchant: '我记的', amountCents: 1000, attachmentCount: 0, memberId: localMe.id);
      await addTestBill(a, merchant: '她记的', amountCents: 2000, attachmentCount: 0, memberId: localHer.id);

      await a.service.login(serverUrl: _server, username: 'demo', password: 'demo-pass');
      expect(a.service.notice, isNotNull);
      expect(a.service.notice, contains('对方'));
      final membersAfter = await activeMembers(a);
      expect(membersAfter.map((m) => m.uuid).toSet(), {'member-demo'});
      final me = membersAfter.single;
      expect(me.name, 'Demo');
      expect(me.isDefault, isTrue);
      final bills = await activeBills(a);
      expect(bills.length, 2);
      expect(bills.every((b) => b.memberId == me.id), isTrue);
      final serverBills = backend.recordsForTable('bills').where((r) => !r.isDeleted).toList();
      expect(serverBills.length, 2);
      expect(serverBills.every((r) => r.data['member_uuid'] == 'member-demo'), isTrue);
    } finally {
      await cleanupA?.dispose();
    }
  });
}
