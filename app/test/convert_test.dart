import 'dart:io';

import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/write_marks.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_contracts.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/sync/convert/auto_backup.dart';
import 'package:chengtuan_ledger/sync/convert/convert_contracts.dart';
import 'package:chengtuan_ledger/sync/convert/ledger_converter.dart';
import 'package:chengtuan_ledger/sync/convert/ledger_switch.dart';
import 'package:chengtuan_ledger/sync/sync_engine.dart';
import 'package:chengtuan_ledger/sync/sync_models.dart';
import 'package:chengtuan_ledger/sync/sync_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'convert_test_helpers.dart';

const _url = 'http://127.0.0.1:1';

void main() {
  late ConvertServer server;
  late Phone phone;
  late FakeP2pPort port;
  ServerTarget? made;
  ServerTarget serverTarget() => made ??= server.target('demo');

  DriftLedgerConverter converter([Phone? on]) =>
      DriftLedgerConverter(manager: (on ?? phone).manager, p2p: port, apiFactory: server);

  /// 收集步骤；出错就抛出。
  Future<List<ConvertStep>> run(
    LedgerMode to, {
    ServerTarget? target,
    bool acceptMissing = false,
    Future<void> Function(ConvertProgress)? onStep,
  }) async {
    final steps = <ConvertStep>[];
    final id = phone.manager.active.localId;
    await for (final s in converter().convert(id, to, server: target, acceptMissing: acceptMissing)) {
      if (steps.lastOrNull != s.step) steps.add(s.step);
      await onStep?.call(s);
    }
    await phone.ready();
    return steps;
  }

  Future<void> startAs(LedgerMode mode) async {
    made = null;
    server = ConvertServer()..account('demo');
    port = FakeP2pPort();
    phone = await Phone.boot(server);
    if (mode == LedgerMode.server) {
      await phone.service.login(serverUrl: _url, username: 'demo', password: 'pass');
    }
    await fillLedger(phone);
    if (mode == LedgerMode.server) {
      await phone.service.syncNow();
      expect(phone.service.state, SyncState.idle, reason: phone.service.lastError);
    }
    if (mode == LedgerMode.p2p) {
      await run(LedgerMode.p2p);
      server.calls.clear();
      port.calls.clear();
    }
    expect(phone.ledger.mode, mode);
  }

  tearDown(() => phone.dispose());

  /// 业务内容，不含同步方式相关的编号。
  Future<List<String>> bills() async => [
    for (final r in await phone.db
        .customSelect(
          'SELECT b.uuid, b.amount, b.merchant, b.deleted_at IS NULL AS live, m.name AS who, '
          'c.uuid AS cat, (SELECT COUNT(*) FROM attachments a WHERE a.owner_id = b.id) AS pics '
          'FROM bills b LEFT JOIN members m ON m.id = b.member_id '
          'LEFT JOIN categories c ON c.id = b.category_id ORDER BY b.uuid',
        )
        .get())
      '${r.data}',
  ];

  void noSecret() {
    for (final f in phone.root.listSync(recursive: true).whereType<File>()) {
      if (!f.path.contains('.sqlite')) continue;
      expect(
        String.fromCharCodes(f.readAsBytesSync()).contains('tok-secret'),
        isFalse,
        reason: '${p.basename(f.path)} 里还有登录口令',
      );
    }
  }

  Future<void> writable() async {
    await BillRepository(phone.db).createBill(
      ledgerId: 1,
      type: (await phone.db.select(phone.db.bills).get()).first.type,
      amountCents: 1,
      occurredAt: DateTime(2026, 12, 9),
    );
  }

  group('完整流程', () {
    test('仅本机 → 直连', () async {
      await startAs(LedgerMode.local);
      final before = await bills();
      final steps = await run(LedgerMode.p2p);
      expect(steps, [ConvertStep.backup, ConvertStep.prepare, ConvertStep.switchOver, ConvertStep.done]);
      expect(phone.ledger.mode, LedgerMode.p2p);
      expect(phone.ledger.state, LedgerState.ready);
      expect(await bills(), before);
      final meta = await metaOf(phone.db);
      final me = (await phone.db.select(phone.db.members).get()).firstWhere((m) => m.isDefault);
      expect(meta['p2p_member_uuid'], me.uuid);
      expect(meta.keys.where((k) => k.startsWith('convert_')), isEmpty);
      expect((await phone.db.select(phone.db.aiRules).get()).single.ownerUsername, me.uuid);
      expect((phone.manager.active.backend as FakeP2pBackend).starts, 1);
      expect(AutoBackup.directory(phone.manager.active).listSync().single.path, endsWith('.zip'));
      expect(await phone.db.select(phone.db.syncOutbox).get(), isEmpty);
      await writable();
      await phone.restart();
      expect(phone.ledger.mode, LedgerMode.p2p);
    });

    test('服务器 → 直连：先推完、补齐原图、清掉口令，服务器上的账本不动', () async {
      await startAs(LedgerMode.server);
      final media = phone.manager.active.mediaStore;
      final pic = (await phone.db.select(phone.db.attachments).get()).first;
      media.originalFile(pic.originalPath).deleteSync();
      await writable();
      final me = phone.service.memberUuid;
      final before = await bills();
      final plan = await converter().plan('main', LedgerMode.p2p);
      expect((plan.missingOriginals, plan.pendingCount, plan.imageCount), (1, 1, 2));

      await run(LedgerMode.p2p);
      expect(phone.ledger.mode, LedgerMode.p2p);
      expect(await bills(), before);
      expect(media.originalFile(pic.originalPath).existsSync(), isTrue);
      final book = server.books.values.single;
      expect(book.recordsForTable('bills'), hasLength(5));
      final meta = await metaOf(phone.db);
      expect(meta['p2p_member_uuid'], me);
      for (final k in ['token', 'username', 'member_uuid', 'ledger_uuid', 'since_seq']) {
        expect(meta.containsKey(k), isFalse, reason: k);
      }
      expect((await phone.db.select(phone.db.aiRules).get()).single.ownerUsername, me);
      noSecret();
      await writable();
    });

    test('服务器 → 仅本机：清掉口令，之后改动不再上传', () async {
      await startAs(LedgerMode.server);
      final before = await bills();
      await run(LedgerMode.local);
      expect(phone.ledger.mode, LedgerMode.local);
      expect(await bills(), before);
      expect((await phone.db.select(phone.db.aiRules).get()).single.ownerUsername, '');
      noSecret();
      await phone.restart();
      noSecret();
      expect(phone.ledger.mode, LedgerMode.local);
      server.calls.clear();
      await writable();
      expect(server.calls, isEmpty);
    });

    test('直连 → 仅本机：转好之后才移出名单', () async {
      await startAs(LedgerMode.p2p);
      final before = await bills();
      final old = phone.manager.active.backend as FakeP2pBackend;
      LedgerMode? modeAtLeave;
      port.onCall = (c) async {
        if (c == 'leave') modeAtLeave = LedgerMode.values.byName((await metaOf(phone.db))['sync_mode']!);
      };
      final steps = await run(LedgerMode.local);
      expect(steps.last, ConvertStep.done);
      expect(port.calls, ['syncAll', 'leave']);
      expect(modeAtLeave, LedgerMode.local);
      expect(old.stops, greaterThan(0));
      expect(phone.ledger.mode, LedgerMode.local);
      expect(await bills(), before);
      final meta = await metaOf(phone.db);
      expect(meta.keys.where((k) => k.startsWith('p2p_') || k.startsWith('convert_')), isEmpty);
      expect(await phone.db.select(phone.db.rowVersions).get(), isEmpty);
      expect((await phone.db.select(phone.db.aiRules).get()).single.ownerUsername, '');
      noSecret();
      await writable();
    });

    for (final other in [false, true]) {
      test('直连 → 服务器（${other ? '另一个' : '原来的'}账号）：全部上传、换编号、通知其他设备', () async {
        await startAs(LedgerMode.p2p);
        final original = server.books.values.single;
        if (other) server.account('fresh', book: '新人的账本');
        final untouched = original.recordMap().toString();
        final before = await bills();
        final me = (await metaOf(phone.db))['p2p_member_uuid']!;
        server.pageSize = 7;
        final steps = await run(
          LedgerMode.server,
          target: server.target(other ? 'fresh' : 'demo'),
        );
        expect(steps, ConvertStep.values);
        expect(phone.ledger.mode, LedgerMode.server);
        expect(phone.ledger.name, '新家');
        expect(await bills(), before);

        final book = server.books.values.last;
        final user = other ? 'fresh' : 'demo';
        final mine = book.members[user]!;
        final meta = await metaOf(phone.db);
        expect(meta['member_uuid'], mine);
        expect(meta['ledger_uuid'], book.ledgerUuid);
        expect(phone.ledger.ledgerUuid, book.ledgerUuid);
        expect(meta.keys.where((k) => k.startsWith('p2p_') || k.startsWith('convert_')), isEmpty);
        expect(port.calls, ['syncAll', 'moved $_url ${book.ledgerUuid} CODE-${book.ledgerUuid}']);
        final records = book.recordMap().cast<String, SyncRecord>();
        expect(records[me]!.isDeleted, isTrue);
        expect(records[me]!.data['replaced_by'], mine);
        expect(records.values.where((r) => r.table == 'bills'), hasLength(4));
        expect(records.values.where((r) => r.data['member_uuid'] == me), isEmpty);
        expect(records.values.where((r) => r.data['member_uuid'] == mine), isNotEmpty);
        expect(records['ai-rule-1']!.data['owner_username'], user);
        expect(book.blobs, hasLength(4));
        expect(original.recordMap().toString(), untouched);
        final my = (await phone.db.select(phone.db.members).get()).firstWhere((m) => m.isDefault);
        expect(my.uuid, mine);

        // 接着正常同步：不重复上传，也不重复下载。
        await phone.service.syncNow();
        expect(phone.service.state, SyncState.idle, reason: phone.service.lastError);
        expect(phone.service.pendingCount, 0);
        await writable();
        await phone.service.syncNow();
        expect(book.recordsForTable('bills'), hasLength(5));
        expect(await phone.db.select(phone.db.rowVersions).get(), isEmpty);
        await phone.restart();
        expect(phone.ledger.mode, LedgerMode.server);
      });
    }

    test('上传途中其他设备又改了：补传后再切换，不丢', () async {
      await startAs(LedgerMode.p2p);
      var changed = false;
      server.onCall = (c) async {
        if (c != 'share' || changed) return;
        changed = true;
        // 直接改库模拟收到对方的改动，会产生新版本。
        await phone.db.transaction(() async {
          await phone.db.customStatement("INSERT INTO sync_meta VALUES ('lock_bypass', '1')");
          await phone.db.customStatement(
            "UPDATE bills SET merchant = '对方改的', updated_at = updated_at + 9999999, rev = rev + 1 "
            "WHERE merchant = '店0'",
          );
          await phone.db.customStatement("DELETE FROM sync_meta WHERE key = 'lock_bypass'");
        });
      };
      await run(LedgerMode.server, target: serverTarget());
      expect(changed, isTrue);
      final up = server.books.values.last.recordsForTable('bills').map((r) => r.data['merchant']);
      expect(up, contains('对方改的'));
      expect(up, isNot(contains('店0')));
      expect((await phone.db.select(phone.db.bills).get()).map((b) => b.merchant), contains('对方改的'));
    });

    test('转一圈回到直连，内容不变', () async {
      await startAs(LedgerMode.local);
      final before = await bills();
      await run(LedgerMode.p2p);
      await run(LedgerMode.server, target: serverTarget());
      await run(LedgerMode.p2p);
      await run(LedgerMode.local);
      expect(await bills(), before);
      expect((await phone.db.select(phone.db.aiRules).get()).single.ownerUsername, '');
      noSecret();
      // 自动备份只留最近两份。
      expect(AutoBackup.directory(phone.manager.active).listSync(), hasLength(2));
    });
  });

  group('坏掉的原图', () {
    /// 把第一张图的原图截断，返回它的记录、文件和坏内容。
    Future<(Attachment, File, List<int>)> truncate() async {
      final pic = (await phone.db.select(phone.db.attachments).get()).first;
      final file = phone.manager.active.mediaStore.originalFile(pic.originalPath);
      final bad = file.readAsBytesSync().sublist(0, 100);
      file.writeAsBytesSync(bad);
      return (pic, file, bad);
    }

    Matcher refusal() => throwsA(
      isA<ConvertException>()
          .having((e) => e.message, 'message', allOf(contains('1 张图片的文件坏了'), contains('只保留缩略图')))
          .having((e) => e.damagedImages, 'damagedImages', 1),
    );

    test('直连 → 服务器：取不到完好的要先确认，确认后跳过坏图转完，坏文件不动', () async {
      await startAs(LedgerMode.p2p);
      final (pic, file, bad) = await truncate();
      // 估算只看文件在不在。
      expect((await converter().plan('main', LedgerMode.server)).missingOriginals, 0);
      final target = serverTarget();
      await expectLater(run(LedgerMode.server, target: target), refusal());
      expect((phone.ledger.mode, phone.ledger.state), (LedgerMode.p2p, LedgerState.ready));
      expect(server.books, hasLength(1));

      await run(LedgerMode.server, target: target, acceptMissing: true);
      expect(phone.ledger.mode, LedgerMode.server);
      expect(file.readAsBytesSync(), bad);
      final blobs = server.books.values.last.blobs;
      expect(blobs.containsKey(pic.sha256), isFalse);
      expect(blobs.containsKey('${pic.sha256}#thumb'), isTrue);
      expect(blobs, hasLength(3));
    });

    test('直连 → 服务器：别的设备有完好的，取回来换上再传', () async {
      await startAs(LedgerMode.p2p);
      final (pic, file, _) = await truncate();
      phone.originals[pic.sha256] = photo;
      await run(LedgerMode.server, target: serverTarget());
      expect(file.readAsBytesSync(), photo);
      expect(server.books.values.last.blobs[pic.sha256], photo);
    });

    for (final to in [LedgerMode.local, LedgerMode.p2p]) {
      test('服务器 → ${to.name}：趁还连着服务器换回完好的', () async {
        await startAs(LedgerMode.server);
        final (_, file, _) = await truncate();
        await run(to);
        expect(file.readAsBytesSync(), photo);
      });

      test('服务器 → ${to.name}：服务器上也没有，确认后才转，坏文件不动', () async {
        await startAs(LedgerMode.server);
        final (pic, file, bad) = await truncate();
        server.books.values.single.blobs.remove(pic.sha256);
        await expectLater(run(to), refusal());
        expect(phone.ledger.mode, LedgerMode.server);
        expect(file.readAsBytesSync(), bad);
        await run(to, acceptMissing: true);
        expect(phone.ledger.mode, to);
        expect(file.readAsBytesSync(), bad);
      });
    }

    test('仅本机 → 服务器（直接上传）：坏图跳过并说明，账单照常传', () async {
      await startAs(LedgerMode.local);
      final (pic, file, bad) = await truncate();
      await phone.service.login(serverUrl: _url, username: 'demo', password: 'pass');
      expect(phone.service.state, SyncState.idle);
      expect(phone.service.pendingCount, 0);
      expect(phone.service.lastError, contains('已损坏'));
      final book = server.books.values.single;
      expect(book.recordsForTable('bills'), isNotEmpty);
      expect(book.blobs.containsKey(pic.sha256), isFalse);
      expect(file.readAsBytesSync(), bad);
    });
  });

  group('不能开始', () {
    test('参数不对、已归档、有设备没同步、缺原图', () async {
      await startAs(LedgerMode.p2p);
      Future<void> refused(Future<Object?> f, String text) =>
          expectLater(f, throwsA(isA<ConvertException>().having((e) => e.message, 'm', contains(text))));
      await refused(run(LedgerMode.p2p), '已经是');
      await refused(run(LedgerMode.server), '请先登录账号');
      port.unsynced = ['客厅平板'];
      expect((await converter().plan('main', LedgerMode.local)).unsyncedDevices, ['客厅平板']);
      await refused(run(LedgerMode.local), '客厅平板');
      expect(phone.ledger.state, LedgerState.ready);
      port.unsynced = const [];
      final pic = (await phone.db.select(phone.db.attachments).get()).first;
      final file = phone.manager.active.mediaStore.originalFile(pic.originalPath)..deleteSync();
      await refused(run(LedgerMode.local), '1 张图片');
      // 对方给的图不对，不能收。
      phone.originals[pic.sha256] = photo2.sublist(1);
      await refused(run(LedgerMode.local), '1 张图片');
      expect(file.existsSync(), isFalse);
      await run(LedgerMode.local, acceptMissing: true);
      await phone.manager.setState('main', LedgerState.archived);
      await refused(run(LedgerMode.p2p), '不能转化');
      await phone.manager.setState('main', LedgerState.ready);
      await refused(run(LedgerMode.server, target: serverTarget()), '直接上传');
    });

    test('备份做不成就不开始', () async {
      await startAs(LedgerMode.local);
      final before = await dumpLedger(phone.db);
      final dir = AutoBackup.directory(phone.manager.active);
      File(dir.path).writeAsStringSync('占位');
      await expectLater(
        run(LedgerMode.p2p),
        throwsA(isA<ConvertException>().having((e) => e.message, 'm', contains('备份'))),
      );
      expect(await dumpLedger(phone.db), before);
      expect((phone.ledger.mode, phone.ledger.state), (LedgerMode.local, LedgerState.ready));
      await writable();
    });
  });

  group('失败与被杀', () {
    final directions = [
      (LedgerMode.local, LedgerMode.p2p),
      (LedgerMode.server, LedgerMode.p2p),
      (LedgerMode.server, LedgerMode.local),
      (LedgerMode.p2p, LedgerMode.local),
      (LedgerMode.p2p, LedgerMode.server),
    ];

    for (final (from, to) in directions) {
      ServerTarget? target() => to == LedgerMode.server ? serverTarget() : null;

      test('${from.name} → ${to.name}：任何一次请求失败，都和原来一样', () async {
        await startAs(from);
        final before = await dumpLedger(phone.db, lenient: true);
        Future<void> unchanged(String at) async {
          expect(await dumpLedger(phone.db, lenient: true), before, reason: at);
          expect((phone.ledger.mode, phone.ledger.state), (from, LedgerState.ready), reason: at);
        }

        // 第 n 次对外请求失败。
        var failures = 0;
        for (var n = 1; n < 200; n++) {
          final books = server.books.length;
          var count = 0;
          Future<void> hook(String c) async {
            if (c == 'leave' || c.startsWith('moved')) return;
            // 失败后的清理照常进行。
            if (++count == n) throw const SyncOfflineException('192.168.1.2 连不上');
          }

          server.onCall = hook;
          port.onCall = hook;
          Object? error;
          try {
            await run(to, target: target());
          } catch (e) {
            error = e;
          }
          server.onCall = null;
          port.onCall = null;
          // 请求没有那么多次，这回真的转成了。
          if (error == null) break;
          failures++;
          expect(error, isA<ConvertException>(), reason: '第 $n 次');
          expect('$error', isNot(contains('192.168')));
          await unchanged('第 $n 次请求失败');
          expect(server.books.length, books, reason: '第 $n 次请求失败后留下了空账本');
          expect(server.active['demo'], server.books.keys.first);
        }
        expect(phone.ledger.mode, to);
        expect(failures, from == LedgerMode.local ? 0 : greaterThan(0));
      });

      test('${from.name} → ${to.name}：切换的事务失败，回到原来', () async {
        await startAs(from);
        final before = await dumpLedger(phone.db, lenient: true);
        await phone.db.customStatement(
          'CREATE TRIGGER boom BEFORE INSERT ON sync_meta '
          "WHEN NEW.key = 'convert_done' BEGIN SELECT RAISE(ABORT, 'boom'); END",
        );
        await expectLater(run(to, target: target()), throwsA(isA<ConvertException>()));
        await phone.db.customStatement('DROP TRIGGER boom');
        expect(await dumpLedger(phone.db, lenient: true), before);
        expect((phone.ledger.mode, phone.ledger.state), (from, LedgerState.ready));
        expect(server.books, hasLength(1));
        // 修好之后能接着转。
        await run(to, target: target());
        expect(phone.ledger.mode, to);
      });

      test('${from.name} → ${to.name}：任何时刻被杀，重启后要么没变要么已转好', () async {
        await startAs(from);
        final before = await dumpLedger(phone.db, lenient: true);
        final content = await bills();
        final frozen = <(String, Directory)>[];
        Future<void> hook(String at) async => frozen.add((at, phone.freeze()));
        server.onCall = hook;
        port.onCall = hook;
        await run(to, target: target(), onStep: (s) => hook(s.step.name));
        server.onCall = null;
        port.onCall = null;
        final done = phone;
        var kept = 0, switched = 0;
        try {
          for (final (at, dir) in frozen) {
            phone = await Phone.boot(server, root: dir);
            final converting = phone.ledger.state == LedgerState.converting;
            if (converting) {
              await expectLater(writable(), throwsA(anything), reason: at);
              // 服务器上可能多出来的空账本要说出来。
              Object? error;
              try {
                await converter().abandon('main');
              } catch (e) {
                error = e;
              }
              if (error != null) expect('$error', contains('服务器上留下了'));
              expect(phone.ledger.state, LedgerState.ready, reason: at);
              expect(phone.ledger.mode, from, reason: at);
              expect(await dumpLedger(phone.db, lenient: true), before, reason: at);
              kept++;
            } else {
              if (phone.ledger.mode == to) switched++;
              expect(await bills(), content, reason: at);
            }
            await writable();
            await phone.manager.close();
          }
        } finally {
          phone = done;
          for (final (_, dir) in frozen) {
            if (dir.existsSync()) dir.deleteSync(recursive: true);
          }
        }
        expect(kept, greaterThan(1));
        expect(switched, greaterThan(0));
      }, timeout: const Timeout(Duration(minutes: 3)));
    }

    test('空账本删不掉时说清楚，原来的账本不动', () async {
      await startAs(LedgerMode.p2p);
      var broken = false;
      server.onCall = (c) async {
        if (c == 'push') broken = true;
        if (broken) throw const SyncOfflineException();
      };
      await expectLater(
        run(LedgerMode.server, target: serverTarget()),
        throwsA(isA<ConvertException>().having((e) => e.message, 'm', contains('「新家」'))),
      );
      expect(phone.ledger.mode, LedgerMode.p2p);
    });

    test('服务器悄悄改了内容，核对不通过就不切换', () async {
      await startAs(LedgerMode.p2p);
      var puts = 0;
      server.onCall = (c) async {
        if (c != 'put' || puts++ > 0) return;
        final book = server.books.values.last;
        final bill = book.records.values.firstWhere((r) => r.record.table == 'bills');
        bill.record = SyncRecord.fromJson({
          ...bill.record.toJson(),
          'data': {...bill.record.data, 'amount': 1},
        });
      };
      await expectLater(
        run(LedgerMode.server, target: serverTarget()),
        throwsA(isA<ConvertException>().having((e) => e.message, 'm', contains('对不上'))),
      );
      expect(phone.ledger.mode, LedgerMode.p2p);
      expect(server.books, hasLength(1));
    });

    test('界面中途不听了，也会做完', () async {
      await startAs(LedgerMode.local);
      final c = converter();
      await c.convert('main', LedgerMode.p2p).first;
      await expectLater(c.abandon('main'), throwsA(isA<ConvertException>()));
      while (phone.ledger.state != LedgerState.ready || phone.ledger.mode != LedgerMode.p2p) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    });
  });

  group('换新版后接不回原来的同步', () {
    Future<void> freeze() async {
      final id = phone.manager.active.localId;
      final engine = SyncEngine(db: phone.db, mediaStore: phone.manager.active.mediaStore);
      await engine.metaDelete('token');
      await engine.metaSet('handoff_device_id', 'old');
      await engine.metaSet('handoff_pending', '1');
      await phone.manager.setState(id, LedgerState.handoff);
    }

    for (final mode in [LedgerMode.server, LedgerMode.p2p]) {
      test('${mode.name} → 仅本机：内容不变、恢复可写，和原来那本互不影响', () async {
        await startAs(mode);
        final category = (await phone.db.select(phone.db.categories).get()).first;
        await BillRepository(phone.db).createBill(
          ledgerId: (await phone.db.select(phone.db.ledgers).get()).single.id,
          type: BillType.expense, amountCents: 77, categoryId: category.id,
          occurredAt: DateTime(2026, 12, 20), merchant: '还没同步的',
        );
        final id = phone.manager.active.localId;
        final uuid = phone.ledger.ledgerUuid;
        final before = await bills();
        server.calls.clear();
        await freeze();
        await expectLater(phone.manager.deleteLocal(id), throwsStateError);
        await expectLater(phone.manager.setState(id, LedgerState.ready), throwsStateError);

        await converter().releaseHandoff(id);
        await phone.ready();
        for (final restarted in [false, true]) {
          if (restarted) await phone.restart();
          expect(phone.ledger.mode, LedgerMode.local);
          expect(phone.ledger.state, LedgerState.ready);
          expect(phone.ledger.ledgerUuid, isNot(uuid));
          expect(await bills(), before);
          final meta = await metaOf(phone.db);
          for (final k in ['token', 'server_url', 'handoff_pending', 'handoff_device_id', 'p2p_member_uuid']) {
            expect(meta[k], isNull, reason: k);
          }
        }
        expect((await phone.db.select(phone.db.aiRules).get()).single.ownerUsername, '');
        expect(await phone.db.select(phone.db.rowVersions).get(), isEmpty);
        await phone.manager.rename(id, '留在本机');
        expect(server.calls, isEmpty, reason: '全程不碰服务器');
        // 原来那本还能重新下载或加入。
        final again = await phone.manager.create(name: '重新下载', mode: mode, ledgerUuid: uuid);
        expect(again.ledgerUuid, uuid);
      });

      test('${mode.name}：切换完、还没登记就被杀，重启后直接可用', () async {
        await startAs(mode);
        await freeze();
        await LedgerSwitch(phone.manager.active).releaseHandoff(oldOwners: const []);
        await phone.restart();
        expect((phone.ledger.mode, phone.ledger.state), (LedgerMode.local, LedgerState.ready));
        await phone.manager.rename(phone.manager.active.localId, '可以改');
      });
    }

    test('切换失败时仍是等待核对，内容不变', () async {
      await startAs(LedgerMode.server);
      await freeze();
      final id = phone.manager.active.localId;
      await phone.db.customStatement(
        "CREATE TEMP TRIGGER boom BEFORE UPDATE OF uuid ON main.ledgers BEGIN SELECT RAISE(ABORT, 'boom'); END",
      );
      final before = await dumpLedger(phone.db);
      await expectLater(converter().releaseHandoff(id), throwsA(isA<ConvertException>()));
      expect(phone.ledger.state, LedgerState.handoff);
      expect(await dumpLedger(phone.db), before);
    });
  });

  group('扫码加入时本机已有这本账', () {
    /// 加入途中对方的数据进来了。
    Future<void> received() => phone.db.applyingRemote(() async {
      await phone.db.customStatement("UPDATE bills SET merchant = '对方的', rev = rev + 1");
      await phone.db.customStatement('DELETE FROM bill_tags');
      await phone.db.customStatement("DELETE FROM recurring_rules WHERE uuid = 'rule-1'");
      await phone.db.customStatement("INSERT INTO p2p_devices VALUES ('d', 'k', 'n', 'm', 'active', NULL, NULL, NULL)");
    });

    for (final from in [LedgerMode.local, LedgerMode.server]) {
      test('${from.name}：成功后是直连，失败或被杀都退回原样', () async {
        await startAs(from);
        if (from == LedgerMode.server) await writable();
        final content = await bills();
        var before = await dumpLedger(phone.db, lenient: true);
        final join = await converter().prepareExisting('main');
        if (from == LedgerMode.server) {
          // 没上传的先推完。
          expect(server.books.values.single.recordsForTable('bills'), hasLength(5));
          before = {...before, 'sync_outbox': []};
        }
        expect(phone.manager.active.backend, isA<FakeP2pBackend>());
        expect((phone.ledger.mode, phone.ledger.state), (LedgerMode.p2p, LedgerState.converting));
        await expectLater(writable(), throwsA(anything));
        await received();

        final dir = phone.freeze();
        final alive = phone;
        phone = await Phone.boot(server, root: dir);
        expect(phone.ledger.state, LedgerState.converting);
        await converter().abandon('main');
        expect(await dumpLedger(phone.db, lenient: true), before);
        expect((phone.ledger.mode, phone.ledger.state), (from, LedgerState.ready));
        await writable();
        await phone.dispose();
        phone = alive;

        await join.rollback();
        await phone.ready();
        expect(await dumpLedger(phone.db, lenient: true), before);
        expect((phone.ledger.mode, phone.ledger.state), (from, LedgerState.ready));
        expect(await bills(), content);
        if (from == LedgerMode.server) {
          await phone.service.syncNow();
          expect(phone.service.state, SyncState.idle);
        }

        final again = await converter().prepareExisting('main');
        await received();
        await phone.manager.setState('main', LedgerState.ready);
        await again.commit();
        await again.rollback();
        expect(phone.ledger.mode, LedgerMode.p2p);
        expect((await phone.db.select(phone.db.bills).get()).first.merchant, '对方的');
        expect((await metaOf(phone.db)).keys.where((k) => k.startsWith('convert_')), isEmpty);
        noSecret();
        await writable();
      });
    }

    test('服务器连不上就拒绝，账本不变', () async {
      await startAs(LedgerMode.server);
      await writable();
      final before = await dumpLedger(phone.db, lenient: true);
      server.onCall = (_) async => throw const SyncOfflineException();
      await expectLater(
        converter().prepareExisting('main'),
        throwsA(isA<ConvertException>().having((e) => e.message, 'm', contains('同步'))),
      );
      expect(await dumpLedger(phone.db, lenient: true), before);
      expect((phone.ledger.mode, phone.ledger.state), (LedgerMode.server, LedgerState.ready));
    });
  });
}
