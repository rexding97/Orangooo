// 同一份内容最多记一次：截图草稿（重启、撤销、部分保存）和表格导入。
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:chengtuan_ledger/ai/ai_draft_store.dart';
import 'package:chengtuan_ledger/ai/ai_import_job.dart';
import 'package:chengtuan_ledger/ai/bill_review.dart';
import 'package:chengtuan_ledger/ai/import/import_file.dart';
import 'package:chengtuan_ledger/ai/import/import_workspace.dart';
import 'package:chengtuan_ledger/core/theme/theme_controller.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/media/media_store.dart';
import 'package:chengtuan_ledger/data/providers.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/repositories/refund_repository.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_contracts.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_providers.dart';

const _key = '1797667200000000';

Map<String, dynamic> _draft(String title, int cents, {String type = 'expense', int? refundOf}) => {
  'type': type,
  'amount_cents': cents,
  'title': title,
  'category': type == 'refund' ? null : '餐饮/奶茶',
  'occurred_at': '2026-12-19T10:00:00',
  'refund_of': refundOf,
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tmp;
  late AppDatabase db;
  late MediaStore store;
  late SharedPreferences prefs;
  late AiDraftStore drafts;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('once_');
    addTearDown(() => tmp.delete(recursive: true));
    SharedPreferences.setMockInitialValues({'device.id': 'test-device'});
    prefs = await SharedPreferences.getInstance();
    store = MediaStore(tmp);
    await store.ensureDirectories();
    db = AppDatabase(NativeDatabase.memory(), deviceId: 'once');
    addTearDown(db.close);
    await seedIfNeeded(db, now: DateTime(2026, 12, 1));
    drafts = AiDraftStore(store.rootDir);
  });

  /// 写一份没有草稿编号的旧版草稿文件。
  Future<Map<String, dynamic>> legacy(List<Map<String, dynamic>> list) async {
    await drafts.keepImages(_key, ['assets/demo/demo_1.png']);
    final json = {'images': ['0.png'], 'drafts': list};
    drafts.write(_key, json);
    return json;
  }

  /// 打开一次 App。
  Future<ProviderContainer> boot() async {
    final c = ProviderContainer(
      overrides: [
        appDatabaseProvider.overrideWithValue(db),
        mediaStoreProvider.overrideWithValue(store),
        sharedPreferencesProvider.overrideWithValue(prefs),
        // 不起同步服务。
        ledgerIdentityProvider.overrideWithValue(LedgerIdentity.local),
      ],
    );
    addTearDown(c.dispose);
    await c.read(aiJobsProvider.notifier).restored;
    return c;
  }

  Future<BillReview> review(ProviderContainer c) async {
    final r = c.read(billReviewProvider)(c.read(aiJobsProvider));
    await r.refresh();
    return r;
  }

  Future<List<Bill>> bills() => (db.select(db.bills)..where((b) => b.deletedAt.isNull())).get();
  Future<List<Refund>> refunds() => (db.select(db.refunds)..where((r) => r.deletedAt.isNull())).get();

  test('并发给同一草稿加图，重启后每个编号都指向正确的图片', () async {
    await legacy([_draft('早餐', 1200)]);
    final app = await boot();
    final jobs = app.read(aiJobsProvider.notifier);
    final job = app.read(aiJobsProvider).single;
    final a = File('${tmp.path}/a.png')..writeAsStringSync('橙子');
    final b = File('${tmp.path}/b.png')..writeAsStringSync('团子');
    final ids = await Future.wait([
      jobs.addImages(job, [a.path]),
      jobs.addImages(job, [b.path]),
    ]);
    expect(ids, [[1], [2]]);
    final after = (await boot()).read(aiJobsProvider).single;
    expect(after.imagePaths.toSet(), hasLength(3));
    expect(after.originals, hasLength(3));
    expect(File(after.imagePaths[1]).readAsStringSync(), '橙子');
    expect(File(after.imagePaths[2]).readAsStringSync(), '团子');
  });

  test('批量加图第二张丢失时不残留第一张，下次加图仍能提交', () async {
    await legacy([_draft('早餐', 1200)]);
    final app = await boot();
    final jobs = app.read(aiJobsProvider.notifier);
    final job = app.read(aiJobsProvider).single;
    final old = File(drafts.imagePath(_key, 'draft.json')).readAsStringSync();
    final first = File('${tmp.path}/first.jpg')..writeAsStringSync('橙子');
    await expectLater(jobs.addImages(job, [first.path, '${tmp.path}/missing.png']),
        throwsA(isA<FileSystemException>()));
    expect(job.imagePaths, hasLength(1));
    expect(File(drafts.imagePath(_key, 'draft.json')).readAsStringSync(), old);
    expect(File(job.imagePaths.single).parent.listSync(), hasLength(2));
    expect(await jobs.addImages(job, ['assets/demo/demo_2.png']), [1]);
    expect((await boot()).read(aiJobsProvider).single.imagePaths, hasLength(2));
  });

  test('已有草稿复制新图时中断，不覆盖原来的截图', () async {
    await legacy([_draft('早餐', 1200)]);
    final original = File(drafts.imagePath(_key, '0.png'));
    final before = original.readAsBytesSync();
    await expectLater(drafts.keepImages(_key, ['assets/demo/demo_2.png', '${tmp.path}/missing.png']),
        throwsA(isA<FileSystemException>()));
    expect(listEquals(original.readAsBytesSync(), before), isTrue);
    expect((await boot()).read(aiJobsProvider).single.imagePaths.single, original.path);
  });

  test('重启时清理中断的复制目录，只读已提交的草稿和截图', () async {
    await legacy([_draft('早餐', 1200)]);
    final dir = File(drafts.imagePath(_key, 'draft.json')).parent;
    final staging = await dir.parent.createTemp('.copy-');
    File('${staging.path}/1.png').writeAsStringSync('还没复制完');
    File('${dir.path}/draft.json.tmp').writeAsStringSync('{"images":');
    final job = (await boot()).read(aiJobsProvider).single;
    expect(staging.existsSync(), isFalse);
    expect(job.drafts!.single.title, '早餐');
    expect(job.imagePaths.single, drafts.imagePath(_key, '0.png'));
    expect(File(job.imagePaths.single).lengthSync(), greaterThan(0));
  });

  test('旧草稿文件没有编号：记完被关掉，重启后不再出现', () async {
    final old = await legacy([_draft('橙子的奶茶', 1000), _draft('团子的奶茶', 1000)]);
    await (await review(await boot())).save();
    expect(await bills(), hasLength(2));

    drafts.write(_key, old);
    final c = await boot();
    expect(c.read(aiJobsProvider), isEmpty);
    expect(drafts.readAll(), isEmpty);
    expect(await bills(), hasLength(2));
  });

  test('同时保存两次只记一笔', () async {
    await legacy([_draft('橙子的奶茶', 1000)]);
    final r = await review(await boot());
    final saved = await Future.wait([r.save(), r.save()]);
    expect(await bills(), hasLength(1));
    expect(saved[0].billIds, saved[1].billIds);
  });

  test('撤销整批前核对新增退款，冲突时任何一笔都不删除', () async {
    await legacy([_draft('午饭', 1000), _draft('晚饭', 2000)]);
    final saved = await (await review(await boot())).save();
    await RefundRepository(db).addRefund(billId: saved.billIds.last, amountCents: 100, occurredAt: DateTime(2026,12,19));
    await expectLater(saved.undo(), throwsA(isA<ReviewUndoConflict>()));
    expect(await bills(), hasLength(2));
    expect((await refunds()).single.amount, 100);
  });

  test('截图保存后改备注不会被旧撤销删掉', () async {
    await legacy([_draft('午饭', 1000)]);
    final saved = await (await review(await boot())).save();
    await BillRepository(db).updateTexts(saved.billIds.single, note: '手工修改');
    await expectLater(saved.undo(), throwsA(isA<ReviewUndoConflict>()));
    expect((await bills()).single.note, '手工修改');
  });

  test('撤销回滚后可重试，并发重试只恢复一份草稿', () async {
    await legacy([_draft('午饭', 1000)]);
    final saved = await (await review(await boot())).save();
    await db.customStatement("CREATE TRIGGER fail_undo BEFORE UPDATE OF deleted_at ON bills BEGIN SELECT RAISE(ABORT,'blocked'); END");
    final failure = throwsA(predicate((e) => e.toString().contains('blocked')));
    await Future.wait([expectLater(saved.undo(), failure), expectLater(saved.undo(), failure)]);
    expect(saved.canUndo, isTrue);
    expect(await bills(), hasLength(1));
    await db.customStatement('DROP TRIGGER fail_undo');
    await Future.wait([saved.undo(), saved.undo()]);
    expect(saved.canUndo, isFalse);
    expect(await bills(), isEmpty);
    expect(drafts.readAll(), hasLength(1));
  });

  test('重复确认返回旧账单，第二次撤销不能删掉第一次的记录', () async {
    await legacy([_draft('午饭', 1000)]);
    final r = await review(await boot());
    final saves = await Future.wait([r.save(), r.save()]);
    final replay = saves.singleWhere((s) => !s.canUndo);
    await replay.undo();
    expect((await bills()).single.id, saves.first.billIds.single);
    // readAll 会清理没有 JSON 的目录，模拟重启前不能调用它。
    expect(File(drafts.imagePath(_key, 'draft.json')).existsSync(), isFalse);
    await saves.singleWhere((s) => s.canUndo).undo();
    expect(await bills(), isEmpty);
    expect(drafts.readAll(), hasLength(1));
    expect(File(drafts.imagePath(_key, '0.png')).existsSync(), isTrue);
  });

  test('部分保存后重启：留下的不串号，记过的不重复', () async {
    final old = await legacy([
      _draft('橙子的奶茶', 1000),
      _draft('团子的午饭', 2000),
      _draft('午饭退款', 500, type: 'refund', refundOf: 1),
      _draft('团子的晚饭', 3000),
    ]);
    final first = await review(await boot());
    await first.save(only: [first.entries[1]]);
    final lunch = (await bills()).single;

    // 文件改过了：留下的带着编号。
    var c = await boot();
    var r = await review(c);
    expect([for (final e in r.entries) e.title], ['橙子的奶茶', '午饭退款', '团子的晚饭']);
    final ids = [for (final e in r.entries) e.draft.id];

    // 文件没来得及改就被关掉：记过的去掉，退款改挂到账单上，编号和刚才一样。
    drafts.write(_key, old);
    c = await boot();
    r = await review(c);
    expect([for (final e in r.entries) e.draft.id], ids);
    expect(r.entries[1].draft.refundBillId, lunch.id);
    expect(c.read(aiJobsProvider).single.savedBillIds, {lunch.id});
    await r.save();
    expect([for (final b in await bills()) b.amount], unorderedEquals([1000, 2000, 3000]));
    expect((await refunds()).single.billId, lunch.id);
  });

  test('撤销保存后能再记；记过又删掉的，重启后还留着', () async {
    await legacy([_draft('橙子的奶茶', 1000)]);
    final r = await review(await boot());
    await (await r.save()).undo();
    expect(await bills(), isEmpty);
    final before = drafts.readAll().single.json;

    await r.save();
    expect(await bills(), hasLength(1));

    // 再记的这次也认得出来。
    drafts.write(_key, before);
    expect((await boot()).read(aiJobsProvider), isEmpty);
    expect(await bills(), hasLength(1));
  });

  test('草稿在「记一笔」里换了类型记下，重放时不再记一遍', () async {
    final ledger = (await db.select(db.ledgers).get()).single;
    final dinner = await BillRepository(db).createBill(
      ledgerId: ledger.id,
      type: BillType.expense,
      amountCents: 5000,
      occurredAt: DateTime(2026, 12, 18),
    );
    final old = await legacy([_draft('橙子的奶茶', 1000), _draft('晚饭退款', 500, type: 'refund')]);
    // 草稿已经打开，这时另一条路把它们记下了。
    final open = await review(await boot());
    final [tea, back] = [for (final e in open.entries) e.draft];
    await RefundRepository(db).addRefund(
      billId: dinner,
      amountCents: 1000,
      occurredAt: DateTime(2026, 12, 19),
      uuid: (await draftRecord(db, tea.id, refund: true)).uuid,
    );
    await BillRepository(db).createBill(
      ledgerId: ledger.id,
      type: BillType.expense,
      amountCents: 500,
      occurredAt: DateTime(2026, 12, 19),
      uuid: (await draftRecord(db, back.id)).uuid,
    );
    back.refundBillId = dinner;
    await open.save();
    expect(await bills(), hasLength(2));
    expect(await refunds(), hasLength(1));

    // 重启后读回旧的草稿文件。
    drafts.write(_key, old);
    final c = await boot();
    expect(c.read(aiJobsProvider), isEmpty);
    expect(await bills(), hasLength(2));
    expect(await refunds(), hasLength(1));
  });

  test('退款草稿重放不会退两次', () async {
    final old = await legacy([_draft('团子的午饭', 2000), _draft('午饭退款', 500, type: 'refund', refundOf: 0)]);
    await (await review(await boot())).save();
    drafts.write(_key, old);
    expect((await boot()).read(aiJobsProvider), isEmpty);
    expect(await bills(), hasLength(1));
    expect(await refunds(), hasLength(1));
  });

  Future<ImportWorkspace> workspace(String code, {Map<String, List<int>> images = const {}}) async {
    final w = ImportWorkspace(
      id: 'f1',
      db: db,
      file: ImportFile(
        name: '账单.csv',
        tables: const [
          ImportTable('表格', [
            ['日期', '金额'],
            ['2026-12-02', '24'],
          ]),
        ],
        images: {
          for (final e in images.entries)
            e.key: () => e.value.isEmpty ? throw const FormatException('坏图') : File('assets/demo/demo_1.png').readAsBytesSync(),
        },
      ),
    );
    await w.open();
    expect((await w.run(code))['error'], isNull);
    return w;
  }

  String row(String merchant, {String title = '', int amount = 12, String extra = ''}) =>
      '{row:2,time:"2026-12-02",type:"expense",amount:$amount,merchant:"$merchant",title:"$title"$extra}';

  test('导入事务失败整体没写，重试成功，图片不多存；打不开的图计数', () async {
    final w = await workspace(
      'draft=[${row('橙子小店', extra: ',images:["1.png","2.png"]')}]',
      images: {'1.png': [1], '2.png': []},
    );
    await db.customStatement(
      "CREATE TRIGGER fail_attachment BEFORE INSERT ON attachments BEGIN SELECT RAISE(ABORT,'no_attachment'); END",
    );
    await expectLater(w.commit(mediaStore: store), throwsA(anything));
    expect(await bills(), isEmpty);
    expect(w.committed, isFalse);
    int files() => store.originalsDir.listSync(recursive: true).whereType<File>().length;
    final kept = files();

    await db.customStatement('DROP TRIGGER fail_attachment');
    expect(await w.commit(mediaStore: store), hasLength(1));
    expect(files(), kept);
    expect(w.missingImages, 1);
    expect(await db.select(db.attachments).get(), hasLength(1));
  });

  test('一行拆成两家同金额：只取消一家，改标题、换顺序内容不变时保持', () async {
    final w = await workspace('draft=[${row('橙子小店')},${row('团子小店')}]');
    w.ready.last.pick(false);
    await w.run('draft.reverse()');
    expect([for (final b in w.chosen) b.merchant], ['橙子小店']);
    await w.run('draft.forEach(d => d.title = "午饭")');
    expect([for (final b in w.chosen) b.merchant], ['橙子小店']);
    // 又换顺序又改标题，认不准：宁可都不勾。
    await w.run('draft.reverse(); draft.forEach(d => d.title = "晚饭")');
    expect(w.chosen, isEmpty);
  });

  test('对不上号时不把去掉的自动勾回来', () async {
    // 一行拆成两笔。
    var w = await workspace('draft=[${row('橙子小店', amount: 24)}]');
    w.ready.single.pick(false);
    await w.run('draft=[${row('橙子小店')},${row('团子小店')}]');
    expect(w.chosen, isEmpty);
    // 两笔合成一笔，其中一笔是去掉过的。
    w = await workspace('draft=[${row('橙子小店')},${row('团子小店')}]');
    w.ready.last.pick(false);
    await w.run('draft=[${row('两家', amount: 24)}]');
    expect(w.chosen, isEmpty);
    // 那一行中途从草稿里没了又回来。
    w = await workspace('draft=[${row('橙子小店', amount: 24)}]');
    w.ready.single.pick(false);
    await w.run('draft=[]');
    await w.run('draft=[${row('橙子小店', amount: 24, title: '午饭')}]');
    expect(w.chosen, isEmpty);
  });
}
