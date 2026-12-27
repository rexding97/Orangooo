import 'dart:io';

import 'package:chengtuan_ledger/data/database/app_database.dart' hide RowVersion;
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/demo_cleanup.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_contracts.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_manager.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_preferences.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_storage.dart';
import 'package:chengtuan_ledger/data/recurring/recurring_generator.dart';
import 'package:chengtuan_ledger/data/repositories/recurring_repository.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
import 'package:chengtuan_ledger/sync/sync_backend.dart';
import 'package:chengtuan_ledger/sync/versions/drift_version_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'ledger_test_storage.dart';
import 'p2p_test_helpers.dart';

export 'ledger_test_storage.dart';

const prefKey = 'default_account_id_v1';

class FakeBackend extends LocalBackend {
  FakeBackend(this.localId, this.mode);
  final String localId;
  @override
  final LedgerMode mode;
  int starts = 0;
  int stops = 0;
  @override
  Future<void> start() async => starts++;
  @override
  Future<void> stop() async => stops++;
}

void main() {
  late Directory tmp;
  late TestStorage storage;
  late SharedPreferences prefs;
  late List<FakeBackend> backends;
  final managers = <DriftLedgerManager>[];

  Future<DriftLedgerManager> boot([TestStorage? at]) async {
    final m = await bootstrapLedgers(
      prefs: prefs,
      storage: at ?? storage,
      backendFactory: (r, mode) {
        final b = FakeBackend(r.localId, mode);
        backends.add(b);
        return b;
      },
    );
    managers.add(m);
    return m;
  }

  Future<void> shut(DriftLedgerManager m) async {
    managers.remove(m);
    await m.close();
  }

  /// 把此刻磁盘上的样子拷出来，相当于进程在这里被杀。
  TestStorage snapshot() {
    final target = Directory(p.join(tmp.path, 'killed'));
    for (final e in storage.root.listSync(recursive: true).whereType<File>()) {
      final to = File(p.join(target.path, p.relative(e.path, from: storage.root.path)));
      to.parent.createSync(recursive: true);
      e.copySync(to.path);
    }
    return TestStorage(target);
  }

  Future<List<Map<String, dynamic>>> q(AppDatabase db, String sql) async => [
    for (final r in await db.customSelect(sql).get()) r.data,
  ];

  Future<void> addBill(AppDatabase db, String uuid, String merchant) => db.customStatement(
    'INSERT INTO bills (ledger_id, uuid, created_at, updated_at, type, amount, occurred_at, merchant) '
    "VALUES (1, ?, 1000, 1000, 'expense', 1234, 1000, ?)",
    [uuid, merchant],
  );

  Future<List<Object?>> merchants(AppDatabase db) async => [
    for (final r in await q(db, 'SELECT merchant FROM bills ORDER BY uuid')) r['merchant'],
  ];

  Future<AppDatabase> oldLedger() async {
    final old = AppDatabase(storage.openDatabase('tuantuan_ledger'), deviceId: 'dev-1');
    await seedIfNeeded(old, ledgerName: '老账本');
    await addBill(old, 'b1', '老账单');
    return old;
  }

  File putMedia(String mediaRoot, String name) =>
      File(p.join(storage.support.path, mediaRoot, 'media', name))
        ..createSync(recursive: true)
        ..writeAsStringSync(name);

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('ledger_manager_');
    storage = TestStorage(Directory(p.join(tmp.path, 'phone')));
    SharedPreferences.setMockInitialValues({'device.id': 'dev-1'});
    prefs = await SharedPreferences.getInstance();
    backends = [];
  });

  tearDown(() async {
    for (final m in managers.toList()) {
      await shut(m);
    }
    await tmp.delete(recursive: true);
  });

  test('周期补账失败的账本下次接着补，补成功的当天不再重复；删掉的那一期不回来', () async {
    Future<List<String>> occurrences(AppDatabase db) async => [
      for (final r in await q(db, 'SELECT recurring_occurrence o FROM bills WHERE recurring_occurrence IS NOT NULL ORDER BY o'))
        r['o']! as String,
    ];
    Future<void> rule(AppDatabase db, DateTime start, DateTime end) async {
      await RecurringRepository(db).createRule(
        ledgerId: (await db.select(db.ledgers).get()).single.id,
        frequency: RecurringFrequency.monthly,
        startDate: start,
        endDate: end,
        type: BillType.expense,
        amountCents: 100,
      );
    }

    final m = await boot();
    final a = m.active;
    final b = await m.open((await m.create(name: '团子的账本', mode: LedgerMode.local)).localId);
    await m.generateDue();
    // 闰年的月末：1 月 31 日起，2 月取 29 日。
    await rule(b.db, DateTime(2024, 1, 31), DateTime(2024, 3, 31));
    await b.db.customStatement("CREATE TRIGGER block_due BEFORE INSERT ON bills BEGIN SELECT RAISE(ABORT,'stop'); END");
    await m.generateDue();
    expect(await occurrences(b.db), isEmpty);
    await rule(a.db, DateTime(2024, 2, 29), DateTime(2024, 2, 29));
    await b.db.customStatement('DROP TRIGGER block_due');

    await Future.wait([m.generateDue(pendingOnly: true), m.generateDue(pendingOnly: true)]);
    expect(await occurrences(b.db), ['2024-01-31', '2024-02-29', '2024-03-31']);
    expect(await occurrences(a.db), isEmpty, reason: '这本今天补成功过了');

    await b.db.customStatement("UPDATE bills SET deleted_at = updated_at WHERE recurring_occurrence = '2024-02-29'");
    await b.db.customStatement('UPDATE recurring_rules SET last_occurrence = NULL');
    await m.generateDue();
    expect(await occurrences(b.db), hasLength(3));
    expect(await occurrences(a.db), ['2024-02-29']);
  });

  test('同步里直接补账失败，当天回前台会重试；补成功后当天不重复扫', () async {
    Future<List<String>> occurrences(AppDatabase db) async => [
      for (final r in await q(db, "SELECT recurring_occurrence o FROM bills WHERE recurring_occurrence IS NOT NULL ORDER BY o"))
        r['o']! as String,
    ];
    final m = await boot();
    final a = m.active;
    await RecurringRepository(a.db).createRule(
      ledgerId: (await a.db.select(a.db.ledgers).get()).single.id,
      frequency: RecurringFrequency.daily,
      startDate: DateTime(2024, 2, 29),
      endDate: DateTime(2024, 2, 29),
      type: BillType.expense,
      amountCents: 100,
    );
    // 同步/直连走的是 RecurringGenerator(db).generateDue()，不走 manager。
    await a.db.customStatement("CREATE TRIGGER block_due BEFORE INSERT ON bills BEGIN SELECT RAISE(ABORT,'stop'); END");
    await expectLater(RecurringGenerator(a.db).generateDue(), throwsA(anything));
    expect(await occurrences(a.db), isEmpty);
    await a.db.customStatement('DROP TRIGGER block_due');

    // 启动时记过今天补成功，但刚才失败要清掉，回前台才会重试。
    await m.generateDue(pendingOnly: true);
    expect(await occurrences(a.db), ['2024-02-29']);
    // 同一天再回前台、再直接补都不重复生成。
    await m.generateDue(pendingOnly: true);
    await RecurringGenerator(a.db).generateDue();
    expect(await occurrences(a.db), ['2024-02-29']);

    // 今天已经补成功过：新加的到期规则回前台不再扫，等下次启动或直接补。
    await RecurringRepository(a.db).createRule(
      ledgerId: (await a.db.select(a.db.ledgers).get()).single.id,
      frequency: RecurringFrequency.daily,
      startDate: DateTime(2024, 3, 1),
      endDate: DateTime(2024, 3, 1),
      type: BillType.expense,
      amountCents: 100,
    );
    await m.generateDue(pendingOnly: true);
    expect(await occurrences(a.db), ['2024-02-29']);
  });

  group('启动与老账本', () {
    test('全新安装：建好第一本账和默认分类，后端已启动', () async {
      final m = await boot();
      expect(m.ledgers.single.localId, AppDatabase.firstLedgerId);
      expect(m.ledgers.single.name, '我们的账本');
      expect(m.ledgers.single.mode, LedgerMode.local);
      for (final table in ['categories', 'item_types', 'accounts']) {
        expect(await q(m.active.db, 'SELECT 1 FROM $table'), isNotEmpty, reason: table);
      }
      expect(backends.single.starts, 1);
    });

    test('老库原地登记：文件不移动，账单、图片、设置都还在', () async {
      final old = await oldLedger();
      final before = await q(old, 'SELECT * FROM bills');
      final cats = await q(old, 'SELECT * FROM categories ORDER BY id');
      await old.close();
      final image = putMedia('', 'a.png');
      await prefs.setInt(prefKey, 7);

      final m = await boot();
      expect(m.ledgers.single.name, '老账本');
      expect(m.ledgers.single.localId, AppDatabase.firstLedgerId);
      expect(await q(m.active.db, 'SELECT * FROM bills'), before);
      expect(await q(m.active.db, 'SELECT * FROM categories ORDER BY id'), cats);
      expect(p.equals(m.active.mediaStore.rootDir.path, storage.support.path), isTrue);
      expect(image.existsSync(), isTrue);
      expect(LedgerPreferences.scope(prefs, m.active.localId).getInt(prefKey), 7);
      expect(
        storage.docs.listSync().map((f) => p.basename(f.path)).toSet(),
        {'tuantuan_ledger.sqlite', 'app_registry.sqlite'},
      );
    });

    test('登录着家庭同步的老库认成服务器账本，并写进账本库', () async {
      final old = await oldLedger();
      await old.customStatement("INSERT INTO sync_meta (key, value) VALUES ('token', 'x')");
      await old.close();
      final m = await boot();
      expect(m.ledgers.single.mode, LedgerMode.server);
      expect(backends.single.mode, LedgerMode.server);
      expect(
        (await q(m.active.db, "SELECT value FROM sync_meta WHERE key = 'sync_mode'")).single,
        {'value': 'server'},
      );
    });

    test('登记完还没打开就被杀：下次启动还是这一本，不重复登记', () async {
      await (await oldLedger()).close();
      late TestStorage killed;
      storage.beforeMedia = (_) async => killed = snapshot();
      await shut(await boot());

      final m = await boot(killed);
      expect(m.ledgers.single.name, '老账本');
      expect(await merchants(m.active.db), ['老账单']);
    });

    test('当前账本打不开时改开另一本；修好后下次仍回到原来那本', () async {
      final m = await boot();
      final b = await m.create(name: '旅行', mode: LedgerMode.local);
      await m.activate(b.localId);
      await shut(m);
      storage.broken.add('ledger_${b.localId}');
      final m2 = await boot();
      expect(m2.active.localId, AppDatabase.firstLedgerId);
      expect(m2.ledgers, hasLength(2));
      await shut(m2);
      storage.broken.clear();
      expect((await boot()).active.localId, b.localId);
    });

    test('账本库里的同步方式和名称为准，登记库对不上时改过来', () async {
      final m = await boot();
      final b = await m.create(name: '甲', mode: LedgerMode.local);
      await shut(m);
      final db = AppDatabase(storage.openDatabase('ledger_${b.localId}'), deviceId: 'dev-1');
      await db.customStatement("UPDATE ledgers SET name = '乙'");
      await db.customStatement("INSERT INTO sync_meta (key, value) VALUES ('sync_mode', 'server')");
      await db.close();
      final m2 = await boot();
      expect(m2.ledgers.last.mode, LedgerMode.local);
      await m2.open(b.localId);
      expect(m2.ledgers.last.mode, LedgerMode.server);
      expect(m2.ledgers.last.name, '乙');
    });
  });

  group('切换', () {
    test('来回切换和重启后，两本账的数据、图片、设置都各自还在', () async {
      final m = await boot();
      final a = m.active;
      await addBill(a.db, 'a1', '甲的账单');
      final imageA = putMedia('', 'a.png');
      final b = await m.create(name: '旅行', mode: LedgerMode.local);
      await m.activate(b.localId);
      expect(m.active.db, isNot(same(a.db)));
      await addBill(m.active.db, 'b1', '乙的账单');
      final imageB = putMedia('ledgers/${b.localId}', 'b.png');
      final scopedB = LedgerPreferences.scope(prefs, b.localId);
      await prefs.setInt(prefKey, 1);
      await scopedB.setInt(prefKey, 2);

      await m.activate(a.localId);
      expect(m.active, same(a));
      expect(await merchants(m.active.db), ['甲的账单']);
      await m.activate(b.localId);
      expect(await merchants(m.active.db), ['乙的账单']);
      await shut(m);

      final m2 = await boot();
      expect(m2.active.localId, b.localId);
      expect(await merchants(m2.active.db), ['乙的账单']);
      await m2.activate(a.localId);
      expect(await merchants(m2.active.db), ['甲的账单']);
      expect(imageA.existsSync() && imageB.existsSync(), isTrue);
      expect(prefs.getInt(prefKey), 1);
      expect(scopedB.getInt(prefKey), 2);
    });

    test('目标打不开就留在原来的账本', () async {
      final m = await boot();
      final b = await m.create(name: '旅行', mode: LedgerMode.local);
      storage.broken.add('ledger_${b.localId}');
      await expectLater(m.activate(b.localId), throwsA(isA<FileSystemException>()));
      expect(m.active.localId, AppDatabase.firstLedgerId);
      expect(backends.single.stops, 0);
    });

    test('同时打开多次只有一个实例', () async {
      final m = await boot();
      final b = await m.create(name: '旅行', mode: LedgerMode.local);
      final all = await Future.wait([m.open(b.localId), m.open(b.localId), m.open(b.localId)]);
      expect(all.toSet(), hasLength(1));
      expect(backends.where((x) => x.localId == b.localId), hasLength(1));
    });

    test('服务器后端只跑当前账本的，直连后端一直跑', () async {
      final m = await boot();
      final s1 = await m.create(name: '服务器一', mode: LedgerMode.server);
      final s2 = await m.create(name: '服务器二', mode: LedgerMode.server);
      final d = await m.create(name: '直连', mode: LedgerMode.p2p);
      await m.activate(d.localId);
      await m.activate(s1.localId);
      final first = (await m.open(s1.localId)).backend as FakeBackend;
      await m.activate(s2.localId);
      expect((first.starts, first.stops), (1, 1));
      final direct = (await m.open(d.localId)).backend as FakeBackend;
      expect((direct.starts, direct.stops), (1, 0));
      await m.activate(s1.localId);
      final again = (await m.open(s1.localId)).backend as FakeBackend;
      expect(again, isNot(same(first)));
      expect((again.starts, again.stops), (1, 0));
    });

    test('启动后的后台任务会打开直连账本', () async {
      final m = await boot();
      final d = await m.create(name: '直连', mode: LedgerMode.p2p);
      expect(backends.where((b) => b.localId == d.localId), isEmpty);
      m.startBackgroundTasks();
      await m.open(d.localId);
      await pumpEventQueue();
      expect(backends.singleWhere((b) => b.localId == d.localId).starts, 1);
    });
  });

  group('新建、改名、状态', () {
    test('直连账本：每条默认数据都有版本，打开后不再补建', () async {
      final m = await boot();
      final d = await m.create(name: ' 直连 ', mode: LedgerMode.p2p, ledgerUuid: 'u-1');
      expect(
        (d.name, d.mode, d.ledgerUuid, d.state),
        ('直连', LedgerMode.p2p, 'u-1', LedgerState.ready),
      );
      final db = (await m.open(d.localId)).db;
      for (final table in ['ledgers', 'categories', 'item_types', 'accounts']) {
        expect(await q(db, 'SELECT 1 FROM $table'), isNotEmpty, reason: table);
        expect(
          await q(
            db,
            'SELECT uuid FROM $table WHERE uuid NOT IN '
            "(SELECT row_uuid FROM row_versions WHERE table_name = '$table')",
          ),
          isEmpty,
          reason: table,
        );
      }
      final seq = (await q(db, 'SELECT seq FROM p2p_clock')).single;
      await shut(m);
      final m2 = await boot();
      expect((await q((await m2.open(d.localId)).db, 'SELECT seq FROM p2p_clock')).single, seq);
    });

    test('加入的账本：不建默认分类，收到真正的账本名后替换占位，不算冲突', () async {
      final m = await boot();
      final j = await m.create(
        name: '占位',
        mode: LedgerMode.p2p,
        ledgerUuid: testLedger,
        state: LedgerState.joining,
        seed: false,
      );
      final r = await m.open(j.localId);
      expect(await q(r.db, 'SELECT 1 FROM categories'), isEmpty);
      expect(await q(r.db, 'SELECT 1 FROM item_types'), isEmpty);

      final other = await P2pDevice.open('other', seeded: true);
      addTearDown(other.close);
      await other.sql("UPDATE ledgers SET name = '真名字'");
      final mine = P2pDevice('mine', r.db);
      await syncBoth(mine, other);
      expect(await mine.conflicts(), isEmpty);
      expect(await other.conflicts(), isEmpty);
      expect(await other.value('SELECT name FROM ledgers'), '真名字');
      expect(await mine.value('SELECT name FROM ledgers'), '真名字');
      expect(await mine.snapshot(), await other.snapshot());
      await pumpEventQueue(times: 50);
      expect(m.ledgers.last.name, '真名字');
    });

    test('加入服务器账本：占位名称不排队上传', () async {
      final m = await boot();
      final j = await m.create(
        name: '占位',
        mode: LedgerMode.server,
        state: LedgerState.joining,
        seed: false,
      );
      expect(await q((await m.open(j.localId)).db, 'SELECT 1 FROM sync_outbox'), isEmpty);
    });

    test('同一本账不能建两份；归档的那份不算', () async {
      final m = await boot();
      final a = await m.create(name: '甲', mode: LedgerMode.p2p, ledgerUuid: 'same');
      await expectLater(
        m.create(name: '甲', mode: LedgerMode.p2p, ledgerUuid: 'same'),
        throwsStateError,
      );
      await m.setState(a.localId, LedgerState.archived);
      await m.create(name: '甲', mode: LedgerMode.p2p, ledgerUuid: 'same');
      expect(m.ledgers, hasLength(3));
    });

    test('新建到一半被杀：下次启动删掉残留，其他账本不受影响', () async {
      final m = await boot();
      await addBill(m.active.db, 'a1', '甲的账单');
      late TestStorage killed;
      late String half;
      storage.beforeMedia = (root) async {
        half = 'ledger_${p.basename(root)}';
        killed = snapshot();
      };
      await m.create(name: '旅行', mode: LedgerMode.local);
      storage.beforeMedia = null;

      // 被杀时库已经写了、还没登记。
      storage.dbFile(half).copySync(killed.dbFile(half).path);
      final wal = File('${killed.dbFile(half).path}-wal')..writeAsStringSync('x');
      // 没登记过的文件不能猜着删。
      killed.dbFile('ledger_unknown').writeAsStringSync('x');
      final m2 = await boot(killed);
      expect(m2.ledgers, hasLength(1));
      expect(await merchants(m2.active.db), ['甲的账单']);
      expect(killed.dbFile(half).existsSync(), isFalse);
      expect(wal.existsSync(), isFalse);
      expect(killed.dbFile('ledger_unknown').existsSync(), isTrue);
    });

    test('新建失败：不登记，也不留文件', () async {
      final m = await boot();
      final before = storage.docs.listSync().length;
      storage.beforeMedia = (_) async => throw const FileSystemException('磁盘满');
      await expectLater(
        m.create(name: '旅行', mode: LedgerMode.local),
        throwsA(isA<FileSystemException>()),
      );
      expect(m.ledgers, hasLength(1));
      expect(storage.docs.listSync().length, before);
    });

    test('改名写进账本库并进入同步，空名称不接受', () async {
      final m = await boot();
      final d = await m.create(name: '直连', mode: LedgerMode.p2p);
      final db = (await m.open(d.localId)).db;
      const hlc = "SELECT hlc FROM row_versions WHERE table_name = 'ledgers'";
      final before = await q(db, hlc);
      var notified = 0;
      m.addListener(() => notified++);
      await m.rename(d.localId, ' 新名字 ');
      expect(m.ledgers.last.name, '新名字');
      expect(notified, greaterThan(0));
      expect((await q(db, 'SELECT name FROM ledgers')).single['name'], '新名字');
      expect((await q(db, hlc)).single, isNot(before.single));
      await expectLater(m.rename(d.localId, '  '), throwsArgumentError);
    });

    test('转化后换后端：旧的停掉，按账本库里的新方式建；归档后停止', () async {
      final m = await boot();
      final id = m.active.localId;
      final old = m.active.backend as FakeBackend;
      await m.setState(id, LedgerState.converting);
      expect(m.ledgers.single.writable, isFalse);
      final db = m.active.db;
      await db.transaction(() async {
        await DriftVersionStore(db: db, mediaStore: m.active.mediaStore).rebuildBaseline();
        await db.customStatement("INSERT INTO sync_meta (key, value) VALUES ('sync_mode', 'p2p')");
      });
      await m.reloadBackend(id);
      final fresh = m.active.backend as FakeBackend;
      expect(old.stops, 1);
      expect((fresh.mode, fresh.starts), (LedgerMode.p2p, 0));
      expect(m.ledgers.single.mode, LedgerMode.p2p);
      await m.setState(id, LedgerState.ready);
      await pumpEventQueue();
      expect((fresh.starts, fresh.stops), (1, 0));
      await m.setState(id, LedgerState.archived);
      await pumpEventQueue();
      expect(fresh.stops, 1);
    });
  });

  group('删除', () {
    test('当前账本不能删', () async {
      final m = await boot();
      await expectLater(m.deleteLocal(m.active.localId), throwsStateError);
      expect(storage.dbFile('tuantuan_ledger').existsSync(), isTrue);
    });

    test('只删自己的数据库、图片和设置', () async {
      final m = await boot();
      final b = await m.create(name: '乙', mode: LedgerMode.local);
      final c = await m.create(name: '丙', mode: LedgerMode.local);
      final images = [
        for (final root in ['', 'ledgers/${b.localId}', 'ledgers/${c.localId}'])
          putMedia(root, 'x.png'),
      ];
      final scoped = [
        for (final id in [AppDatabase.firstLedgerId, b.localId, c.localId])
          LedgerPreferences.scope(prefs, id),
      ];
      for (final s in scoped) {
        await s.setInt(prefKey, 1);
      }
      await prefs.setString('theme', 'dark');
      await m.open(b.localId);
      await m.deleteLocal(b.localId);
      expect(m.ledgers.map((l) => l.name), ['我们的账本', '丙']);
      expect(storage.dbFile('ledger_${b.localId}').existsSync(), isFalse);
      expect([for (final i in images) i.existsSync()], [true, false, true]);
      expect([for (final s in scoped) s.getInt(prefKey)], [1, null, 1]);

      // 第一本的图片和别的账本在同一个上级目录里，不能一起带走。
      await m.activate(c.localId);
      await m.deleteLocal(AppDatabase.firstLedgerId);
      expect([for (final i in images) i.existsSync()], [false, false, true]);
      expect(storage.dbFile('ledger_${c.localId}').existsSync(), isTrue);
      expect(prefs.getString('theme'), 'dark');
      await shut(m);
      // 第一本已经删了，重启不会又冒出来。
      expect((await boot()).ledgers.single.localId, c.localId);
    });

    test('删到一半被杀：下次启动接着删完', () async {
      final m = await boot();
      final b = await m.create(name: '乙', mode: LedgerMode.local);
      late TestStorage killed;
      storage.beforeDelete = () async => killed = snapshot();
      await m.deleteLocal(b.localId);
      expect(killed.dbFile('ledger_${b.localId}').existsSync(), isTrue);
      final m2 = await boot(killed);
      expect(m2.ledgers, hasLength(1));
      expect(killed.dbFile('ledger_${b.localId}').existsSync(), isFalse);
    });

    test('文件暂时删不掉：不挡启动，之后再删', () async {
      final m = await boot();
      final b = await m.create(name: '乙', mode: LedgerMode.local);
      storage.failDelete = true;
      await m.deleteLocal(b.localId);
      await shut(m);
      final m2 = await boot();
      expect(m2.ledgers, hasLength(1));
      await shut(m2);
      storage.failDelete = false;
      await boot();
      expect(storage.dbFile('ledger_${b.localId}').existsSync(), isFalse);
    });

    test('登记里的名字不合规矩时，连路径都算不出来', () {
      // 只测算路径的函数，不调用真正删除的。
      final dir = Directory('app');
      for (final bad in ['../a', 'app_registry', '', 'ledger_1']) {
        expect(() => databaseFiles(dir, bad), throwsArgumentError, reason: bad);
      }
      for (final bad in ['..', 'ledgers', 'ledgers/..', '/']) {
        expect(() => mediaDirectory(dir, bad), throwsArgumentError, reason: bad);
      }
      expect(mediaDirectory(dir, '').path, p.join('app', 'media'));
    });
  });

  test('设置隔离：六个键各管各的，其余共用；演示数据登记也按账本', () async {
    final b = LedgerPreferences.scope(prefs, 'bbb');
    for (final key in LedgerPreferences.scopedKeys) {
      await prefs.setString(key, '甲');
      expect(b.getString(key), isNull);
      expect(b.containsKey(key), isFalse);
      await b.setString(key, '乙');
      expect(prefs.getString(key), '甲');
      expect(b.getKeys(), contains(key));
      await b.remove(key);
      expect(prefs.getString(key), '甲');
      expect(b.getKeys(), isNot(contains(key)));
    }
    await b.setString('theme', 'dark');
    expect(prefs.getString('theme'), 'dark');
    // 重复套一层不会加两次后缀。
    expect(LedgerPreferences.scope(b, AppDatabase.firstLedgerId), same(prefs));

    const key = DemoDataRegistry.billUuidsKey;
    await prefs.remove(key);
    await DemoDataRegistry.rememberBillUuidsFromPrefs(['x'], localId: 'bbb');
    expect(prefs.containsKey(key), isFalse);
    expect(b.containsKey(key), isTrue);
  });
}
