import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/p2p/p2p_contracts.dart' show ConflictState;
import 'package:chengtuan_ledger/sync/conflict_log.dart';
import 'package:chengtuan_ledger/sync/sync_engine.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:chengtuan_ledger/sync/server_account.dart';
import 'package:chengtuan_ledger/sync/sync_api.dart';
import 'package:chengtuan_ledger/sync/sync_models.dart';
import 'package:chengtuan_ledger/sync/sync_service.dart';

import 'p2p/p2p_test_helpers.dart' show MemorySecretStore;
import 'sync_test_helpers.dart';

class _Factory extends FakeSyncApiFactory {
  _Factory(super.backend);

  @override
  SyncApiClient create({required String baseUrl, String? token}) =>
      _Client(backend: backend, baseUrl: baseUrl, token: token);
}

SyncException? pullError;

class _Client extends FakeSyncApiClient implements HandoffApi {
  _Client({required super.backend, required super.baseUrl, super.token});

  HandoffScope get scope => (
    userUuid: 'user-demo',
    memberUuid: 'member-demo',
    ledgerUuid: backend.ledgerUuid,
    epoch: backend.epoch,
    maxSeq: backend.seq,
  );

  @override
  Future<({HandoffScope scope, PullResult page})> handoffPull(
    int since,
  ) async {
    if (pullError != null) throw pullError!;
    if (since > backend.seq) throw const SyncException('handoff_scope_changed', statusCode: 409);
    return (scope: scope, page: await pull(since: since));
  }

  @override
  Future<PushResult> handoffPush(
    HandoffScope expected,
    String deviceId,
    List<SyncRecord> records,
  ) {
    expect(expected, scope);
    expect(deviceId, 'device-new');
    // 和服务端一样：有一条不比服务器上的新，整批都不收。
    for (final r in records) {
      final old = backend.records[r.uuid]?.record;
      if (old == null) continue;
      var order = r.updatedAt.compareTo(old.updatedAt);
      if (order == 0) order = r.deviceId.compareTo(old.deviceId);
      if (order == 0) order = r.rev.compareTo(old.rev);
      if (order < 0) throw const SyncException('handoff_conflict', statusCode: 409);
    }
    return push(deviceId: deviceId, records: records);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const server = 'https://ledger.test';
  late TestDevice phone;
  late FakeSyncBackend backend;
  late ServerAccount account;
  late SyncService service;

  SyncService open() {
    final result = SyncService(
      db: phone.db,
      mediaStore: phone.store,
      prefs: phone.service.prefs,
      account: account,
      apiFactory: _Factory(backend),
      enableAutoTriggers: false,
    );
    addTearDown(result.dispose);
    return result;
  }

  setUp(() async {
    phone = await createTestDevice(FakeSyncBackend(), 'new');
    addTearDown(phone.dispose);
    final ledger = await phone.db.select(phone.db.ledgers).getSingle();
    backend = FakeSyncBackend(ledgerUuid: ledger.uuid)..seq = 5;
    account = ServerAccount(
      prefs: phone.service.prefs,
      secrets: MemorySecretStore(),
      apiFactory: _Factory(backend),
      deviceName: () async => 'new',
    );
    addTearDown(account.dispose);
    await account.signIn(
      serverUrl: server,
      username: 'demo',
      password: 'demo-pass',
    );
    await phone.db.customStatement('DELETE FROM sync_outbox');
    await phone.db.customStatement(
      "INSERT INTO sync_outbox(table_name,row_uuid) VALUES('bills','gone')",
    );
    await phone.db.customStatement(
      "INSERT INTO sync_tombstones(table_name,row_uuid,deleted_at) VALUES('bills','gone',1700000000000)",
    );
    for (final entry in {
      'handoff_pending': '1',
      'handoff_device_id': 'old',
      'sync_mode': 'server',
      'server_url': server,
      'user_uuid': 'user-demo',
      'member_uuid': 'member-demo',
      'ledger_uuid': ledger.uuid,
      'since_seq': '5',
      'server_epoch': backend.epoch,
    }.entries) {
      await phone.service.engine.metaSet(entry.key, entry.value);
    }
    service = open();
  });

  test('普通同步、错误账号、恢复过的服务器、回退游标均不能消费交接队列', () async {
    await service.init();
    await service.syncNow();
    expect(service.loggedIn, isFalse);
    expect(backend.pullCalls, 0);
    await account.signIn(
      serverUrl: server,
      username: 'xiaotuan',
      password: 'tt-pass',
    );
    await expectLater(service.resumeHandoff(), throwsA(isA<SyncException>()));
    expect(backend.pullCalls, 0);
    await account.signIn(
      serverUrl: server,
      username: 'demo',
      password: 'demo-pass',
    );
    backend.epoch = 'restored';
    await expectLater(service.resumeHandoff(), throwsA(isA<SyncException>()));
    backend
      ..epoch = 'epoch-1'
      ..seq = 4;
    await expectLater(service.resumeHandoff(), throwsA(isA<SyncException>()));
    expect(backend.pushCalls, 0);
    expect(await service.engine.pendingCount(), 1);
    expect(await service.engine.metaGet('token'), isNull);
    expect(service.handoffPending, isTrue);
  });

  test('v0.6.7 及更早的版本没记服务器代号：从头核对一遍后接回，待发修改不丢', () async {
    await addTestBill(phone, merchant: '早餐', amountCents: 500, attachmentCount: 0);
    final mine = (await SyncEngine(db: phone.db, mediaStore: phone.store, handoffDeviceId: 'old').pendingRecords())
        .firstWhere((r) => r.table == 'bills' && !r.isDeleted);
    // 进度之前、本机却没有的一笔：进度不可信时也要能补回来。
    backend.records['earlier'] = FakeStoredRecord(
      SyncRecord(
        table: 'bills', uuid: 'earlier', rev: 1, updatedAt: mine.updatedAt, deviceId: 'spouse',
        data: {...mine.data, 'merchant': '晚饭'},
      ),
      4,
    );
    backend.records['member-demo'] = FakeStoredRecord(backend.records['member-demo']!.record, 5);
    await service.engine.metaDelete('server_epoch');

    // 中途断网：代号已经记下，重试仍然从头核对。
    backend.afterPush = () => throw const SyncOfflineException();
    await expectLater(service.resumeHandoff(), throwsA(isA<SyncException>()));
    expect(service.handoffPending, isTrue);
    expect(await service.engine.pendingCount(), greaterThan(0));
    backend.afterPush = null;
    await service.stop();
    service = open();

    expect(await service.resumeHandoff(), 0);
    expect(service.handoffPending, isFalse);
    expect(await service.engine.metaGet('server_epoch'), backend.epoch);
    expect(await service.engine.pendingCount(), 0);
    expect(backend.records['gone']!.record.isDeleted, isTrue);
    expect(backend.records[mine.uuid]!.record.deviceId, 'old');
    final bills = await phone.db.select(phone.db.bills).get();
    expect({for (final b in bills) b.merchant}, {'早餐', '晚饭'});
  });

  test('没记代号、服务器进度又比本机少：仍要先问用户', () async {
    await service.engine.metaDelete('server_epoch');
    backend.seq = 4;
    backend.records['member-demo'] = FakeStoredRecord(backend.records['member-demo']!.record, 4);
    await expectLater(service.resumeHandoff(), throwsA(isA<HandoffRestoredException>()));
    expect(backend.pushCalls, 0);
    expect(await service.engine.pendingCount(), 1);
    await service.resumeHandoff(acceptRestored: true);
    expect(service.handoffPending, isFalse);
  });

  test('进度正好被清回起点就交接：当作从头开始', () async {
    backend.records['member-demo'] = FakeStoredRecord(backend.records['member-demo']!.record, 5);
    await service.engine.metaDelete('since_seq');
    await service.resumeHandoff();
    expect(service.handoffPending, isFalse);
    expect(service.since, backend.seq);
  });

  test('旧墓碑已送达但回执丢失，重启后以原版本重试，只产生一个序号', () async {
    backend.afterPush = () => throw const SyncOfflineException();
    await expectLater(service.resumeHandoff(), throwsA(isA<SyncException>()));
    expect(backend.records['gone']!.record.deviceId, 'old');
    expect(backend.records['gone']!.record.isDeleted, isTrue);
    expect(await service.engine.pendingCount(), 1);
    expect(service.since, 5);
    await service.stop();
    service = open();
    backend.afterPush = null;
    await service.resumeHandoff();
    expect(backend.seq, 6);
    expect(service.since, 6);
    expect(service.accessToken, account.credentials!.token);
    expect(await service.engine.metaGet('handoff_pending'), isNull);
    expect(await service.engine.metaGet('handoff_verified'), '1');
    expect(await service.engine.pendingCount(), 0);
    await addTestBill(
      phone,
      merchant: '早餐',
      amountCents: 500,
      attachmentCount: 0,
    );
    expect(
      (await service.engine.pendingRecords()).map((r) => r.deviceId),
      contains('device-new'),
    );
  });

  test('旧服务器不支持交接时禁止退回普通推送，登录过期保留队列', () async {
    final old = SyncService(
      db: phone.db,
      mediaStore: phone.store,
      prefs: phone.service.prefs,
      account: account,
      apiFactory: FakeSyncApiFactory(backend),
      enableAutoTriggers: false,
    );
    addTearDown(old.dispose);
    await expectLater(old.resumeHandoff(), throwsA(isA<SyncException>()));
    expect(backend.pullCalls, 0);
    backend.tokens.clear();
    await expectLater(service.resumeHandoff(), throwsA(isA<SyncException>()));
    expect(account.credentials, isNull);
    expect(backend.pushCalls, 0);
    expect(await service.engine.pendingCount(), 1);
    expect(await service.engine.metaGet('handoff_verified'), isNull);
  });

  test('区分服务器缺少交接接口和账本已不可访问，都保留队列', () async {
    addTearDown(() => pullError = null);
    for (final (code, text) in [
      ('服务器返回 404', '请先升级服务器'),
      ('ledger_not_found', '账号已退出'),
    ]) {
      pullError = SyncException(code, statusCode: 404);
      await expectLater(
        service.resumeHandoff(),
        throwsA(
          isA<SyncException>().having(
            (e) => e.message,
            'message',
            contains(text),
          ),
        ),
      );
      expect(await service.engine.pendingCount(), 1);
      expect(service.handoffPending, isTrue);
    }
  });

  test('待发原图在快照后损坏，保留账务和旧队列，修复后允许续传', () async {
    await addTestBill(phone, merchant: '早餐', amountCents: 500);
    final pending = await service.engine.pendingCount();
    final row = (await service.engine.pendingRecords()).firstWhere(
      (r) => r.table == 'attachments',
    );
    final data = await service.engine.attachmentRowByUuid(row.uuid);
    final file = phone.store.originalFile(data!['original_path'] as String);
    final bytes = await file.readAsBytes();
    await file.writeAsBytes([0]);
    await expectLater(service.resumeHandoff(), throwsA(isA<SyncException>()));
    expect(backend.pushCalls, 0);
    expect(await service.engine.pendingCount(), pending);
    await file.writeAsBytes(bytes);
    await service.resumeHandoff();
    expect(backend.records[row.uuid]!.record.deviceId, 'old');
    expect(await service.engine.pendingCount(), 0);
  });

  test('末批回执到达时服务器已恢复，不能清除本机墓碑和原游标', () async {
    backend.afterPush = () => backend.epoch = 'restored';
    await expectLater(service.resumeHandoff(), throwsA(isA<SyncException>()));
    expect(backend.pushCalls, 1);
    expect(await service.engine.pendingCount(), 1);
    expect((await service.engine.pendingRecords()).single.isDeleted, isTrue);
    expect(await service.engine.metaGet('since_seq'), '5');
    expect(await service.engine.metaGet('handoff_pending'), '1');
    expect(await service.engine.metaGet('handoff_verified'), isNull);
  });

  Future<List<SyncRecord>> pendingOld() =>
      SyncEngine(db: phone.db, mediaStore: phone.store, handoffDeviceId: 'old').pendingRecords();
  void remote(SyncRecord r) => backend.records[r.uuid] = FakeStoredRecord(r, ++backend.seq);
  SyncRecord change(SyncRecord r, {String? at, String device = 'spouse', int? rev, Map<String, dynamic>? data, bool deleted = false}) =>
      SyncRecord(
        table: r.table, uuid: r.uuid, rev: rev ?? r.rev, updatedAt: at ?? r.updatedAt, deviceId: device,
        deletedAt: deleted ? at ?? r.updatedAt : null, data: data ?? r.data,
      );
  const later = '2030-01-01T00:00:00.000Z';

  test('家人后来改过同一笔：采用较新的一版，自己的内容能在冲突记录里换回', () async {
    await addTestBill(phone, merchant: '早餐', amountCents: 500, attachmentCount: 0);
    await addTestBill(phone, merchant: '车票', amountCents: 700, attachmentCount: 0);
    final [breakfast, ticket] = [for (final r in await pendingOld()) if (r.table == 'bills' && !r.isDeleted) r];
    remote(change(breakfast, at: later, rev: 9, data: {...breakfast.data, 'amount': 900}));
    // 更早的一版不能盖掉本机的，也不算冲突。
    remote(change(ticket, at: '2020-01-01T00:00:00.000Z', data: {...ticket.data, 'amount': 1}));

    expect(await service.resumeHandoff(), 1);
    expect(service.handoffPending, isFalse);
    expect(await service.engine.pendingCount(), 0);
    final amounts = {for (final b in await phone.db.select(phone.db.bills).get()) b.merchant: b.amount};
    expect(amounts, {'早餐': 900, '车票': 700});
    expect(backend.records[breakfast.uuid]!.record.data['amount'], 900);
    expect(backend.records[ticket.uuid]!.record.data['amount'], 700);

    final log = LedgerConflicts(service.engine);
    addTearDown(log.dispose);
    await log.ready;
    final entry = log.conflicts.single;
    expect((entry.lost['amount'], entry.kept['amount'], entry.keptDeleted), (500, 900, false));
    await log.markConflictsSeen();
    expect(log.conflicts.single.state, ConflictState.seen);
    await log.restoreConflict(entry.id);
    expect(log.conflicts.single.state, ConflictState.restored);
    expect((await service.engine.pendingRecords()).single.data['amount'], 500);
  });

  test('家人已经删掉：本机的修改留档，可以恢复', () async {
    await addTestBill(phone, merchant: '早餐', amountCents: 500, attachmentCount: 0);
    final bill = (await pendingOld()).firstWhere((r) => r.table == 'bills' && !r.isDeleted);
    remote(change(bill, at: later, rev: 9, data: const {}, deleted: true));
    expect(await service.resumeHandoff(), 1);
    final log = LedgerConflicts(service.engine);
    addTearDown(log.dispose);
    await log.ready;
    expect(log.conflicts.single.keptDeleted, isTrue);
    await log.restoreConflict(log.conflicts.single.id);
    final row = (await phone.db.select(phone.db.bills).get()).single;
    expect((row.amount, row.deletedAt), (500, null));
  });

  test('两台手机各自生成的同一期账单只差设备：直接收敛，不留冲突', () async {
    await addTestBill(phone, merchant: '房租', amountCents: 3000, attachmentCount: 0);
    final bill = (await pendingOld()).firstWhere((r) => r.table == 'bills' && !r.isDeleted);
    remote(change(bill, data: {...bill.data, 'created_at': '2026-12-01T00:00:01.000Z'}));
    expect(await service.resumeHandoff(), 0);
    expect(backend.records[bill.uuid]!.record.deviceId, 'spouse');
    expect(await service.engine.pendingCount(), 0);
    expect(await phone.db.select(phone.db.conflictHistory).get(), isEmpty);
  });

  test('两边各建了同一项预算：按现有规则留编号小的，另一条的删除由普通同步送出', () async {
    final ledger = await phone.db.select(phone.db.ledgers).getSingle();
    final now = DateTime.now();
    await phone.db.into(phone.db.budgets).insert(
      BudgetsCompanion.insert(uuid: 'bbb-mine', ledgerId: ledger.id, amount: 100, createdAt: now, updatedAt: now),
    );
    final mine = (await pendingOld()).firstWhere((r) => r.table == 'budgets');
    remote(SyncRecord(table: 'budgets', uuid: 'aaa-theirs', rev: 1, updatedAt: mine.updatedAt, deviceId: 'spouse', data: mine.data));
    await service.resumeHandoff();
    expect(service.handoffPending, isFalse);
    final live = (await phone.db.select(phone.db.budgets).get()).where((b) => b.deletedAt == null);
    expect(live.single.uuid, 'aaa-theirs');
    await service.syncNow();
    expect(backend.records['bbb-mine']!.record.isDeleted, isTrue);
    expect(await service.engine.pendingCount(), 0);
  });

  test('服务器较新的版本落在本机进度之前：退回起点收全后收敛', () async {
    await addTestBill(phone, merchant: '早餐', amountCents: 500, attachmentCount: 0);
    final bill = (await pendingOld()).firstWhere((r) => r.table == 'bills' && !r.isDeleted);
    backend.records[bill.uuid] = FakeStoredRecord(change(bill, at: later, data: {...bill.data, 'amount': 900}), 3);
    backend.records['member-demo'] = FakeStoredRecord(backend.records['member-demo']!.record, 5);
    expect(await service.resumeHandoff(), 1);
    expect((await phone.db.select(phone.db.bills).get()).single.amount, 900);
    expect(service.since, backend.seq);
  });

  test('缺父记录的退款和平常同步一样丢弃，不会永远卡在只读', () async {
    remote(const SyncRecord(
      table: 'refunds', uuid: 'orphan', rev: 1, updatedAt: later, deviceId: 'spouse',
      data: {'bill_uuid': 'missing', 'amount': 1},
    ));
    await service.resumeHandoff();
    expect(service.handoffPending, isFalse);
    expect(await service.engine.metaGet('deferred_records'), isNull);
  });

  for (final sameEpoch in [false, true]) {
    test('服务器恢复过（${sameEpoch ? '只有进度变小' : '代号也变了'}）：用户同意前什么都不动，同意后两边补齐', () async {
      await addTestBill(phone, merchant: '早餐', amountCents: 500);
      await phone.db.customStatement("DELETE FROM sync_outbox WHERE table_name = 'bills' AND row_uuid <> 'gone'");
      // 这张图服务器上丢了，本机也只有缩略图：不能挡住恢复。
      final row = (await service.engine.pendingRecords()).firstWhere((r) => r.table == 'attachments');
      final data = await service.engine.attachmentRowByUuid(row.uuid);
      await phone.store.originalFile(data!['original_path'] as String).delete();
      remote(change(row, data: {...row.data, 'owner_uuid': 'nobody'}, at: '2020-01-01T00:00:00.000Z'));
      if (!sameEpoch) backend.epoch = 'restored';
      backend.seq = 4;
      backend.records[row.uuid] = FakeStoredRecord(backend.records[row.uuid]!.record, 4);
      final before = await service.engine.pendingCount();
      await expectLater(service.resumeHandoff(), throwsA(isA<HandoffRestoredException>()));
      expect(backend.pushCalls, 0);
      expect(await service.engine.pendingCount(), before);
      expect(await service.engine.metaGet('since_seq'), '5');

      // 同意之后推送途中断网，再来一次也不用重新同意。
      backend.afterPush = () => throw const SyncOfflineException();
      await expectLater(service.resumeHandoff(acceptRestored: true), throwsA(isA<SyncException>()));
      backend.afterPush = null;
      await service.stop();
      service = open();
      await service.resumeHandoff();
      expect(service.handoffPending, isFalse);
      expect(await service.engine.pendingCount(), 0);
      expect(backend.recordsForTable('bills').where((r) => r.data['merchant'] == '早餐'), hasLength(1));
      expect(backend.records['gone']!.record.isDeleted, isTrue);
      expect(await service.engine.metaGet('server_epoch'), backend.epoch);
      expect(await service.engine.metaGet('handoff_rebased'), isNull);
    });
  }
}
