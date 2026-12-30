// 时光表里放着几种东西：时光、收藏、一件事、一件事的关联，以后还会有这一版不认识的类型。
// 这里查每一个读写入口只碰它该碰的那一类，并查别处没有绕过仓库直接读这张表。
import 'dart:io';

import 'package:chengtuan_ledger/data/database/app_database.dart' hide RowVersion;
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/repositories/edit_conflict.dart';
import 'package:chengtuan_ledger/data/repositories/event_repository.dart';
import 'package:chengtuan_ledger/data/repositories/moment_repository.dart';
import 'package:chengtuan_ledger/data/media/media_store.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
import 'package:chengtuan_ledger/p2p/conflict_fields.dart';
import 'package:chengtuan_ledger/p2p/p2p_contracts.dart';
import 'package:chengtuan_ledger/sync/sync_engine.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';


void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase db;
  late MomentRepository repo;
  late EventRepository events;
  late int ledgerId;

  // 同一天、标题里都有「动物园」：按日期、按关键词找的时候谁也躲不掉。
  final day = DateTime(2026, 12, 19, 10);
  late int note, collect, zoo, card, future, taxiLink, noteLink;
  late String noteUuid, collectUuid, zooUuid, cardUuid, futureUuid;
  final strays = <int>[];

  Future<Moment> row(int id) => (db.select(db.moments)..where((m) => m.id.equals(id))).getSingle();
  Future<int> count() async =>
      (await db.customSelect('SELECT COUNT(*) AS c FROM moments').getSingle()).data['c'] as int;

  /// 别的手机、别的版本同步过来的一行，不经过本机的检查。
  Future<int> stray(String kind, {String title = '', String extra = '{}'}) => db.into(db.moments).insert(
        MomentsCompanion.insert(
          uuid: 'stray-${strays.length}-$kind-${extra.hashCode}',
          ledgerId: ledgerId,
          occurredAt: day,
          kind: Value(kind),
          title: Value(title),
          extraJson: Value(extra),
          createdAt: day,
          updatedAt: day,
        ),
      );

  setUp(() async {
    db = AppDatabase(NativeDatabase.memory(), deviceId: 'dev-a');
    await seedIfNeeded(db, now: DateTime(2026, 12, 1));
    repo = MomentRepository(db);
    events = EventRepository(db);
    ledgerId = (await db.select(db.ledgers).getSingle()).id;
    strays.clear();

    await db.into(db.bills).insert(BillsCompanion.insert(
      uuid: 'taxi', ledgerId: ledgerId, type: BillType.expense, amount: 3200,
      occurredAt: day, createdAt: day, updatedAt: day,
    ));
    note = await repo.createMoment(ledgerId: ledgerId, occurredAt: day, title: '动物园', body: '带团子看了大熊猫');
    collect = await repo.createMoment(
      ledgerId: ledgerId, occurredAt: day, title: '动物园攻略', body: '早上人少', kind: MomentRepository.collect,
    );
    noteUuid = (await row(note)).uuid;
    collectUuid = (await row(collect)).uuid;

    zoo = await events.createEvent(ledgerId: ledgerId, name: '周六动物园');
    card = await events.createEvent(ledgerId: ledgerId, name: '动物园年卡');
    for (final id in [zoo, card]) {
      await (db.update(db.moments)..where((m) => m.id.equals(id))).write(MomentsCompanion(occurredAt: Value(day)));
    }
    zooUuid = (await row(zoo)).uuid;
    cardUuid = (await row(card)).uuid;
    await events.attach(zoo, billUuids: ['taxi'], momentUuids: [noteUuid]);
    final links = await events.getLinks(zoo);
    Future<int> idOf(String uuid) async =>
        (await (db.select(db.moments)..where((m) => m.uuid.equals(uuid))).getSingle()).id;
    taxiLink = await idOf(links.firstWhere((l) => l.bill != null).uuid);
    noteLink = await idOf(links.firstWhere((l) => l.moment != null).uuid);

    future = await stray('future', title: '动物园里以后才有的类型');
    futureUuid = (await row(future)).uuid;
    // 对不上格式的关联：不是 JSON、不是对象、没写是哪件事、两样都指、一样都没指。
    for (final extra in [
      '不是 JSON',
      '[]',
      '{"bill":"taxi"}',
      '{"event":"$zooUuid","bill":"taxi","moment":"$collectUuid"}',
      '{"event":"$zooUuid"}',
      // 指向的不是时光：另一件事、一条关联、不认识的类型、不存在的编号。
      '{"event":"$zooUuid","moment":"$cardUuid"}',
      '{"event":"$zooUuid","moment":"${(await row(taxiLink)).uuid}"}',
      '{"event":"$zooUuid","moment":"$futureUuid"}',
      '{"event":"$zooUuid","moment":"没有这条"}',
      '{"event":"$zooUuid","bill":"没有这笔"}',
      // 挂在一条时光上、一件不存在的事上：都不是一件事，谁也不会把它读出来。
      '{"event":"$noteUuid","bill":"taxi"}',
      '{"event":"没有这件事","bill":"taxi"}',
    ]) {
      strays.add(await stray('link', title: '动物园', extra: extra));
    }
  });
  tearDown(() => db.close());

  List<int> ids(Iterable<MomentWithImages> found) => [for (final m in found) m.moment.id];
  List<int> notEntries() => [zoo, card, future, taxiLink, noteLink, ...strays];

  test('时间线、收藏、搜索、往年今日、按编号取：只出时光和收藏', () async {
    expect(ids(await repo.getMoments()), [note]);
    expect(ids(await repo.getMoments(start: DateTime(2026, 12), end: DateTime(2027))), [note]);
    expect(ids(await repo.watchMoments(start: DateTime(2026, 12), end: DateTime(2027)).first), [note]);
    expect(ids(await repo.getMoments(kind: MomentRepository.collect)), [collect]);
    expect(ids(await repo.watchCollected().first), [collect]);
    expect(ids(await repo.findMoments('动物园')), unorderedEquals([note, collect]));
    expect(ids(await repo.watchFound('动物园').first), unorderedEquals([note, collect]));
    expect(ids(await repo.getOnThisDay(DateTime(2027, 12, 19))), [note]);

    final everything = [for (final m in await db.select(db.moments).get()) m.uuid];
    expect(everything.length, greaterThan(15));
    expect(ids(await repo.getByUuids(everything)), unorderedEquals([note, collect]));

    // 想按别的类型来取，直接不让。
    for (final kind in [MomentRepository.event, MomentRepository.link, 'future', '']) {
      await expectLater(repo.getMoments(kind: kind), throwsArgumentError);
    }
  });

  test('一件事、关联、不认识的类型：不能当成一条时光读、改、删、恢复、新建', () async {
    final before = await count();
    for (final id in notEntries()) {
      final was = await row(id);
      expect(await repo.getMoment(id), isNull);
      expect(await repo.getRow(id), isNull);
      await expectLater(
        repo.updateMoment(id: id, occurredAt: day, title: '改掉', body: '', mood: '', imageCount: 0),
        throwsA(isA<EditConflict>()),
      );
      await expectLater(repo.deleteMoment(id), throwsA(isA<EditConflict>()));
      final now = await row(id);
      expect((now.title, now.deletedAt, now.rev), (was.title, null, was.rev));
    }
    for (final kind in [MomentRepository.event, MomentRepository.link, 'future']) {
      await expectLater(
        repo.createMoment(ledgerId: ledgerId, occurredAt: day, body: '混进来', kind: kind),
        throwsArgumentError,
      );
    }
    expect(await count(), before);

    // 拆掉的一件事不能被「恢复时光」带回来。
    await events.deleteEvent(card);
    await repo.restoreMoment(card);
    expect((await row(card)).deletedAt, isNotNull);
    // 真的时光删了可以回来。
    await repo.deleteMoment(note);
    expect(ids(await repo.getMoments()), isEmpty);
    await repo.restoreMoment(note);
    expect(ids(await repo.getMoments()), [note]);
  });

  test('一件事只认一件事：列表里没有时光，里面只有对得上的账单、时光和收藏', () async {
    expect([for (final e in await events.getEvents()) e.event.id], unorderedEquals([zoo, card]));
    final detail = (await events.getEvent(zoo))!;
    expect([for (final b in detail.bills) b.bill.uuid], ['taxi']);
    expect(ids(detail.moments), [note]);
    expect((await events.getEvent(card))!.isEmpty, isTrue);
    // 关联本身留着：对方可能只是还没同步过来。格式对不上的那几条不算关联；
    // 指向另一件事、指向关联的那几条算关联，但上面读内容时取不到东西，显示不出来。
    expect(
      [for (final l in await events.getLinks(zoo)) l.bill ?? l.moment],
      unorderedEquals(['taxi', noteUuid, cardUuid, (await row(taxiLink)).uuid, futureUuid, '没有这条', '没有这笔']),
    );

    // 拿时光、收藏、关联、不认识的类型的编号当一件事来用：都不行，原样不动。
    for (final id in [note, collect, taxiLink, future, ...strays]) {
      final was = await row(id);
      expect(await events.getEvent(id), isNull);
      expect(await events.getRow(id), isNull);
      await expectLater(events.renameEvent(id, '改掉'), throwsStateError);
      await expectLater(events.deleteEvent(id), throwsStateError);
      await expectLater(events.getLinks(id), throwsStateError);
      await expectLater(events.attach(id, billUuids: ['taxi']), throwsStateError);
      await expectLater(events.detach(id, billUuid: 'taxi'), throwsStateError);
      await expectLater(events.restoreEvent(id, const []), throwsStateError);
      final now = await row(id);
      expect((now.title, now.deletedAt, now.rev), (was.title, null, was.rev));
    }
  });

  test('圈进一件事的只能是还在的账单、时光和收藏：一件事里不套一件事', () async {
    final before = await count();
    await events.attach(
      card,
      // 时光的编号冒充账单、别的类型冒充时光、不存在的编号：全部跳过。
      billUuids: [noteUuid, zooUuid, '没有这笔'],
      momentUuids: [zooUuid, cardUuid, futureUuid, (await row(taxiLink)).uuid, 'taxi', '没有这条'],
    );
    expect(await count(), before);
    expect((await events.getEvent(card))!.isEmpty, isTrue);

    // 删掉的时光、删掉的账单也不圈。
    await repo.deleteMoment(collect);
    await (db.update(db.bills)..where((b) => b.uuid.equals('taxi'))).write(BillsCompanion(deletedAt: Value(day)));
    await events.attach(card, billUuids: ['taxi'], momentUuids: [collectUuid]);
    expect(await count(), before);

    // 正常的照常圈：收藏也可以。
    await repo.restoreMoment(collect);
    await events.attach(card, momentUuids: [collectUuid, noteUuid]);
    expect(ids((await events.getEvent(card))!.moments), unorderedEquals([note, collect]));
  });

  test('撤销「拆掉」只带回这件事自己的关联：别的事的关联、删掉的时光不跟着回来', () async {
    await events.attach(card, billUuids: ['taxi']);
    final cardLink = (await events.getLinks(card)).single.uuid;
    await events.detach(card, billUuid: 'taxi');
    await repo.deleteMoment(collect);
    final own = [for (final l in await events.getLinks(zoo)) l.uuid];
    await events.deleteEvent(zoo);
    expect(await events.getEvent(zoo), isNull);

    await events.restoreEvent(zoo, [...own, cardLink, collectUuid, futureUuid]);
    final back = (await events.getEvent(zoo))!;
    expect([for (final b in back.bills) b.bill.uuid], ['taxi']);
    expect(ids(back.moments), [note]);
    expect((await events.getEvent(card))!.isEmpty, isTrue);
    expect((await row(collect)).deletedAt, isNotNull);
  });

  test('同步和备份不挑类型：不认识的类型原样带走，内容不改', () async {
    final records = await SyncEngine(db: db, mediaStore: MediaStore(Directory.systemTemp)).exportAllRecords();
    final moments = [for (final r in records) if (r.table == 'moments') r];
    expect(moments, hasLength(await count()));
    expect({for (final r in moments) r.data['kind']}, {'note', 'collect', 'event', 'link', 'future'});
    final unknown = moments.singleWhere((r) => r.uuid == futureUuid);
    expect((unknown.data['title'], unknown.data['extra_json']), ('动物园里以后才有的类型', '{}'));
  });

  test('冲突提示说清是哪一种，正文和心情的差别看得见', () {
    ConflictEntry entry(Map<String, dynamic> lost, [Map<String, dynamic>? kept]) => ConflictEntry(
          id: 1, table: 'moments', rowUuid: 'u', lost: lost, kept: kept ?? lost,
          lostDeviceName: '', createdAt: DateTime(2026), state: ConflictState.seen,
        );
    expect(conflictTitle(entry({'kind': 'note', 'title': '', 'body': '带团子看了大熊猫，回来路上团子睡着了，抱了一路'})),
        '时光 · 带团子看了大熊猫，回来路上团子睡…');
    expect(conflictTitle(entry({'kind': 'collect', 'title': '动物园攻略'})), '收藏 · 动物园攻略');
    expect(conflictTitle(entry({'kind': 'event', 'title': '周六动物园'})), '一件事 · 周六动物园');
    expect(conflictTitle(entry({'kind': 'link', 'title': '', 'extra_json': '{"event":"e","bill":"b"}'})), '一件事里圈的一条');
    expect(conflictTitle(entry({'kind': 'future', 'title': '看不懂'})), '其他内容 · 看不懂');
    // 没写类型的是最早的时光。
    expect(conflictTitle(entry({'title': '野餐'})), '时光 · 野餐');

    final fields = conflictFields(
      entry({'kind': 'note', 'body': '带团子去公园', 'mood': '开心'}, {'kind': 'note', 'body': '带团子去动物园', 'mood': ''}),
      (_) => null,
    );
    expect({for (final f in fields.fields) f.label: (f.lost, f.kept)}, {
      '正文': ('带团子去公园', '带团子去动物园'),
      '心情': ('开心', '（空）'),
    });
  });

  group('代码里', () {
    final sources = {
      for (final f in Directory('lib').listSync(recursive: true).whereType<File>())
        if (f.path.endsWith('.dart') && !f.path.endsWith('.g.dart')) f.path.replaceAll('\\', '/'): f.readAsStringSync(),
    };

    test('只有两个仓库和不挑类型的同步、建表、附件代码直接碰时光表', () {
      // 新加一处直接读表的代码，就要么改走 MomentRepository / EventRepository，
      // 要么想清楚它为什么不用分类型，再写进这张单子。
      const allowed = {
        'lib/data/repositories/moment_repository.dart': '只碰时光和收藏',
        'lib/data/repositories/event_repository.dart': '只碰一件事和关联',
        'lib/data/repositories/attachment_repository.dart': '恢复图片前看它挂的那一行还在不在，哪一类都一样',
        'lib/sync/sync_engine.dart': '同步、备份、清空：整张表照搬，不看类型',
        'lib/data/database/app_database.dart': '建表、建索引、建触发器',
      };
      final direct = RegExp(
        r'\b\w*[dD]b\.moments\b|\b(FROM|JOIN|INTO|UPDATE|TABLE)\s+"?moments\b|\$MomentsTable|MomentsCompanion',
      );
      final touching = {for (final e in sources.entries) if (direct.hasMatch(e.value)) e.key};
      expect(touching.difference(allowed.keys.toSet()), isEmpty, reason: '这些文件绕过仓库直接读写时光表');
      expect(sources.length, greaterThan(100));
      expect(touching, containsAll(['lib/data/repositories/moment_repository.dart', 'lib/sync/sync_engine.dart']));
    });

    test('两个仓库里每一处读表都写明了要哪一类', () {
      for (final path in ['lib/data/repositories/moment_repository.dart', 'lib/data/repositories/event_repository.dart']) {
        final source = sources[path]!;
        final reads = 'db.select(db.moments)'.allMatches(source).toList();
        expect(reads, isNotEmpty);
        for (final read in reads) {
          // 这一句，加上紧跟着的两行（先按编号取出来、马上核对类型的写法）。
          final end = source.indexOf(';', read.start);
          var stop = end;
          for (var i = 0; i < 3 && stop != -1; i++) {
            stop = source.indexOf('\n', stop + 1);
          }
          final statement = source.substring(read.start, stop == -1 ? source.length : stop);
          final line = '\n'.allMatches(source.substring(0, read.start)).length + 1;
          expect(statement, anyOf(contains('.kind'), contains('entryKinds')), reason: '$path:$line 读时光表没有限定类型');
        }
      }
    });
  });
}
