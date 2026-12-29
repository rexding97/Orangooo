// 真实服务端联调：设置 LEDGER_E2E_URL 时才运行，否则跳过。
//   LEDGER_E2E_URL=http://127.0.0.1:8080 LEDGER_E2E_PASS_A=… LEDGER_E2E_PASS_B=… \
//     flutter test test/sync_e2e_real_server_test.dart
// 手动端到端测试：服务端需预先创建两个测试用户且账本为空，通过环境变量提供地址与密码。
import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:chengtuan_ledger/data/backup/handoff_snapshot.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/ledger_lock.dart';
import 'package:chengtuan_ledger/sync/server_account.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/media/media_store.dart';
import 'package:chengtuan_ledger/data/repositories/attachment_repository.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/repositories/refund_repository.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
import 'package:chengtuan_ledger/sync/sync_api.dart';
import 'package:chengtuan_ledger/sync/sync_service.dart';

import 'p2p/p2p_test_helpers.dart' show MemorySecretStore;
import 'sync_test_helpers.dart'
    show AttachForTest, TestDevice, FakeSyncApiFactory, FakeSyncBackend, activeBills, myMemberId, addTestBill, activeMembers, syncUntilIdle;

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
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  test('本地交接演练：旧端离线退款和新图，目标登录后只恢复原账本', () => _restoreRoundTrip(handoff: true),
      skip: Platform.environment['LEDGER_HANDOFF_E2E'] != '1' ? '设置 LEDGER_HANDOFF_E2E=1 运行本机演练' : null,
      timeout: const Timeout(Duration(minutes: 3)));
  test('本地交接演练：旧端是 v0.6.7 及更早升上来的，没记过服务器代号', () => _restoreRoundTrip(handoff: true, noEpoch: true),
      skip: Platform.environment['LEDGER_HANDOFF_E2E'] != '1' ? '设置 LEDGER_HANDOFF_E2E=1 运行本机演练' : null,
      timeout: const Timeout(Duration(minutes: 2)));
  test('本地恢复演练：带图备份回退后两台旧客户端重连、补传退款和账单', _restoreRoundTrip,
      skip: Platform.environment['LEDGER_RESTORE_E2E'] != '1' ? '设置 LEDGER_RESTORE_E2E=1 运行本机演练' : null,
      timeout: const Timeout(Duration(minutes: 3)));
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

/// 只使用本次构建的临时服务和回环地址，不读取真实联调地址或用户数据目录。
Future<void> _restoreRoundTrip({bool handoff = false, bool noEpoch = false}) async {
  final dir = await Directory.systemTemp.createTemp('ledger_restore_');
  addTearDown(() => dir.delete(recursive: true));
  final binary = '${dir.path}/ledgerd';
  final build = await Process.run('go', ['build', '-o', binary, '.'], workingDirectory: '../server');
  expect(build.exitCode, 0, reason: '${build.stderr}');
  final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final port = socket.port;
  await socket.close();
  final address = '127.0.0.1:$port';
  final url = 'http://$address';
  const password = 'demo-password-123';
  Future<Process> start(List<String> args) => Process.start(
    binary, ['--data', 'live', ...args], workingDirectory: dir.path, includeParentEnvironment: false,
  );
  Future<void> command(List<String> args, {bool user = false}) async {
    final child = await start(args);
    if (user) child.stdin.writeln(password);
    await child.stdin.close();
    final stderr = child.stderr.transform(const SystemEncoding().decoder).join();
    await child.stdout.drain<void>();
    expect(await child.exitCode, 0, reason: await stderr);
  }
  for (final name in ['orange', 'tuan']) {
    await command(['user', 'add', '--username', name, '--display', name,
      '--ledger', 'home', '--password-stdin'], user: true);
  }
  Process? server;
  Future<void> stop() async {
    final child = server;
    if (child == null) return;
    child.kill();
    await child.exitCode.timeout(const Duration(seconds: 12));
    server = null;
  }
  addTearDown(stop);
  Future<void> serve() async {
    final child = server = await start(['serve', '--addr', address]);
    child.stdout.drain<void>();
    child.stderr.drain<void>();
    for (var i = 0; i < 100; i++) {
      try {
        (await Socket.connect(InternetAddress.loopbackIPv4, port)).destroy();
        return;
      } on SocketException {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    }
    fail('临时服务未就绪');
  }
  await serve();
  Future<TestDevice> login(String name, String user) async {
    final device = await _realDevice(name);
    addTearDown(device.dispose);
    await device.service.login(serverUrl: url, username: user, password: password);
    expect(device.service.loggedIn, isTrue, reason: device.service.lastError);
    return device;
  }
  final a = await login('a', 'orange');
  final b = await login('b', 'tuan');
  final id = await addTestBill(a, merchant: '早餐', amountCents: 1000, attachmentCount: 1, memberId: await myMemberId(a));
  Future<void> sync(TestDevice device) async {
    await syncUntilIdle(device);
    expect(device.service.state, SyncState.idle, reason: device.service.lastError);
  }
  await sync(a);
  await sync(b);
  if (handoff) await command(['backup', 'early']);
  final old = await a.service.syncEngine.metaGet('server_epoch');
  expect(old, isNotEmpty);
  if (handoff) {
    final shared = await addTestBill(a, merchant: '两边都改', amountCents: 100, memberId: await myMemberId(a));
    await sync(a);
    await sync(b);
    await stop();
    await _edit(a, (await activeBills(a)).firstWhere((x) => x.id == shared), 111, '旧手机改');
    // 更新时间只到秒，保证对端那次确实更晚。
    await Future<void>.delayed(const Duration(milliseconds: 2100));
    await _edit(b, (await activeBills(b)).firstWhere((x) => x.merchant == '两边都改'), 222, '对端改');
    await RefundRepository(a.db).addRefund(billId: id, amountCents: 234, occurredAt: DateTime(2026, 12, 25));
    await addTestBill(a, merchant: '离线车票', amountCents: 567, attachmentCount: 1, memberId: await myMemberId(a));
    if (noEpoch) await a.service.syncEngine.metaDelete('server_epoch');
    final work = Directory('${dir.path}/handoff');
    final summary = await HandoffSnapshot.export(a.db, a.store, work);
    expect(summary['pending'], greaterThan(0));
    final target = AppDatabase(NativeDatabase.memory(), deviceId: 'new-install');
    addTearDown(target.close);
    final store = MediaStore(Directory('${dir.path}/target'));
    await HandoffSnapshot.restore(target, store, work);
    SharedPreferences.setMockInitialValues({'device.id': target.deviceId});
    final prefs = await SharedPreferences.getInstance();
    final account = ServerAccount(prefs: prefs, secrets: MemorySecretStore(), apiFactory: const HttpSyncApiFactory());
    addTearDown(account.dispose);
    final service = SyncService(db: target, mediaStore: store, prefs: prefs,
        account: account, apiFactory: const HttpSyncApiFactory(), enableAutoTriggers: false);
    addTearDown(service.dispose);
    await service.engine.metaSet('handoff_device_id', a.db.deviceId);
    await service.engine.metaSet('handoff_pending', '1');
    await target.lock('等待交接');
    await service.init();
    expect(service.loggedIn, isFalse);
    await serve();
    await addTestBill(b, merchant: '对端新增', amountCents: 333, memberId: await myMemberId(b));
    await sync(b);
    await account.signIn(serverUrl: url, username: 'orange', password: password);
    expect(await service.resumeHandoff(), 1);
    final lost = (await target.select(target.conflictHistory).get()).single;
    expect((jsonDecode(lost.lostJson) as Map)['data'], containsPair('amount', 111));
    expect(await service.engine.metaGet('handoff_verified'), '1');
    expect(await service.engine.pendingCount(), 0);
    await target.unlock();
    await sync(b);
    for (final db in [target, b.db]) {
      final items = await BillRepository(db).getAllItems();
      expect(items.map((e) => e.netAmountCents), unorderedEquals([766, 567, 333, 222]));
      expect(await db.select(db.refunds).get(), hasLength(1));
    }
    final ticket = (await BillRepository(b.db).getAllItems()).singleWhere((e) => e.bill.amount == 567);
    await b.service.ensureOriginal(ticket.attachments.single);

    // 交接还没核对，服务器就从更早的备份恢复：同意之后才从头核对，本机有而服务器没有的都补回去。
    await stop();
    await command(['restore', 'early', '--force']);
    await serve();
    await service.engine.metaSet('handoff_pending', '1');
    await service.engine.metaDelete('handoff_verified');
    await service.engine.metaSet('handoff_device_id', a.db.deviceId);
    await target.lock('等待交接');
    final again = SyncService(db: target, mediaStore: store, prefs: prefs,
        account: account, apiFactory: const HttpSyncApiFactory(), enableAutoTriggers: false);
    addTearDown(again.dispose);
    // 备份之后的登录也跟着没了，先重新登录。
    await account.signIn(serverUrl: url, username: 'orange', password: password);
    await expectLater(again.resumeHandoff(), throwsA(isA<HandoffRestoredException>()));
    await again.resumeHandoff(acceptRestored: true);
    expect(await again.engine.pendingCount(), 0);
    final fresh = await login('fresh', 'orange');
    await sync(fresh);
    expect(
      (await BillRepository(fresh.db).getAllItems()).map((e) => e.netAmountCents),
      unorderedEquals([766, 567, 333, 222]),
    );
    expect(await fresh.db.select(fresh.db.refunds).get(), hasLength(1));
    return;
  }
  await command(['backup', 'snapshot']);
  await RefundRepository(a.db).addRefund(billId: id, amountCents: 300, occurredAt: DateTime(2026, 12, 19));
  await addTestBill(b, merchant: '车票', amountCents: 1201, attachmentCount: 1, memberId: await myMemberId(b));
  await sync(a);
  await sync(b);
  await sync(a);
  await stop();
  await command(['restore', 'snapshot', '--force']);
  await serve();
  for (var i = 0; i < 3; i++) {
    await sync(b);
    await sync(a);
  }
  // 空客户端从恢复后的服务端重拉，避免仅检查两份本地缓存。
  final c = await login('c', 'orange');
  for (final device in [a, b, c]) {
    await sync(device);
    final epoch = await device.service.syncEngine.metaGet('server_epoch');
    expect(epoch, isNotEmpty);
    expect(epoch, isNot(old));
    final entries = await BillRepository(device.db).getAllItems();
    expect(entries.map((e) => e.netAmountCents), unorderedEquals([700, 1201]));
    expect(await device.service.syncEngine.pendingCount(), 0);
    for (final e in entries) {
      final att = e.attachments.single;
      await device.service.ensureOriginal(att);
      expect(await MediaStore.hasDigest(device.store.originalFile(att.originalPath), att.sha256), isTrue);
    }
  }
}
