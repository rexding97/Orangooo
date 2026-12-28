import 'dart:io';

import 'package:chengtuan_ledger/data/backup/ledger_migration.dart';
import 'package:chengtuan_ledger/data/backup/legacy_import.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/write_marks.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_contracts.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/repositories/refund_repository.dart';
import 'package:chengtuan_ledger/sync/server_account.dart';
import 'package:chengtuan_ledger/sync/sync_models.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../test/convert_test_helpers.dart';
import '../test/ledger_test_storage.dart';
import '../test/p2p/p2p_test_helpers.dart' show MemorySecretStore;

const _url = 'http://127.0.0.1:1';

class _Book extends ServerBook {
  _Book(super.uuid, super.name);
  final starts = <int>[];
  bool loseReply = false;

  @override
  PushResult push(List<SyncRecord> incoming) {
    final reply = super.push(incoming);
    if (loseReply) {
      loseReply = false;
      throw const SyncOfflineException('服务器已写入，回执丢失');
    }
    return reply;
  }

  @override
  PullResult pull({required int since, int limit = 500}) {
    starts.add(since);
    return super.pull(since: since, limit: limit);
  }
}

// 实验夹具。仅复制本测试生成的单本、同构数据，不读取用户文件或登录凭据。
// 刻意沿用现有同步引擎，观察缺少交接保护时的行为。
Future<Phone> _simulateCopy(Phone source) async {
  final root = await Directory.systemTemp.createTemp('handoff_');
  addTearDown(() => root.delete(recursive: true));
  final storage = TestStorage(root);
  final db = AppDatabase(storage.openDatabase('tuantuan_ledger'), deviceId: 'a-new');
  try {
    const filter = " WHERE key IN ('sync_mode','server_url','user_uuid','username',"
        "'member_uuid','ledger_uuid','ledger_name','since_seq','server_epoch')";
    final snapshot = await source.db.transaction(() async => {
      for (final table in [...AppDatabase.syncTables, 'sync_tombstones', 'sync_outbox', 'sync_meta'])
        table: await source.db.customSelect(
          'SELECT * FROM $table${table == 'sync_meta' ? filter : ''}',
        ).get(),
    });
    await db.applyingRemote(() async {
      await db.customStatement('PRAGMA defer_foreign_keys = ON');
      for (final entry in snapshot.entries) {
        for (final row in entry.value) {
          final fields = row.data.keys.join(',');
          final params = List.filled(row.data.length, '?').join(',');
          await db.customStatement(
            'INSERT INTO ${entry.key} ($fields) VALUES ($params)', row.data.values.toList(),
          );
        }
      }
    });
    expect(await db.customSelect('PRAGMA foreign_key_check').get(), isEmpty);
    final media = source.manager.active.mediaStore;
    for (final a in await db.select(db.attachments).get()) {
      for (final path in [a.originalPath, a.thumbPath]) {
        final file = File('${media.rootDir.path}/$path');
        if (!await file.exists()) continue;
        final copy = File('${storage.support.path}/$path');
        await copy.parent.create(recursive: true);
        await file.copy(copy.path);
      }
    }
  } finally {
    await db.close();
  }
  // ignore: invalid_use_of_visible_for_testing_member
  SharedPreferences.setMockInitialValues({'device.id': 'a-new'});
  final prefs = await SharedPreferences.getInstance();
  final phone = Phone(root, prefs, source.server);
  phone.account = ServerAccount(prefs: prefs, secrets: MemorySecretStore(), apiFactory: source.server);
  await phone.account!.load();
  await phone.open();
  addTearDown(() => phone.manager.close());
  await phone.ready();
  return phone;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late ConvertServer server;
  late _Book book;
  late Phone old;
  late int since;
  late String deleted;

  Future<void> signIn(Phone phone, [String user = 'demo']) async {
    await phone.account!.signIn(serverUrl: _url, username: user, password: 'pass');
    await phone.restart();
  }

  setUp(() async {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    server = ConvertServer()..account('guest');
    final initial = server.account('demo');
    book = _Book(initial.ledgerUuid, initial.ledgerName)..addMember('demo', 'demo');
    server.books[book.ledgerUuid] = book;
    old = await Phone.boot(server, device: 'z-old', originals: {});
    addTearDown(old.dispose);
    await old.service.login(serverUrl: _url, username: 'demo', password: 'pass');
    await fillLedger(old);
    await old.service.syncNow();
    expect(await old.service.engine.pendingCount(), 0);
    since = int.parse((await metaOf(old.db))['since_seq']!);
    expect(since, greaterThan(0));
    final bills = await old.db.select(old.db.bills).get();
    await RefundRepository(old.db).addRefund(
      billId: bills.singleWhere((b) => b.amount == 1000).id,
      amountCents: 234, occurredAt: DateTime(2026, 12, 25),
    );
    deleted = bills.singleWhere((b) => b.amount == 1002).uuid;
    await (old.db.delete(old.db.bills)..where((b) => b.uuid.equals(deleted))).go();
    expect(await old.service.engine.pendingCount(), 2);
    book.starts.clear();
    server.calls.clear();
  });

  Future<Attachment> removeOriginal() async {
    final a = (await old.db.select(old.db.attachments).get()).first;
    expect(book.blobs, contains(a.sha256));
    await old.manager.active.mediaStore.originalFile(a.originalPath).delete();
    expect(await old.manager.active.mediaStore.thumbFile(a.thumbPath).exists(), isTrue);
    return a;
  }

  test('H01 旧格式只在缺原图时尝试取图，断网仍能导入本机副本', () async {
    final exporter = LedgerMigrationService(
      manager: old.manager, prefs: old.prefs, sourcePackage: 'cn.rexding.tuantuan',
    );
    final zip = File('${old.root.path}/handoff.zip');
    await exporter.exportTo(zip);
    expect(server.calls, isEmpty);
    await removeOriginal();
    server.onCall = (_) async => throw const SyncOfflineException('断网');
    await exporter.exportTo(zip);
    expect(server.calls, ['get']);
    final preview = await LegacyImport.preview(zip);
    expect(preview.entries.single.missing, 1);
    final target = await Phone.boot(server, device: 'a-new');
    addTearDown(target.dispose);
    final result = await preview.restore(target.manager);
    final copy = result.imported.single;
    final db = (await target.manager.open(copy.localId)).db;
    expect(copy.mode, LedgerMode.local);
    expect((await db.select(db.ledgers).getSingle()).uuid, isNot(book.ledgerUuid));
    expect(await db.select(db.syncOutbox).get(), isEmpty);
    expect(await db.select(db.syncTombstones).get(), isEmpty);
    expect((await metaOf(db))['since_seq'], isNull);
    expect((await db.select(db.bills).get()).length, 2);
    expect((await db.select(db.refunds).get()).length, 1);
    expect(server.calls, ['get']);
  });

  test('H02 单本实验在离线重启后保留退款和删除，同账号从原游标续传', () async {
    final missing = await removeOriginal();
    final next = await _simulateCopy(old);
    await next.restart();
    expect(next.ledger.mode, LedgerMode.server);
    expect(next.service.loggedIn, isFalse);
    final meta = await metaOf(next.db);
    expect(meta['token'], isNull);
    expect(meta['ledger_uuid'], book.ledgerUuid);
    expect(meta['server_epoch'], book.epoch);
    expect(meta['since_seq'], '$since');
    expect(await next.service.engine.pendingCount(), 2);
    expect((await next.db.select(next.db.syncTombstones).getSingle()).rowUuid, deleted);
    final items = await BillRepository(next.db).getAllItems();
    expect(items.singleWhere((i) => i.bill.amount == 1000).netAmountCents, 766);
    final media = next.manager.active.mediaStore;
    expect(await media.thumbFile(missing.thumbPath).exists(), isTrue);
    expect(await media.originalFile(missing.originalPath).exists(), isFalse);
    final saved = (await next.db.select(next.db.attachments).get()).singleWhere((a) => a.sha256 != missing.sha256);
    expect(await media.originalFile(saved.originalPath).readAsBytes(), book.blobs[saved.sha256]);
    expect(server.calls, isEmpty);

    book.addMember('other-device', '橙子');
    await signIn(next, 'guest');
    await next.service.syncNow();
    expect(next.service.loggedIn, isFalse);
    expect(server.calls, ['login']);
    expect(await next.service.engine.pendingCount(), 2);
    await signIn(next);
    await next.service.syncNow();
    expect(book.starts.first, since);
    expect(book.starts, everyElement(greaterThanOrEqualTo(since)));
    expect(await next.service.engine.pendingCount(), 0);
    expect((await next.db.select(next.db.members).get()).map((m) => m.uuid), contains(book.members['other-device']));
    expect(book.records[deleted]!.record.isDeleted, isTrue);
    final seq = book.seq;
    await next.service.syncNow();
    expect(book.seq, seq);
    expect(book.records.values.where((r) => r.record.table == 'refunds'), hasLength(1));
    expect(server.calls.where((c) => c == 'push'), hasLength(1));
    expect(server.calls, isNot(contains('get')));
    await next.service.ensureOriginal(missing);
    expect(server.calls.where((c) => c == 'get'), hasLength(1));
    expect(await media.originalFile(missing.originalPath).readAsBytes(), book.blobs[missing.sha256]);
  });

  test('H03 模拟服务器恢复，记录现有同步首次推送和回到零游标的次序', () async {
    final next = await _simulateCopy(old);
    book.restore(book.snapshot());
    expect((await metaOf(next.db))['server_epoch'], isNot(book.epoch));
    await signIn(next);
    final startsAtPush = <int>[];
    server.onCall = (call) async {
      if (call == 'push') startsAtPush.addAll(book.starts);
    };
    await next.service.syncNow();
    expect(startsAtPush, [since]);
    expect(book.starts, contains(0));
    expect((await metaOf(next.db))['server_epoch'], book.epoch);
  });

  test('H04 同一条待发删除与对端同刻冲突，换设备编号会改变胜方', () async {
    // 让删除正好落在整秒，对端在同一秒修改账单。
    await old.db.customStatement('UPDATE sync_tombstones SET deleted_at = (deleted_at / 1000) * 1000');
    final next = await _simulateCopy(old);
    Future<SyncRecord> deletion(Phone phone) async =>
        (await phone.service.engine.pendingRecords()).singleWhere((r) => r.uuid == deleted);
    final before = await deletion(old);
    final after = await deletion(next);
    expect(before.deviceId, 'z-old');
    expect(after.deviceId, 'a-new');
    expect(after.toJson(), {...before.toJson(), 'device_id': 'a-new'});
    final rival = SyncRecord(
      table: 'bills', uuid: deleted, updatedAt: before.updatedAt,
      deviceId: 'm-peer', rev: 2, data: book.records[deleted]!.record.data,
    );
    bool wins(SyncRecord pending) {
      final control = ServerBook('control', '对照')..push([rival]);
      return control.push([pending]).accepted.contains(deleted);
    }
    expect(wins(before), isTrue);
    expect(wins(after), isFalse);
    // 对照组只保留这条历史操作的来源，不改变新机设备身份。
    final frozen = SyncRecord.fromJson(before.toJson());
    expect(wins(frozen), isTrue);
    expect(next.db.deviceId, 'a-new');
    // 仅在传输时替换来源也不够，当前出队逻辑会重新编码并核对整条记录。
    await next.service.engine.clearPushed([frozen]);
    expect(await next.service.engine.pendingCount(), 2);
    await next.service.engine.clearPushed([after]);
    expect(await next.service.engine.pendingCount(), 1);
  });

  test('H05 旧端已上传却没收到回执，交接后重试不重复退款', () async {
    book.loseReply = true;
    await old.service.syncNow();
    expect(await old.service.engine.pendingCount(), 2);
    expect(book.records[deleted]!.record.isDeleted, isTrue);
    expect(book.records.values.where((r) => r.record.table == 'refunds'), hasLength(1));
    final seq = book.seq;
    final next = await _simulateCopy(old);
    await signIn(next);
    await next.service.syncNow();
    await next.restart();
    expect(server.calls.where((c) => c == 'push'), hasLength(2));
    expect(book.seq, seq);
    expect(await next.service.engine.pendingCount(), 0);
    expect(await next.db.select(next.db.refunds).get(), hasLength(1));
    final items = await BillRepository(next.db).getAllItems();
    expect(items.singleWhere((i) => i.bill.amount == 1000).netAmountCents, 766);
    expect(items.any((i) => i.bill.uuid == deleted), isFalse);
  });

  test('H06 旧格式直连账本只向模拟对端取图，离线缺图仍可预览', () async {
    final local = await old.manager.create(name: '同行', mode: LedgerMode.p2p);
    await old.manager.activate(local.localId);
    await fillLedger(old);
    final a = (await old.db.select(old.db.attachments).get()).first;
    final file = old.manager.active.mediaStore.originalFile(a.originalPath);
    final bytes = await file.readAsBytes();
    await file.delete();
    final exporter = LedgerMigrationService(
      manager: old.manager, prefs: old.prefs, sourcePackage: 'cn.rexding.tuantuan',
    );
    final zip = File('${old.root.path}/mixed.zip');
    Future<int> missing() async {
      await exporter.exportTo(zip);
      final preview = await LegacyImport.preview(zip);
      return preview.entries.singleWhere((e) => e.mode == 'p2p').missing;
    }
    expect(await missing(), 1);
    old.originals[a.sha256] = bytes;
    expect(await missing(), 0);
    expect(server.calls, isEmpty);
  });
}
