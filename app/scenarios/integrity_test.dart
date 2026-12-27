import 'dart:io';

import 'package:chengtuan_ledger/core/utils/money.dart';
import 'package:chengtuan_ledger/data/backup/ledger_backup.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_contracts.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_manager.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
import 'package:chengtuan_ledger/sync/sync_backend.dart';
import 'package:crypto/crypto.dart';
import 'package:drift/native.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../test/ledger_test_storage.dart';
import 'fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tmp;
  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('integrity_');
    addTearDown(() => tmp.delete(recursive: true));
  });
  for (final (input, expected) in <(String, int?)>[
    ('0.01', 1),
    ('92233720368547758.07', 0x7fffffffffffffff),
    ('92233720368547758.08', null),
    ('184467440737095516.17', null),
    ('99999999999999999999', null),
  ]) {
    test('A06 金额转分应精确或拒绝 $input', () {
      expect(parseYuanToCents(input), expected);
    });
  }
  for (final stage in ['staging', 'transaction', 'directories']) {
    test('D03 覆盖恢复在 $stage 失败应保留旧账', () async {
      final source = await ScenarioPhone.create(tmp, 'source');
      final target = await ScenarioPhone.create(tmp, 'target');
      final sha = await source.bill('source', 222);
      await target.bill('target', 111);
      final zip = File('${tmp.path}/backup.zip');
      await LedgerBackupService(
        db: source.db,
        mediaStore: source.store,
      ).exportTo(zip);
      final db = target.db;
      if (stage == 'transaction') {
        await db.customStatement(
          """CREATE TRIGGER fail_bill BEFORE INSERT ON bills BEGIN SELECT RAISE(ABORT,'simulated write failure'); END""",
        );
      }
      if (stage == 'directories') {
        final icons = target.store.iconsDir;
        await icons.rename('${icons.path}.saved');
        File(icons.path).createSync();
      }
      final restore = LedgerBackupService(db: db, mediaStore: target.store);
      await expectLater(
        restore.importFile(
          zip,
          onProgress: (done, total) {
            if (stage == 'staging') {
              throw const FileSystemException('simulated interruption');
            }
          },
        ),
        throwsA(
          stage == 'transaction'
              ? predicate(
                  (e) => e.toString().contains('simulated write failure'),
                )
              : isA<FileSystemException>(),
        ),
      );
      expect(
        Directory('${target.store.rootDir.path}/media-restoring').existsSync(),
        isFalse,
      );
      final merged = target.store.originalFile(
        'media/originals/${sha.substring(0, 2)}/$sha.jpg',
      );
      debugPrint('D03 stage=$stage merged=${merged.existsSync()}');
      if (stage != 'directories') {
        final old = (await db.select(db.attachments).get()).single;
        expect(
          sha256
              .convert(
                await target.store.originalFile(old.originalPath).readAsBytes(),
              )
              .toString(),
          old.sha256,
        );
      }
      expect((await db.select(db.bills).get()).single.amount, 111);
    });
  }
  for (final sameLength in [false, true]) {
    test('D04 再次导入原图可修复损坏的同名文件，等长=$sameLength', () async {
      final store = (await ScenarioPhone.create(tmp, 'media')).store;
      final bytes = await File('assets/demo/demo_1.png').readAsBytes();
      final stored = await store.importBytes(bytes, extension: '.png');
      final file = store.originalFile(stored.originalPath);
      final damaged = await file.readAsBytes();
      damaged[0] ^= 1;
      await file.writeAsBytes(sameLength ? damaged : damaged.sublist(0, 12));
      final again = await store.importBytes(bytes, extension: '.png');
      expect(again.sha256, stored.sha256);
      expect(
        sha256
            .convert(await store.originalFile(again.originalPath).readAsBytes())
            .toString(),
        stored.sha256,
      );
    });
  }
  test('D05 备份报告原图齐全时换库恢复不应发现坏图', () async {
    final source = await ScenarioPhone.create(tmp, 'src');
    final target = await ScenarioPhone.create(tmp, 'dst');
    await source.bill('receipt', 100);
    final ref = (await source.db.select(source.db.attachments).get()).single;
    final original = source.store.originalFile(ref.originalPath);
    final bytes = await original.readAsBytes();
    bytes[0] ^= 1;
    await original.writeAsBytes(bytes);
    final zip = File('${tmp.path}/manual.zip');
    final exported = await LedgerBackupService(
      db: source.db,
      mediaStore: source.store,
    ).exportTo(zip);
    final result = await LedgerBackupService(
      db: target.db,
      mediaStore: target.store,
    ).importFile(zip);
    debugPrint(
      'D05 missing=${exported.missingOriginals} damaged=${result.damagedImages}',
    );
    if (exported.missingOriginals == 0) {
      expect(result.damagedImages, 0);
    }
  });
  test('M02 v13 部分建表后重开，补齐触发器并清除中断标记', () async {
    final file = File('${tmp.path}/old.sqlite');
    AppDatabase open() =>
        AppDatabase(NativeDatabase(file), deviceId: 'migration');
    final old = open();
    try {
      await seedIfNeeded(old);
      await old.customStatement('DROP TRIGGER trg_p2p_bills_insert');
      await old.customStatement('DROP TABLE p2p_deferred');
      await old.customStatement(
        "INSERT OR REPLACE INTO sync_meta(key,value) VALUES ('applying_remote','1'),('stamp_origin','1'),('sync_mode','p2p')",
      );
      await old.customStatement('PRAGMA user_version=13');
    } finally {
      await old.close();
    }
    final db = open();
    addTearDown(db.close);
    expect(await db.select(db.p2pDeferred).get(), isEmpty);
    expect(
      await db
          .customSelect(
            "SELECT * FROM sync_meta WHERE key IN ('applying_remote','stamp_origin')",
          )
          .get(),
      isEmpty,
    );
    await db.customStatement("""INSERT INTO bills(uuid,ledger_id,type,amount,occurred_at,created_at,updated_at,device_id)
 VALUES ('after',1,'expense',100,1700000000,1700000000,1700000000,'test')""");
    expect(
      await db
          .customSelect(
            "SELECT * FROM row_versions WHERE row_uuid='after' AND seq>0",
          )
          .get(),
      hasLength(1),
    );
    expect(
      (await db.customSelect('PRAGMA integrity_check').getSingle())
          .data
          .values
          .single,
      'ok',
    );
  });
  test('L02 多账本同路径草稿和附件，删除中断后重启隔离', () async {
    // ignore: invalid_use_of_visible_for_testing_member
    SharedPreferences.setMockInitialValues({'device.id': 'local'});
    final prefs = await SharedPreferences.getInstance();
    final storage = TestStorage(tmp);
    Future<DriftLedgerManager> boot() => bootstrapLedgers(
      prefs: prefs,
      storage: storage,
      backendFactory: (r, mode) => LocalBackend(),
    );
    final m = await boot();
    final first = m.active;
    final second = await m.open(
      (await m.create(name: 'other', mode: LedgerMode.local)).localId,
    );
    final paths = [
      'media/thumbs/test.jpg',
      'ai_drafts/1/draft.json',
      'auto-backups/a.zip',
    ];
    File at(LedgerRuntime r, String path) =>
        File('${r.mediaStore.rootDir.path}/$path');
    try {
      for (final r in [first, second]) {
        for (final path in paths) {
          final f = at(r, path);
          await f.parent.create(recursive: true);
          await f.writeAsString(r.localId);
        }
      }
      await m.activate(second.localId);
      storage.failDelete = true;
      await m.deleteLocal(first.localId);
      expect(at(first, paths.first).existsSync(), isTrue);
    } finally {
      await m.close();
    }
    storage.failDelete = false;
    final reopened = await boot();
    addTearDown(reopened.close);
    expect(reopened.active.localId, second.localId);
    for (final path in paths) {
      expect(at(first, path).existsSync(), isFalse);
      expect(at(reopened.active, path).readAsStringSync(), second.localId);
    }
  });
  test('P12 重复切换 12 本账，记录运行实例复用情况', () async {
    // ignore: invalid_use_of_visible_for_testing_member
    SharedPreferences.setMockInitialValues({'device.id': 'local'});
    final m = await bootstrapLedgers(
      prefs: await SharedPreferences.getInstance(),
      storage: TestStorage(tmp),
      backendFactory: (r, mode) => LocalBackend(),
    );
    addTearDown(m.close);
    final ids = [m.active.localId];
    for (int i = 1; i < 12; i++) {
      ids.add((await m.create(name: 'book$i', mode: LedgerMode.local)).localId);
    }
    final instances = Set<LedgerRuntime>.identity();
    for (int round = 0; round < 50; round++) {
      final watch = Stopwatch()..start();
      for (final id in ids) {
        await m.activate(id);
        expect(m.active.localId, id);
        instances.add(m.active);
      }
      expect(instances, hasLength(ids.length));
      if (round != 0 && (round + 1) % 10 != 0) {
        continue;
      }
      debugPrint(
        'P12 rss_mib=${(ProcessInfo.currentRss / 1048576).toStringAsFixed(1)} round=$round instances=${instances.length} elapsed_ms=${watch.elapsedMilliseconds}',
      );
    }
  });
}
