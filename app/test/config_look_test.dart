import 'package:chengtuan_ledger/ai/agent_actions.dart';
import 'package:chengtuan_ledger/ai/agent_config_actions.dart';
import 'package:chengtuan_ledger/ai/assistant_api.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/repositories/account_repository.dart';
import 'package:chengtuan_ledger/data/repositories/category_repository.dart';
import 'package:chengtuan_ledger/data/repositories/item_repository.dart';
import 'package:chengtuan_ledger/data/repositories/recurring_repository.dart';
import 'package:chengtuan_ledger/data/repositories/savings_repository.dart';
import 'package:chengtuan_ledger/data/repositories/tag_repository.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

/// 排序、图标、颜色：直接做，能撤销。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase db;
  late AgentActionExecutor executor;
  late int ledgerId;

  setUp(() async {
    db = AppDatabase(NativeDatabase.memory(), deviceId: 'look');
    await seedIfNeeded(db, now: DateTime(2026, 12, 1));
    ledgerId = (await db.select(db.ledgers).get()).first.id;
    executor = AgentActionExecutor(db);
  });
  tearDown(() => db.close());

  AgentAction update(List<Map<String, dynamic>> changes) =>
      AgentAction(id: 'a1', name: 'config.update', risk: 'L2', arguments: {'changes': changes});

  Future<List<String>> expenseTops() async => [
    for (final c in await CategoryRepository(db).getCategories(kind: CategoryKind.expense))
      if (c.parentId == null) c.name,
  ];
  Future<List<String>> accounts() async => [for (final a in await AccountRepository(db).getAccounts()) a.name];

  test('排序：写的排到最前，其他先后不变；撤销回到原样，期间新加的排在后面', () async {
    final before = await expenseTops();
    final picked = [before[3], before[1]];
    final prep = await executor.prepare(
      update([
        {'do': 'category.sort', 'kind': 'expense', 'first': picked},
      ]),
    );
    expect(prep.direct, isTrue);
    expect(await expenseTops(), before, reason: '准备时只试算，不写');
    final done = await executor.execute(prep);
    final rest = [...before]..removeWhere(picked.contains);
    expect(await expenseTops(), [...picked, ...rest]);
    await CategoryRepository(db).createCategory(ledgerId: ledgerId, kind: CategoryKind.expense, name: '宠物用品');
    await executor.undo(done.undo);
    expect(await expenseTops(), [...before, '宠物用品']);
  });

  test('排序：小分类、标签、账户、物品类型都行；名字不在同一级时说清楚', () async {
    final tags = TagRepository(db);
    final top = await tags.createTag(ledgerId: ledgerId, name: '出行');
    for (final n in ['云南', '西藏', '新疆']) {
      await tags.createTag(ledgerId: ledgerId, name: n, parentId: top);
    }
    for (final n in ['耗材', '玩具']) {
      await ItemRepository(db).createType(ledgerId: ledgerId, name: n);
    }
    final accountsBefore = await accounts();
    final exec = await executor.execute(
      await executor.prepare(
        update([
          {'do': 'tag.sort', 'parent': '出行', 'first': ['新疆']},
          {'do': 'account.sort', 'first': [accountsBefore.last]},
          {'do': 'item_type.sort', 'first': ['玩具']},
          {'do': 'category.sort', 'parent': '餐饮', 'first': ['奶茶']},
        ]),
      ),
    );
    Future<List<String>> children() async =>
        [for (final t in await tags.getTags()) if (t.parentId == top) t.name];
    expect(await children(), ['新疆', '云南', '西藏']);
    expect((await accounts()).first, accountsBefore.last);
    await executor.undo(exec.undo);
    expect(await children(), ['云南', '西藏', '新疆']);
    expect(await accounts(), accountsBefore);

    await expectLater(
      executor.prepare(update([{'do': 'category.sort', 'first': ['奶茶']}])),
      throwsA(isA<AgentActionException>().having((e) => e.message, 'message', contains('同一级里没有「奶茶」'))),
    );
  });

  test('图标、标签颜色和表情、账户颜色：改好、撤销都对，其他内容不动', () async {
    await TagRepository(db).createTag(ledgerId: ledgerId, name: '旅行', emoji: '✈️', color: '#112233');
    final account = (await AccountRepository(db).getAccounts()).first;
    final prep = await executor.prepare(
      update([
        {'do': 'category.icon', 'category': '餐饮/奶茶', 'icon': '宠物'},
        {'do': 'tag.style', 'tag': '旅行', 'color': '#ff8800'},
        {'do': 'account.color', 'account': account.name, 'color': (account.colorSlot + 1) % 4 + 1},
      ]),
    );
    expect(prep.direct, isTrue);
    expect(prep.diff, hasLength(3));
    final exec = await executor.execute(prep);
    Future<Category> tea() async =>
        (await db.select(db.categories).get()).singleWhere((c) => c.name == '奶茶' && c.parentId != null);
    Future<Tag> tag() async => (await TagRepository(db).getTags()).singleWhere((t) => t.name == '旅行');
    final teaNow = await tea();
    expect((await tag()).emoji, '✈️', reason: '没说要改表情');
    expect((await tag()).color.toLowerCase(), '#ff8800');
    final accountNow = (await AccountRepository(db).getAccount(account.id))!;
    expect(accountNow.colorSlot, (account.colorSlot + 1) % 4);
    expect(accountNow.copyWith(colorSlot: account.colorSlot, rev: account.rev, updatedAt: account.updatedAt), account);

    await executor.undo(exec.undo);
    expect((await tea()).iconRef, isNot(teaNow.iconRef));
    expect((await tag()).color, '#112233');
    expect((await AccountRepository(db).getAccount(account.id))!.colorSlot, account.colorSlot);
  });

  test('和要确认的改动混在一起时，整张都要确认', () async {
    final prep = await executor.prepare(
      update([
        {'do': 'account.sort', 'first': [(await accounts()).last]},
        {'do': 'tag.add', 'name': '新标签'},
      ]),
    );
    expect(prep.direct, isFalse);
  });

  test('写得不对：图标名、颜色、账户颜色、表情', () async {
    Future<void> bad(Map<String, dynamic> change, String message) => expectLater(
      executor.prepare(update([change])),
      throwsA(isA<AgentActionException>().having((e) => e.message, 'message', contains(message))),
    );
    await bad({'do': 'category.icon', 'category': '餐饮', 'icon': '飞碟'}, '没有「飞碟」图标');
    await bad({'do': 'tag.style', 'tag': 'x', 'color': '红'}, '#RRGGBB');
    await bad({'do': 'tag.style', 'tag': 'x', 'emoji': '🎉🎉'}, '一个表情');
    await bad({'do': 'account.color', 'account': 'x', 'color': 9}, '1 到 4');
  });

  test('没写要改什么：账户、周期记账、存钱目标都报错，不当成改好了', () async {
    final account = (await accounts()).first;
    await SavingsRepository(db).createGoal(ledgerId: ledgerId, name: "旅行", targetAmountCents: 10000);
    await RecurringRepository(db).createRule(
      ledgerId: ledgerId,
      title: '房租',
      type: BillType.expense,
      amountCents: 300000,
      frequency: RecurringFrequency.monthly,
      startDate: DateTime(2026, 12, 1),
    );
    for (final change in [
      {'do': 'account.update', 'account': account},
      {'do': 'recurring.update', 'rule': '房租'},
      {'do': 'savings.update', 'goal': '旅行'},
    ]) {
      await expectLater(executor.prepare(update([change])), throwsA(isA<AgentActionException>()), reason: '$change');
    }
  });

  test('config.get 只回要看的几类，少用的写法跟着一起给', () async {
    Future<Map<String, dynamic>> get(List<String> about) async => (await executor.runRead(
      AgentAction(id: 'g', name: 'config.get', risk: 'L0', arguments: {'about': about}),
    )).data;
    final tags = await get(['tags', 'recurring']);
    expect(tags.keys, unorderedEquals(['tags', 'recurring', 'how']));
    expect(tags['how'], [configHow['recurring']]);
    expect((await get([])).keys, containsAll(['expense_categories', 'accounts', 'savings', 'items']));
    await expectLater(get(['x']), throwsA(isA<AgentActionException>()));
  });
}
