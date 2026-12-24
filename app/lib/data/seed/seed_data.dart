import 'package:drift/drift.dart';
import 'package:uuid/uuid.dart';

import '../../core/icons/icon_catalog.dart';
import '../accounts/account_defaults.dart';
import '../database/app_database.dart';
import '../database/tables.dart';

/// 预置分类定义。
class SeedCategory {
  const SeedCategory(this.name, this.iconRef, [this.children = const []]);

  final String name;
  final String iconRef;
  final List<SeedCategory> children;
}

/// 预置的支出分类（最多两级）。
const List<SeedCategory> expenseCategories = [
  SeedCategory('餐饮', 'meal', [
    SeedCategory('正餐', 'meal'),
    SeedCategory('奶茶', 'milk-tea'),
    SeedCategory('咖啡', 'coffee'),
    SeedCategory('零食', 'snack'),
    SeedCategory('水果', 'fruit'),
  ]),
  SeedCategory('购物', 'clothes', [
    SeedCategory('衣服', 'clothes'),
    SeedCategory('日用', 'daily'),
    SeedCategory('美妆', 'beauty'),
  ]),
  SeedCategory('交通', 'transport'),
  SeedCategory('居家', 'rent', [
    SeedCategory('房租', 'rent'),
    SeedCategory('水电', 'utilities'),
  ]),
  SeedCategory('医疗', 'medical'),
  SeedCategory('娱乐', 'entertainment'),
  SeedCategory('育儿', 'baby'),
  SeedCategory('宠物', 'pet'),
  SeedCategory('人情红包', 'red-packet'),
  SeedCategory('旅行', 'travel'),
  SeedCategory('数码', 'digital'),
  SeedCategory('学习', 'study'),
  SeedCategory('运动', 'sports'),
  SeedCategory('其他', 'other'),
];

/// 预置的收入分类（与支出分类分开管理）。
const List<SeedCategory> incomeCategories = [
  SeedCategory('工资', 'salary', [
    SeedCategory('月薪', 'salary'),
    SeedCategory('奖金', 'salary'),
  ]),
  SeedCategory('理财', 'finance', [
    SeedCategory('利息', 'finance'),
    SeedCategory('分红', 'finance'),
  ]),
  SeedCategory('退款', 'refund'),
  SeedCategory('人情', 'red-packet', [
    SeedCategory('红包', 'red-packet'),
    SeedCategory('礼金', 'red-packet'),
  ]),
  SeedCategory('其他', 'other', [
    SeedCategory('兼职', 'other'),
    SeedCategory('闲置', 'other'),
  ]),
];

/// 首次启动时写入默认账本、两位成员（我 / 她）和支出 / 收入两套两级分类。
/// 已经初始化过则什么都不做（幂等）。
Future<void> seedIfNeeded(
  AppDatabase db, {
  DateTime? now,
  String ledgerName = '我们的账本',
  String? ledgerUuid,
}) async {
  final existing = await (db.select(db.ledgers)..limit(1)).get();
  if (existing.isNotEmpty) return;

  final ts = now ?? DateTime.now();
  const uuid = Uuid();

  await db.transaction(() async {
    final ledgerId = await db.into(db.ledgers).insert(
          LedgersCompanion.insert(
            uuid: ledgerUuid ?? uuid.v4(),
            name: ledgerName,
            currency: const Value('CNY'),
            createdAt: ts,
            updatedAt: ts,
            deviceId: Value(db.deviceId),
          ),
        );

    await db.into(db.members).insert(
          MembersCompanion.insert(
            uuid: uuid.v4(),
            ledgerId: ledgerId,
            name: '我',
            colorSlot: const Value(0),
            sortOrder: const Value(0),
            isDefault: const Value(true),
            createdAt: ts,
            updatedAt: ts,
            deviceId: Value(db.deviceId),
          ),
        );
    await db.into(db.members).insert(
          MembersCompanion.insert(
            uuid: uuid.v4(),
            ledgerId: ledgerId,
            name: '她',
            colorSlot: const Value(1),
            sortOrder: const Value(1),
            isDefault: const Value(false),
            createdAt: ts,
            updatedAt: ts,
            deviceId: Value(db.deviceId),
          ),
        );

    Future<int> insertCategory(
      SeedCategory seed, {
      required CategoryKind kind,
      required int? parentId,
      required int sort,
    }) {
      final icon = resolveBuiltinIcon(seed.iconRef);
      return db.into(db.categories).insert(
            CategoriesCompanion.insert(
              uuid: uuid.v4(),
              ledgerId: ledgerId,
              parentId: Value(parentId),
              kind: Value(kind),
              name: seed.name,
              iconType: const Value('builtin'),
              iconRef: Value(icon.ref),
              colorSlot: Value(icon.colorSlot),
              sort: Value(sort),
              createdAt: ts,
              updatedAt: ts,
              deviceId: Value(db.deviceId),
            ),
          );
    }

    Future<void> seedTree(List<SeedCategory> tree, CategoryKind kind) async {
      for (var i = 0; i < tree.length; i++) {
        final top = tree[i];
        final topId = await insertCategory(top, kind: kind, parentId: null, sort: i);
        for (var j = 0; j < top.children.length; j++) {
          await insertCategory(
            top.children[j],
            kind: kind,
            parentId: topId,
            sort: j,
          );
        }
      }
    }

    await seedTree(expenseCategories, CategoryKind.expense);
    await seedTree(incomeCategories, CategoryKind.income);
    // 预置资产账户（确定性 uuid，两台手机各自初始化也会合并成同一批账户）。
    // 和账本在同一个事务：中途被杀时下次整个重来，不会有账本却没有账户。
    await backfillAccounts(db, now: ts);
  });
}
