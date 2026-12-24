import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/repositories/tag_repository.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase db;
  late TagRepository repo;
  late int ledgerId;
  late int billId;

  setUp(() async {
    db = AppDatabase(NativeDatabase.memory(), deviceId: 'device-tags');
    await seedIfNeeded(db, now: DateTime(2026, 12, 1));
    repo = TagRepository(db);
    final ledger = (await db.select(db.ledgers).get()).first;
    ledgerId = ledger.id;
    final cat = (await db.select(db.categories).get())
        .firstWhere((c) => c.name == '奶茶' && c.kind == CategoryKind.expense);
    billId = await BillRepository(db).createBill(
      ledgerId: ledgerId,
      type: BillType.expense,
      amountCents: 1200,
      categoryId: cat.id,
      account: '微信支付',
      occurredAt: DateTime(2026, 12, 18, 12),
      merchant: '测试商户',
    );
  });

  tearDown(() async {
    await db.close();
  });

  test('两级标签：新建、同名/三级校验、重命名、拖动重排与按一级筛选含二级', () async {
    final topA = await repo.createTag(ledgerId: ledgerId, name: '饮食');
    final topB = await repo.createTag(ledgerId: ledgerId, name: '日常');
    final childMilkTea = await repo.createTag(ledgerId: ledgerId, name: '奶茶', parentId: topA);
    final childCoffee = await repo.createTag(ledgerId: ledgerId, name: '咖啡', parentId: topA);

    // 最多两级；同一级下重名拒绝；不同层级同名允许。
    await expectLater(
      repo.createTag(ledgerId: ledgerId, name: '三级', parentId: childMilkTea),
      throwsArgumentError,
    );
    await expectLater(
      repo.createTag(ledgerId: ledgerId, name: '奶茶', parentId: topA),
      throwsStateError,
    );
    final topMilkTea = await repo.createTag(ledgerId: ledgerId, name: '奶茶');
    expect(topMilkTea, greaterThan(0));

    // 重命名。
    await repo.renameTag(id: childMilkTea, name: '珍珠奶茶');
    expect((await repo.getTags()).firstWhere((t) => t.id == childMilkTea).name, '珍珠奶茶');

    // 一级、二级都支持重排。
    await repo.reorderSiblings(
      parentId: null,
      ledgerId: ledgerId,
      orderedIds: [topB, topMilkTea, topA],
    );
    final tops = (await repo.getTags()).where((t) => t.parentId == null).toList();
    expect(tops.map((t) => t.id).toList(), [topB, topMilkTea, topA]);
    await repo.reorderSiblings(parentId: topA, orderedIds: [childCoffee, childMilkTea]);
    expect(
      (await repo.getTags()).where((t) => t.parentId == topA).map((t) => t.id).toList(),
      [childCoffee, childMilkTea],
    );

    // 筛选展开：选一级包含它下面的二级；选二级只有自己。
    expect(await repo.tagIdsWithChildren(topA), {topA, childMilkTea, childCoffee});
    expect(await repo.tagIdsWithChildren(childMilkTea), {childMilkTea});

    // 账单只挂子标签：按一级标签筛选也能命中，按无关标签不命中。
    await repo.setTagsForBill(billId, [childMilkTea]);
    final rangeStart = DateTime(2026, 12, 1);
    final rangeEnd = DateTime(2027, 1, 1);
    final parents = await repo.tagIdsWithChildren(topA);
    expect(parents, contains(childMilkTea));
    final hitByParent = await BillRepository(db).getBillList(
      start: rangeStart,
      end: rangeEnd,
      tagId: topA,
    );
    expect(hitByParent.map((it) => it.bill.id), [billId]);
    final hitByChild = await BillRepository(db).getBillList(
      start: rangeStart,
      end: rangeEnd,
      tagId: childMilkTea,
    );
    expect(hitByChild.map((it) => it.bill.id), [billId]);
    final hitByOther = await BillRepository(db).getBillList(
      start: rangeStart,
      end: rangeEnd,
      tagId: topB,
    );
    expect(hitByOther, isEmpty);
  });

  test('删除一级标签：移走二级标签或连同二级一并删除，都移除账单关联', () async {
    final parent = await repo.createTag(ledgerId: ledgerId, name: '饮品');
    final child1 = await repo.createTag(ledgerId: ledgerId, name: '奶茶', parentId: parent);
    final child2 = await repo.createTag(ledgerId: ledgerId, name: '咖啡', parentId: parent);
    await repo.setTagsForBill(billId, [child1, child2]);

    // 移走二级标签再删一级：子标签变成一级，账单关联被移除。
    await repo.deleteTag(parent, childAction: TagDeleteAction.promoteChildren);
    final afterPromote = await repo.getTags();
    expect(afterPromote.any((t) => t.id == parent), isFalse);
    expect(afterPromote.firstWhere((t) => t.id == child1).parentId, isNull);
    expect(afterPromote.firstWhere((t) => t.id == child2).parentId, isNull);
    expect(
      (await repo.getTagsForBill(billId)).map((t) => t.id).toSet(),
      {child1, child2},
      reason: '移为一级的二级标签仍保留在账单上，只删除一级标签自身的关联',
    );

    // 连同二级标签一起删除：父子都消失，账单关联清空。
    final parent2 = await repo.createTag(ledgerId: ledgerId, name: '周末');
    final child3 = await repo.createTag(ledgerId: ledgerId, name: '电影', parentId: parent2);
    await repo.setTagsForBill(billId, [parent2, child3]);
    expect(
      (await repo.getTagsForBill(billId)).map((t) => t.id).toSet(),
      {parent2, child3},
    );
    await repo.deleteTag(parent2, childAction: TagDeleteAction.cascade);
    final afterCascade = await repo.getTags();
    expect(afterCascade.any((t) => t.id == parent2 || t.id == child3), isFalse);
    expect(await repo.getTagsForBill(billId), isEmpty);

    // 已删除标签不再参与筛选。
    final hit = await BillRepository(db).getBillList(
      start: DateTime(2026, 12, 1),
      end: DateTime(2027, 1, 1),
      tagId: parent2,
    );
    expect(hit, isEmpty);
  });

  test('二级标签可以改挂到另一个一级标签；有子标签的一级标签不能再成为子标签', () async {
    final a = await repo.createTag(ledgerId: ledgerId, name: '饮食');
    final b = await repo.createTag(ledgerId: ledgerId, name: '日常');
    final milkTea = await repo.createTag(ledgerId: ledgerId, name: '奶茶', parentId: a);
    await repo.reparentTag(id: milkTea, parentId: b);
    expect((await repo.getTags()).firstWhere((t) => t.id == milkTea).parentId, b);
    // 移为一级
    await repo.reparentTag(id: milkTea, parentId: null);
    expect((await repo.getTags()).firstWhere((t) => t.id == milkTea).parentId, isNull);
    // 一级「饮食」下面有子标签后不能再挂到别的标签下
    final tea = await repo.createTag(ledgerId: ledgerId, name: '茶', parentId: a);
    expect(tea, greaterThan(0));
    await expectLater(repo.reparentTag(id: a, parentId: b), throwsStateError);
    // 目标存在同级重名时拒绝
    await repo.createTag(ledgerId: ledgerId, name: '奶茶', parentId: b);
    await expectLater(repo.reparentTag(id: milkTea, parentId: b), throwsStateError);
  });
}
