import 'package:chengtuan_ledger/ai/agent_actions.dart';
import 'package:chengtuan_ledger/ai/agent_config_actions.dart';
import 'package:chengtuan_ledger/ai/ai_preferences.dart';
import 'package:chengtuan_ledger/ai/assistant_api.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/repositories/account_repository.dart';
import 'package:chengtuan_ledger/data/repositories/attachment_repository.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/repositories/budget_repository.dart';
import 'package:chengtuan_ledger/data/repositories/category_repository.dart';
import 'package:chengtuan_ledger/data/repositories/event_repository.dart';
import 'package:chengtuan_ledger/data/repositories/item_repository.dart';
import 'package:chengtuan_ledger/data/repositories/member_repository.dart';
import 'package:chengtuan_ledger/data/repositories/moment_repository.dart';
import 'package:chengtuan_ledger/data/repositories/refund_repository.dart';
import 'package:chengtuan_ledger/data/repositories/savings_repository.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

/// 日常记账里助手后来补上的事：退款、图片、存取钱、物品、期初余额、遮挡词、预算余额。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase db;
  late AgentActionExecutor executor;
  late int ledgerId;

  setUp(() async {
    db = AppDatabase(NativeDatabase.memory(), deviceId: 'daily');
    await seedIfNeeded(db, now: DateTime(2026, 12, 1));
    ledgerId = (await db.select(db.ledgers).get()).first.id;
    executor = AgentActionExecutor(db);
  });
  tearDown(() => db.close());

  AgentAction action(String name, Map<String, dynamic> args) =>
      AgentAction(id: 'a1', name: name, risk: agentActionRisk(name), arguments: args);
  AgentAction config(List<Map<String, dynamic>> changes) => action('config.update', {'changes': changes});
  Future<AgentExecution> run(AgentAction a) async {
    final prep = await executor.prepare(a);
    expect(prep.direct, isFalse, reason: '${a.name} 要先确认');
    return executor.execute(prep);
  }

  Future<Map<String, dynamic>> read(String name, Map<String, dynamic> args) async =>
      (await executor.runRead(action(name, args))).data;
  Matcher fails(String message) =>
      throwsA(isA<AgentActionException>().having((e) => e.message, 'message', contains(message)));

  Future<int> bill({int cents = 10000, int? categoryId, DateTime? at, String title = '外套'}) =>
      BillRepository(db).createBill(
        ledgerId: ledgerId,
        type: BillType.expense,
        amountCents: cents,
        categoryId: categoryId,
        occurredAt: at ?? DateTime(2026, 12, 2, 12),
        title: title,
      );

  Future<List<int>> addImages(AttachmentOwnerType type, int id, int n) =>
      AttachmentRepository(db).addAttachments(
        ownerType: type,
        ownerId: id,
        items: [
          for (var i = 0; i < n; i++)
            NewAttachment(sha256: '$type$i', originalPath: 'o$i', thumbPath: 't$i'),
        ],
      );

  test('存钱目标已删除时，撤销不得单独复活流水', () async {
    final repo = SavingsRepository(db);
    final goal = await repo.createGoal(ledgerId: ledgerId, name: '旅行', targetAmountCents: 10000);
    final entry = await repo.addEntry(goalId: goal, amountCents: 500, occurredAt: DateTime(2026));
    final result = await run(config([{'do': 'savings.entry_delete', 'entry_id': entry}]));
    await repo.deleteGoal(goal);
    await expectLater(executor.undo(result.undo), throwsA(isA<AgentActionException>()));
    expect((await db.select(db.savingsEntries).getSingle()).deletedAt, isNotNull);
  });

  test('看一笔的全部内容；改退款、删退款都能撤销，超过可退金额不让改', () async {
    final id = await bill();
    final refunds = RefundRepository(db);
    final refund = await refunds.addRefund(
      billId: id,
      amountCents: 3000,
      occurredAt: DateTime(2026, 12, 3, 9),
      reason: '尺码不对',
    );
    await addImages(AttachmentOwnerType.refund, refund, 2);

    final data = await read('bill.get', {'bill_id': id});
    expect(data['net_cents'], 7000);
    expect((data['refunds'] as List).single, {
      'refund_id': refund,
      'amount_cents': 3000,
      'time': '2026-12-03 09:00',
      'reason': '尺码不对',
    });
    expect(data['how'], contains('refund.update'));
    await expectLater(executor.runRead(action('bill.get', {'bill_id': 999})), fails('不存在'));

    final changed = await run(action('refund.update', {'refund_id': refund, 'amount_cents': 5000}));
    var now = (await refunds.getRefunds(id)).single;
    expect((now.amount, now.reason), (5000, '尺码不对'));
    await executor.undo(changed.undo);
    expect((await refunds.getRefunds(id)).single.amount, 3000);
    await expectLater(
      executor.prepare(action('refund.update', {'refund_id': refund, 'amount_cents': 10001})),
      fails('可退上限'),
    );
    await expectLater(executor.prepare(action('refund.update', {'refund_id': refund})), fails('没有要改的'));

    final deleted = await run(action('refund.delete', {'refund_id': refund}));
    expect(await refunds.getRefunds(id), isEmpty);
    await executor.undo(deleted.undo);
    now = (await refunds.getRefunds(id)).single;
    expect(now.amount, 3000);
    expect((await AttachmentRepository(db).getAttachments(AttachmentOwnerType.refund, refund)), hasLength(2));

    // 删掉以后又记了一笔别的，两笔加起来超了，就不恢复。
    final again = await run(action('refund.delete', {'refund_id': refund}));
    await refunds.addRefund(billId: id, amountCents: 8000, occurredAt: DateTime(2026, 12, 4));
    await expectLater(executor.undo(again.undo), throwsA(isA<RefundLimitError>()));
  });

  test('确认前退款被别人改过：不动，让用户重新说', () async {
    final id = await bill();
    final refunds = RefundRepository(db);
    final refund = await refunds.addRefund(billId: id, amountCents: 100, occurredAt: DateTime(2026, 12, 3));
    final prep = await executor.prepare(action('refund.update', {'refund_id': refund, 'amount_cents': 200}));
    await refunds.updateRefund(id: refund, amountCents: 300, occurredAt: DateTime(2026, 12, 3), reason: '');
    await expectLater(executor.execute(prep), fails('刚刚被改过'));
    expect((await refunds.getRefunds(id)).single.amount, 300);
  });

  test('图片：删第几张、哪张放最前，能撤销；没有那一张时说清楚', () async {
    final id = await bill();
    final ids = await addImages(AttachmentOwnerType.bill, id, 4);
    Future<List<int>> now() async =>
        [for (final a in await AttachmentRepository(db).getAttachments(AttachmentOwnerType.bill, id)) a.id];
    final done = await run(action('bill.images', {'bill_id': id, 'delete': [2], 'first': [4]}));
    expect(await now(), [ids[3], ids[0], ids[2]]);
    await executor.undo(done.undo);
    expect(await now(), ids);
    await expectLater(executor.prepare(action('bill.images', {'bill_id': id, 'delete': [5]})), fails('一共 4 张'));
    await expectLater(executor.prepare(action('bill.images', {'bill_id': id})), fails('delete 或 first'));
  });

  test('写进时光、改、删都能撤销；点名要看时光才给，之后被人改过的不撤销', () async {
    final repo = MomentRepository(db);
    Future<List<MomentWithImages>> all() => repo.getMoments();
    final added = await run(config([
      {'do': 'moment.add', 'date': '2026-12-20', 'title': '', 'body': '带团子去公园', 'mood': '开心'},
    ]));
    final made = (await all()).single.moment;
    expect((made.body, made.mood, made.occurredAt.day, made.memberId != null), ('带团子去公园', '开心', 20, true));

    // 不点名时不把时光发给 AI；点名才给，并带着写法。
    expect((await read('config.get', {})).keys, isNot(contains('moments')));
    final data = await read('config.get', {'about': ['moments']});
    final listed = ((data['moments'] as List).single as Map).cast<String, dynamic>();
    expect((listed['moment_id'], listed['date'], listed['body']), (made.id, '2026-12-20', '带团子去公园'));
    expect(data['how'], [configHow['moments']]);

    final changed = await run(config([
      {'do': 'moment.update', 'moment_id': made.id, 'body': '带团子去公园，喂了小鹿', 'date': '2026-12-21'},
    ]));
    final after = (await all()).single.moment;
    expect((after.body, after.mood, after.occurredAt.day), ('带团子去公园，喂了小鹿', '开心', 21));
    expect((after.occurredAt.hour, after.occurredAt.minute), (made.occurredAt.hour, made.occurredAt.minute));
    await executor.undo(changed.undo);
    expect(((await all()).single.moment.body, (await all()).single.moment.occurredAt.day), ('带团子去公园', 20));

    final removed = await run(config([{'do': 'moment.delete', 'moment_id': made.id}]));
    expect(await all(), isEmpty);
    await executor.undo(removed.undo);
    expect((await all()).single.moment.body, '带团子去公园');

    await expectLater(executor.prepare(config([{'do': 'moment.add', 'title': '', 'body': ' ', 'mood': ''}])), fails('至少写一样'));
    await expectLater(executor.prepare(config([{'do': 'moment.add', 'body': '野餐', 'mood': '狂喜'}])), fails('mood 只能是'));
    await expectLater(executor.prepare(config([{'do': 'moment.update', 'moment_id': made.id}])), fails('没有要修改的内容'));
    await expectLater(run(config([{'do': 'moment.delete', 'moment_id': 9999}])), fails('没有 9999 这条时光记录'));

    // 助手写完以后用户自己又改了：撤销不能把用户的新内容删掉。
    final current = (await repo.getMoment(made.id))!;
    await repo.updateMoment(
      id: made.id, expected: current, occurredAt: current.moment.occurredAt,
      title: '', body: '用户自己改的', mood: '', imageCount: 0,
    );
    await expectLater(executor.undo(added.undo), fails('这条时光后来又改过'));
    expect((await all()).single.moment.body, '用户自己改的');
  });

  test('助手能放进收藏，能新建一件事、圈进、移出、改名、拆掉，每一步都能撤销', () async {
    final moments = MomentRepository(db);
    final events = EventRepository(db);
    await run(config([
      {'do': 'moment.add', 'kind': 'collect', 'title': '成都三日攻略', 'body': '宽窄巷子早上去', 'mood': ''},
      {'do': 'moment.add', 'date': '2026-12-19', 'title': '', 'body': '带团子看了大熊猫', 'mood': ''},
    ]));
    expect([for (final m in await moments.getMoments()) m.moment.body], ['带团子看了大熊猫']);
    final note = (await moments.getMoments()).single.moment;
    final taxi = await bill(cents: 3200, at: DateTime(2026, 12, 19, 9), title: '打车');
    final lunch = await bill(cents: 16800, at: DateTime(2026, 12, 19, 12), title: '午饭');

    final made = await run(config([{'do': 'event.add', 'name': '周六动物园'}]));
    final attached = await run(config([
      {'do': 'event.attach', 'event': '周六动物园', 'bill_ids': [taxi, lunch], 'moment_ids': [note.id]},
    ]));
    Future<EventDetail> event() async => (await events.getEvents()).single;
    expect(((await event()).spentCents, (await event()).moments.single.moment.body), (20000, '带团子看了大熊猫'));

    // 查的时候三样都给：时光、收藏、一件事，账单用 id 指。
    final data = await read('config.get', {'about': ['moments']});
    expect(((data['collected'] as List).single as Map)['title'], '成都三日攻略');
    final listed = ((data['events'] as List).single as Map).cast<String, dynamic>();
    expect((listed['name'], listed['spent_cents']), ('周六动物园', 20000));
    expect(listed['bill_ids'], unorderedEquals([taxi, lunch]));

    final detached = await run(config([{'do': 'event.detach', 'event': '周六动物园', 'bill_ids': [lunch]}]));
    expect((await event()).spentCents, 3200);
    await executor.undo(detached.undo);
    expect((await event()).spentCents, 20000);

    final renamed = await run(config([{'do': 'event.rename', 'event': '周六动物园', 'name': '动物园的一天'}]));
    expect((await event()).event.title, '动物园的一天');
    await executor.undo(renamed.undo);
    expect((await event()).event.title, '周六动物园');

    final removed = await run(config([{'do': 'event.delete', 'event': '周六动物园'}]));
    expect(await events.getEvents(), isEmpty);
    // 拆掉以后账单和时光都还在；撤销后圈着的东西原样回来。
    expect((await BillRepository(db).getBill(taxi))!.deletedAt, isNull);
    expect(await moments.getMoments(), hasLength(1));
    await executor.undo(removed.undo);
    expect(((await event()).bills.length, (await event()).moments.length), (2, 1));

    // 一件事和它的关联跟时光放在同一张表里，但不能被当成一条时光改掉、删掉。
    final eventId = (await event()).event.id;
    final linkUuid = (await events.getLinks(eventId)).first.uuid;
    final linkId = (await (db.select(db.moments)..where((m) => m.uuid.equals(linkUuid))).getSingle()).id;
    for (final id in [eventId, linkId]) {
      expect(await moments.getMoment(id), isNull);
      await expectLater(run(config([{'do': 'moment.delete', 'moment_id': id}])), fails('没有 $id 这条时光记录'));
      await expectLater(
        run(config([{'do': 'moment.update', 'moment_id': id, 'body': '改成别的'}])),
        fails('没有 $id 这条时光记录'),
      );
    }
    expect(((await event()).event.title, (await event()).bills.length), ('周六动物园', 2));

    await executor.undo(attached.undo);
    expect((await event()).isEmpty, isTrue);
    // 这件事建好以后又改过名、拆过又恢复过，最早那次「新建」就不能再撤销了，免得把后来的改动一起抹掉。
    await expectLater(executor.undo(made.undo), fails('这件事后来又改过'));
    expect(await events.getEvents(), hasLength(1));
    // 刚建的、没动过的可以撤销。
    final fresh = await run(config([{'do': 'event.add', 'name': '搬家'}]));
    expect(await events.getEvents(), hasLength(2));
    await executor.undo(fresh.undo);
    expect([for (final e in await events.getEvents()) e.event.title], ['周六动物园']);

    await expectLater(run(config([{'do': 'event.delete', 'event': '没有的事'}])), fails('没有「没有的事」这件事'));
    await expectLater(executor.prepare(config([{'do': 'event.attach', 'event': '周六动物园'}])), fails('至少写一样'));
    await expectLater(
      executor.prepare(config([{'do': 'moment.add', 'kind': 'event', 'body': '乱写的类型', 'mood': ''}])),
      fails('kind 只能是'),
    );
  });

  test('存入、取出、删一条记录；取的不能比存的多；都能撤销', () async {
    final repo = SavingsRepository(db);
    await repo.createGoal(ledgerId: ledgerId, name: '旅行', targetAmountCents: 1000000);
    Future<int> saved() async => (await repo.getGoalDetails()).single.savedCents;
    final put = await run(config([
      {'do': 'savings.deposit', 'goal': '旅行', 'amount_cents': 50000, 'date': '2026-12-01', 'note': '年终奖'},
      {'do': 'savings.withdraw', 'goal': '旅行', 'amount_cents': 20000},
    ]));
    expect(await saved(), 30000);
    final data = await read('config.get', {'about': ['savings']});
    final entries = ((data['savings'] as List).single as Map)['entries'] as List;
    expect(entries, hasLength(2));
    final first = entries.cast<Map<String, dynamic>>().singleWhere((e) => e['note'] == '年终奖');
    expect((first['date'], first['amount_cents']), ('2026-12-01', 50000));
    await expectLater(
      executor.prepare(config([{'do': 'savings.withdraw', 'goal': '旅行', 'amount_cents': 30001}])),
      fails('最多能取出 ¥300.00'),
    );
    final gone = await run(config([{'do': 'savings.entry_delete', 'entry_id': first['entry_id']}]));
    expect(await saved(), -20000);
    await executor.undo(gone.undo);
    expect(await saved(), 30000);
    await executor.undo(put.undo);
    expect(await saved(), 0);
  });

  test('物品：新建、修改、买入、使用，撤销后库存、花费和记录都回到原来', () async {
    final repo = ItemRepository(db);
    await seedDefaultItemTypes(db);
    Future<ItemDetail> item() async => (await repo.getItemDetails()).single;
    await run(config([
      {
        'do': 'item.add',
        'name': '纸尿裤 L',
        'type': '纸尿裤',
        'quantity': 2,
        'unit': '包',
        'cost_cents': 20000,
        'purchased_at': '2026-12-01',
        'expiry_at': '2027-12-01',
      },
    ]));
    var d = await item();
    expect((d.typeName, d.item.quantity, d.item.unit, d.item.totalCost), ('纸尿裤', 2, '包', 20000));

    final bought = await run(config([{'do': 'item.buy', 'item': '纸尿裤 L', 'quantity': 3, 'amount_cents': 30000}]));
    final used = await run(config([{'do': 'item.use', 'item': '纸尿裤 L', 'quantity': 9}]));
    d = await item();
    expect((d.item.quantity, d.item.usedCount, d.item.totalCost, d.logs.length), (0, 9, 50000, 3));
    final info = ((await read('config.get', {'about': ['items']}))['items'] as List).single as Map;
    expect(info['stock'], '0包');
    expect(info['expiry_at'], '2027-12-01');
    expect(info['per_use_cents'], 50000 ~/ 9);

    await executor.undo(used.undo);
    d = await item();
    expect((d.item.quantity, d.item.usedCount), (5, 0), reason: '库存只有 5 却用了 9，撤销只加回扣掉的 5');
    await executor.undo(bought.undo);
    d = await item();
    expect((d.item.quantity, d.item.totalCost, d.logs.length), (2, 20000, 1));

    final before = d.item;
    final prep = await executor.prepare(
      config([{'do': 'item.update', 'item': '纸尿裤 L', 'quantity': 7, 'location': '阳台柜子', 'expiry_at': ''}]),
    );
    expect([for (final l in prep.diff) l.label], ['「纸尿裤 L」数量', '「纸尿裤 L」存放位置', '「纸尿裤 L」到期日']);
    final edited = await executor.execute(prep);
    d = await item();
    expect((d.item.quantity, d.item.location, d.item.expiryAt, d.item.totalCost), (7, '阳台柜子', null, 20000));
    await executor.undo(edited.undo);
    d = await item();
    expect(d.item.copyWith(rev: before.rev, updatedAt: before.updatedAt), before);
    expect(d.logs, hasLength(1), reason: '调整记录也跟着撤掉');

    await expectLater(
      executor.prepare(config([{'do': 'item.add', 'name': '纸尿裤 L'}])),
      fails('已经有「纸尿裤 L」了'),
    );
    await expectLater(
      executor.prepare(config([{'do': 'item.add', 'name': '杯子', 'type': '没有的类型'}])),
      fails('找不到物品类型'),
    );
  });

  test('账户：期初余额、备注、归属成员', () async {
    final repo = AccountRepository(db);
    final member = (await MemberRepository(db).getMembers()).last;
    await run(config([
      {'do': 'account.add', 'name': '招行信用卡', 'kind': 'credit', 'initial_balance_cents': -120000, 'member': member.name},
    ]));
    Future<Account> card() async => (await repo.getAccounts()).singleWhere((a) => a.name == '招行信用卡');
    var a = await card();
    expect((a.initialBalance, a.memberId), (-120000, member.id));
    final done = await run(config([
      {'do': 'account.update', 'account': '招行信用卡', 'initial_balance_cents': 0, 'note': '尾号 8888', 'member': ''},
    ]));
    a = await card();
    expect((a.initialBalance, a.note, a.memberId, a.name), (0, '尾号 8888', null, '招行信用卡'));
    await executor.undo(done.undo);
    a = await card();
    expect((a.initialBalance, a.note, a.memberId), (-120000, '', member.id));
    final listed = ((await read('config.get', {'about': ['accounts']}))['accounts'] as List)
        .cast<Map<String, dynamic>>()
        .singleWhere((x) => x['name'] == '招行信用卡');
    expect(listed['initial_balance_cents'], -120000);
    expect(listed['member'], member.name);
  });

  test('遮挡词：加、删、撤销；查的时候只告诉 AI 有几个', () async {
    final repo = AiPreferencesRepository(db);
    final added = await run(config([{'do': 'word.add', 'word': '翡翠城'}]));
    expect(await repo.privateWords(ledgerId), ['翡翠城']);
    final data = await read('config.get', {'about': ['private_words']});
    expect(data['private_words'], 1);
    expect(data.toString(), isNot(contains('翡翠城')));
    final removed = await run(config([{'do': 'word.remove', 'word': '翡翠城'}]));
    expect(await repo.privateWords(ledgerId), isEmpty);
    await executor.undo(removed.undo);
    expect(await repo.privateWords(ledgerId), ['翡翠城']);
    await executor.undo(added.undo);
    expect(await repo.privateWords(ledgerId), isEmpty);
    await expectLater(executor.prepare(config([{'do': 'word.add', 'word': '李'}])), fails('2 到'));
    await expectLater(executor.prepare(config([{'do': 'word.remove', 'word': '没有的'}])), fails('没有「没有的」'));
  });

  test('忘掉记住的一家店，能撤销；没记过的说清楚', () async {
    final repo = AiPreferencesRepository(db);
    final cat = (await CategoryRepository(db).getCategories(kind: CategoryKind.expense)).firstWhere((c) => c.name == '奶茶');
    final id = await BillRepository(db).createBill(
      ledgerId: ledgerId,
      type: BillType.expense,
      amountCents: 1800,
      categoryId: cat.id,
      occurredAt: DateTime(2026, 12, 2),
      merchant: '示例茶铺',
      title: '奶茶',
    );
    await repo.learnFromSavedBillId(billId: id, owner: '');
    Future<List<String>> shops() async =>
        [for (final m in await repo.listMemories(ledgerId: ledgerId, owner: '')) m.merchantKey];
    final before = await shops();
    expect(before, hasLength(1));
    final done = await run(action('memory.remove', {'merchant': '示例茶铺'}));
    expect(await shops(), isEmpty);
    await executor.undo(done.undo);
    expect(await shops(), before);
    await expectLater(executor.prepare(action('memory.remove', {'merchant': '没去过'})), fails('没有记住'));
  });

  test('预算花了多少、还剩多少：扣掉退款，算上小分类，只算这个月', () async {
    final now = DateTime.now();
    final cats = await CategoryRepository(db).getCategories(kind: CategoryKind.expense);
    final food = cats.firstWhere((c) => c.name == '餐饮' && c.parentId == null);
    final tea = cats.firstWhere((c) => c.name == '奶茶' && c.parentId == food.id);
    final budgets = BudgetRepository(db);
    await budgets.createBudget(ledgerId: ledgerId, categoryId: food.id, period: BudgetPeriod.monthly, amountCents: 100000);
    await budgets.createBudget(ledgerId: ledgerId, period: BudgetPeriod.monthly, amountCents: 300000);
    final id = await bill(cents: 5000, categoryId: tea.id, at: DateTime(now.year, now.month, 1, 12));
    await RefundRepository(db).addRefund(billId: id, amountCents: 1000, occurredAt: now);
    await bill(cents: 2000, at: DateTime(now.year, now.month, 1, 13));
    await bill(cents: 9900, categoryId: food.id, at: DateTime(now.year, now.month - 1, 15));
    final list = ((await read('config.get', {'about': ['budgets']}))['budgets'] as List).cast<Map<String, dynamic>>();
    final byName = {for (final b in list) b['category']: (b['spent_cents'], b['left_cents'])};
    expect(byName['餐饮'], (4000, 96000));
    expect(byName.length, 2);
    expect(byName.values, contains((6000, 294000)));
  });
  test('助手能把账单标成不计入收支、挂成主从、合成一笔、从回收站放回，每一步都要确认、都能撤销', () async {
    final repo = BillRepository(db);
    final dinner = await bill(cents: 50000, title: '聚餐');
    final cake = await bill(cents: 12000, title: '蛋糕');
    final lent = await bill(cents: 30000, title: '帮同事垫的');
    Future<Bill> row(int id) async => (await repo.getBill(id))!;

    // 写法在 config.get 的 bills 里，回收站里有什么也在那儿。
    final how = (await read('config.get', {'about': ['bills']}))['how'] as List;
    expect(how.single, allOf(contains('bill.exclude'), contains('bill.merge'), contains('bill.link'), contains('bill.restore')));

    // 不计入收支。
    final excluded = await run(config([{'do': 'bill.exclude', 'bill_ids': [lent, cake], 'excluded': true}]));
    expect(((await row(lent)).excluded, (await row(cake)).excluded, (await row(dinner)).excluded), (true, true, false));
    final query = await read('bill.query', {'type': 'expense'});
    final summary = ((query['ranges'] as List).single as Map)['summary'] as Map;
    expect((summary['expense'], summary['excluded_count']), ('500.00', 2));
    await expectLater(
      run(config([{'do': 'bill.exclude', 'bill_ids': [lent], 'excluded': true}])),
      fails('本来就不计入收支'),
    );
    await executor.undo(excluded.undo);
    expect(((await row(lent)).excluded, (await row(cake)).excluded), (false, false));

    // 主从账单。
    final linked = await run(config([{'do': 'bill.link', 'main_id': dinner, 'sub_ids': [cake, lent]}]));
    final mainUuid = (await row(dinner)).uuid;
    expect(((await row(cake)).mainUuid, (await row(lent)).mainUuid), (mainUuid, mainUuid));
    await expectLater(
      run(config([{'do': 'bill.link', 'main_id': cake, 'sub_ids': [lent]}])),
      fails('自己是从账单'),
    );
    final unlinked = await run(config([{'do': 'bill.unlink', 'bill_ids': [lent]}]));
    expect((await row(lent)).mainUuid, isNull);
    await executor.undo(unlinked.undo);
    expect((await row(lent)).mainUuid, mainUuid);
    await executor.undo(linked.undo);
    expect(((await row(cake)).mainUuid, (await row(lent)).mainUuid), (null, null));

    // 合并：合不了的说清原因；合成以后其余的进回收站；撤销原样回来。
    await expectLater(run(config([{'do': 'bill.merge', 'bill_ids': [dinner]}])), fails('至少写 2 个'));
    await expectLater(run(config([{'do': 'bill.merge', 'bill_ids': [dinner, 99999]}])), fails('没有 99999 这笔账单'));
    final merged = await run(config([{'do': 'bill.merge', 'bill_ids': [dinner, cake]}]));
    expect((await row(dinner)).amount, 62000);
    expect(await repo.getBill(cake), isNull);
    var trash = (await read('config.get', {'about': ['bills']}))['trash'] as List;
    expect([for (final t in trash) (t as Map)['bill_id']], [cake]);
    await executor.undo(merged.undo);
    expect(((await row(dinner)).amount, (await row(cake)).amount), (50000, 12000));

    // 从回收站放回：只认三天内删的。
    await repo.softDeleteBill(lent);
    trash = (await read('config.get', {'about': ['bills']}))['trash'] as List;
    expect(((trash.single as Map)['bill_id'], (trash.single as Map)['title']), (lent, '帮同事垫的'));
    await expectLater(run(config([{'do': 'bill.restore', 'bill_ids': [dinner]}])), fails('回收站里没有'));
    final restored = await run(config([{'do': 'bill.restore', 'bill_ids': [lent]}]));
    expect((await row(lent)).amount, 30000);
    await executor.undo(restored.undo);
    expect(await repo.getBill(lent), isNull);
  });
}
