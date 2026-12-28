import 'package:drift/drift.dart';
import 'package:uuid/uuid.dart';

import '../../core/utils/dates.dart';
import '../database/app_database.dart';
import '../database/tables.dart';
import '../database/write_marks.dart';
import 'edit_conflict.dart';
import 'stream_utils.dart';

/// 物品类型的确定性 uuid 命名空间（和账户同一个命名空间，前缀不同）：
/// 两台设备各自补默认类型时得到同一个 uuid，同步时合并成一份。
const String itemTypeUuidNamespace = '6ba7b811-9dad-11d1-80b4-00c04fd430c8';
const _uuid = Uuid();

String itemTypeUuidForName(String name) =>
    _uuid.v5(itemTypeUuidNamespace, 'item_type|${name.trim()}');

/// 默认物品类型。
const List<String> defaultItemTypes = [
  '纸尿裤',
  '衣服',
  '婴儿纸',
  '奶瓶',
  '化妆品',
  '其他',
];

/// 为每个账本补齐默认物品类型。幂等；可在启动 / 打开物品页时调用。
Future<void> seedDefaultItemTypes(AppDatabase db, {DateTime? now}) async {
  final ts = now ?? DateTime.now();
  final nowSec = ts.millisecondsSinceEpoch ~/ 1000;
  var inserted = false;
  // 修复旧版本误把毫秒当秒写入的 item_types 时间（会导致同步时间戳超过 RFC3339 年份上限）。
  const badThreshold = 100000000000; // 约公元 5138 年（秒）
  final bad = await db.customSelect(
    'SELECT COUNT(*) AS c FROM item_types WHERE created_at > ? OR updated_at > ?',
    variables: [
      Variable.withInt(badThreshold),
      Variable.withInt(badThreshold),
    ],
  ).getSingle();
  if ((bad.read<int>('c')) > 0) {
    await db.customStatement(
      'UPDATE item_types SET created_at = created_at / 1000, '
      'updated_at = updated_at / 1000, rev = rev + 1 '
      'WHERE created_at > ? OR updated_at > ?',
      [badThreshold, badThreshold],
    );
    // 旧版本可能残留过 applying_remote 标记，当时的改动没入队，这里显式补上。
    await db.customStatement(
      "INSERT OR IGNORE INTO sync_outbox (table_name, row_uuid) "
      "SELECT 'item_types', uuid FROM item_types WHERE deleted_at IS NULL",
    );
    inserted = true;
  }
  final ledgers = await db
      .customSelect('SELECT id FROM ledgers WHERE deleted_at IS NULL ORDER BY id')
      .get();
  for (final l in ledgers) {
    final ledgerId = l.read<int>('id');
    var maxSort = -1;
    final existingRows = await db.customSelect(
      'SELECT name, sort FROM item_types WHERE ledger_id = ? AND deleted_at IS NULL',
      variables: [Variable.withInt(ledgerId)],
    ).get();
    final names = <String>{};
    for (final r in existingRows) {
      names.add(r.read<String>('name'));
      final s = r.read<int>('sort');
      if (s > maxSort) maxSort = s;
    }
    final missing = [for (final name in defaultItemTypes) if (!names.contains(name)) name];
    if (missing.isEmpty) continue;
    final deleted = await db.deletedInVersions('item_types', missing.map(itemTypeUuidForName));
    // 自动补的默认类型不能盖掉别的设备上改过的同一条。
    await db.stampingOrigin(() async {
      for (final name in missing) {
        if (deleted.contains(itemTypeUuidForName(name))) continue;
        maxSort++;
        await db.customStatement(
          'INSERT OR IGNORE INTO item_types (uuid, ledger_id, name, sort, '
          'created_at, updated_at, device_id) VALUES (?, ?, ?, ?, ?, ?, ?)',
          [itemTypeUuidForName(name), ledgerId, name, maxSort, nowSec, nowSec, db.deviceId],
        );
        inserted = true;
      }
    });
  }
  if (inserted) {
    db.markTablesUpdated([db.itemTypes]);
  }
}

/// 物品 + 类型名 + 日志汇总。
class ItemDetail {
  const ItemDetail({
    required this.item,
    required this.typeName,
    required this.logs,
    this.attachments = const [],
  });

  final Item item;
  final String typeName;

  /// 按发生时间倒序。
  final List<ItemLog> logs;

  /// 物品图片附件（按 sortKey 升序）。
  final List<Attachment> attachments;

  List<ItemLog> get buyLogs =>
      logs.where((l) => l.kind == 'buy' || l.kind == 'create').toList();
  List<ItemLog> get useLogs => logs.where((l) => l.kind == 'use').toList();

  int get companionDays {
    final diff = DateTime.now().difference(item.purchasedAt).inDays;
    return diff < 0 ? 0 : diff;
  }

  int get effectiveDays {
    final d = companionDays;
    return d < 1 ? 1 : d;
  }

  /// 当前次均成本：累计花费 / max(已使用次数, 1)。
  int get perUseCents =>
      item.totalCost ~/ (item.usedCount > 0 ? item.usedCount : 1);

  /// 当前日均成本：累计花费 / max(已陪伴天数, 1)。
  int get perDayCents => item.totalCost ~/ effectiveDays;

  /// 当前库存均价：累计花费 / max(当前库存, 1)。
  int get averageCents =>
      item.totalCost ~/ (item.quantity > 0 ? item.quantity : 1);

  bool get usesDays => item.trackingMode == 'days';

  /// 目标成本达成度（0..1）：实际成本 ≤ 目标 → 100%，否则 目标 / 实际。
  double get targetProgress {
    final target = item.targetCost;
    if (target <= 0) return 0;
    final actual = usesDays ? perDayCents : perUseCents;
    if (actual <= 0) return 1;
    if (actual <= target) return 1;
    return (target / actual).clamp(0.0, 1.0);
  }

  int? get daysToExpiry {
    final exp = item.expiryAt;
    if (exp == null) return null;
    return calendarDaysBetween(DateTime.now(), exp);
  }
}

/// 物品管理：类型、物品、日志。
class ItemRepository {
  ItemRepository(this.db);

  final AppDatabase db;

  Future<List<ItemType>> getTypes() {
    return (db.select(db.itemTypes)
          ..where((t) => t.deletedAt.isNull())
          ..orderBy([
            (t) => OrderingTerm.asc(t.sort),
            (t) => OrderingTerm.asc(t.id),
          ]))
        .get();
  }

  Stream<List<ItemType>> watchTypes() => watchWithTableUpdates(db, getTypes);

  Future<int> createType({required int ledgerId, required String name}) async {
    final trimmed = name.trim();
    if (trimmed.isEmpty) {
      throw ArgumentError.value(name, 'name', '类型名称不能为空');
    }
    final existing = await getTypes();
    if (existing.any((t) => t.name == trimmed)) {
      throw StateError('已存在同名类型「$trimmed」');
    }
    final now = DateTime.now();
    return db.into(db.itemTypes).insert(
          ItemTypesCompanion.insert(
            uuid: _uuid.v4(),
            ledgerId: ledgerId,
            name: trimmed,
            sort: Value(existing.length),
            createdAt: now,
            updatedAt: now,
            deviceId: Value(db.deviceId),
          ),
        );
  }

  Future<void> renameType(int id, String name) async {
    final trimmed = name.trim();
    if (trimmed.isEmpty) {
      throw ArgumentError.value(name, 'name', '类型名称不能为空');
    }
    final current = await (db.select(db.itemTypes)
          ..where((t) => t.id.equals(id) & t.deletedAt.isNull()))
        .getSingleOrNull();
    if (current == null) throw StateError('类型不存在或已删除');
    if (current.name == trimmed) return;
    final all = await getTypes();
    if (all.any((t) => t.id != id && t.name == trimmed)) {
      throw StateError('已存在同名类型「$trimmed」');
    }
    final now = DateTime.now();
    await (db.update(db.itemTypes)..where((t) => t.id.equals(id))).write(
      ItemTypesCompanion(
        name: Value(trimmed),
        updatedAt: Value(now),
        rev: Value(current.rev + 1),
      ),
    );
  }

  Future<void> deleteType(int id) async {
    final current = await (db.select(db.itemTypes)
          ..where((t) => t.id.equals(id) & t.deletedAt.isNull()))
        .getSingleOrNull();
    if (current == null) return;
    final now = DateTime.now();
    await db.transaction(() async {
      final items = await (db.select(db.items)
            ..where((i) => i.typeId.equals(id) & i.deletedAt.isNull()))
          .get();
      for (final item in items) {
        await (db.update(db.items)..where((i) => i.id.equals(item.id))).write(
          ItemsCompanion(
            typeId: const Value(null),
            updatedAt: Value(now),
            deviceId: Value(db.deviceId),
            rev: Value(item.rev + 1),
          ),
        );
      }
      await (db.update(db.itemTypes)..where((t) => t.id.equals(id))).write(
        ItemTypesCompanion(
          deletedAt: Value(now),
          updatedAt: Value(now),
          rev: Value(current.rev + 1),
        ),
      );
    });
  }

  Future<void> reorderTypes(List<int> orderedIds) async {
    final all = await getTypes();
    final byId = {for (final t in all) t.id: t};
    final now = DateTime.now();
    await db.transaction(() async {
      for (var i = 0; i < orderedIds.length; i++) {
        final t = byId[orderedIds[i]];
        if (t == null) continue;
        await (db.update(db.itemTypes)..where((x) => x.id.equals(t.id))).write(
          ItemTypesCompanion(
            sort: Value(i),
            updatedAt: Value(now),
            rev: Value(t.rev + 1),
          ),
        );
      }
    });
  }

  Future<List<ItemDetail>> getItemDetails() async {
    final types = await getTypes();
    final typeName = {for (final t in types) t.id: t.name};
    final items = await (db.select(db.items)
          ..where((i) => i.deletedAt.isNull() & i.archived.equals(false))
          ..orderBy([
            (i) => OrderingTerm.asc(i.sort),
            (i) => OrderingTerm.desc(i.purchasedAt),
            (i) => OrderingTerm.desc(i.id),
          ]))
        .get();
    if (items.isEmpty) return const [];
    final ids = items.map((i) => i.id).toList();
    final logs = await (db.select(db.itemLogs)
          ..where((l) => l.deletedAt.isNull() & l.itemId.isIn(ids))
          ..orderBy([
            (l) => OrderingTerm.desc(l.occurredAt),
            (l) => OrderingTerm.desc(l.id),
          ]))
        .get();
    final byItem = <int, List<ItemLog>>{};
    for (final l in logs) {
      byItem.putIfAbsent(l.itemId, () => []).add(l);
    }
    return [
      for (final item in items)
        ItemDetail(
          item: item,
          typeName: item.typeId == null ? '未分类' : (typeName[item.typeId] ?? '未分类'),
          logs: byItem[item.id] ?? const [],
        ),
    ];
  }

  Stream<List<ItemDetail>> watchItemDetails() =>
      watchWithTableUpdates(db, getItemDetails);

  Future<ItemDetail?> getItemDetail(int id) async {
    final item = await (db.select(db.items)
          ..where((i) => i.id.equals(id) & i.deletedAt.isNull()))
        .getSingleOrNull();
    if (item == null) return null;
    final types = await getTypes();
    String typeName = '未分类';
    if (item.typeId != null) {
      for (final t in types) {
        if (t.id == item.typeId) typeName = t.name;
      }
    }
    final logs = await (db.select(db.itemLogs)
          ..where((l) => l.itemId.equals(id) & l.deletedAt.isNull())
          ..orderBy([
            (l) => OrderingTerm.desc(l.occurredAt),
            (l) => OrderingTerm.desc(l.id),
          ]))
        .get();
    final attachments = await (db.select(db.attachments)
          ..where((a) =>
              a.ownerType.equalsValue(AttachmentOwnerType.item) &
              a.ownerId.equals(id) &
              a.deletedAt.isNull())
          ..orderBy([
            (a) => OrderingTerm.asc(a.sortKey),
            (a) => OrderingTerm.asc(a.id),
          ]))
        .get();
    return ItemDetail(
      item: item,
      typeName: typeName,
      logs: logs,
      attachments: attachments,
    );
  }

  Stream<ItemDetail?> watchItemDetail(int id) =>
      watchWithTableUpdates(db, () => getItemDetail(id));

  Future<int> createItem({
    required int ledgerId,
    int? typeId,
    required String name,
    String brand = '',
    String spec = '',
    String unit = '件',
    int quantity = 1,
    int totalCostCents = 0,
    required DateTime purchasedAt,
    String channel = '',
    String location = '',
    DateTime? expiryAt,
    String trackingMode = 'count',
    int targetCostCents = 0,
    int colorSlot = 0,
  }) async {
    final trimmed = name.trim();
    if (trimmed.isEmpty) {
      throw ArgumentError.value(name, 'name', '物品名称不能为空');
    }
    final now = DateTime.now();
    return db.transaction(() async {
      final id = await db.into(db.items).insert(
            ItemsCompanion.insert(
              uuid: _uuid.v4(),
              ledgerId: ledgerId,
              typeId: Value(typeId),
              name: trimmed,
              brand: Value(brand.trim()),
              spec: Value(spec.trim()),
              unit: Value(unit.trim().isEmpty ? '件' : unit.trim()),
              quantity: Value(quantity < 0 ? 0 : quantity),
              totalCost: Value(totalCostCents < 0 ? 0 : totalCostCents),
              purchasedAt: purchasedAt,
              channel: Value(channel.trim()),
              location: Value(location.trim()),
              expiryAt: Value(expiryAt),
              trackingMode: Value(trackingMode == 'days' ? 'days' : 'count'),
              targetCost: Value(targetCostCents < 0 ? 0 : targetCostCents),
              colorSlot: Value(colorSlot),
              sort: Value(now.millisecondsSinceEpoch),
              createdAt: now,
              updatedAt: now,
              deviceId: Value(db.deviceId),
            ),
          );
      final qty = quantity < 0 ? 0 : quantity;
      final cost = totalCostCents < 0 ? 0 : totalCostCents;
      await db.into(db.itemLogs).insert(
            ItemLogsCompanion.insert(
              uuid: _uuid.v4(),
              itemId: id,
              kind: const Value('create'),
              deltaQuantity: Value(qty),
              amount: Value(cost),
              unitPrice: Value(qty > 0 ? cost ~/ qty : cost),
              occurredAt: purchasedAt,
              createdAt: now,
              updatedAt: now,
              deviceId: Value(db.deviceId),
            ),
          );
      return id;
    });
  }

  /// 返回调整记录的 id；库存和花费都不用调整时为空。
  Future<int?> updateItem({
    required int id,
    Item? expected,
    int? typeId,
    required String name,
    String brand = '',
    String spec = '',
    String unit = '件',
    int quantity = 1,
    int totalCostCents = 0,
    required DateTime purchasedAt,
    String channel = '',
    String location = '',
    DateTime? expiryAt,
    String trackingMode = 'count',
    int targetCostCents = 0,
  }) async {
    final trimmed = name.trim();
    if (trimmed.isEmpty) {
      throw ArgumentError.value(name, 'name', '物品名称不能为空');
    }
    final now = DateTime.now();
    final q = quantity < 0 ? 0 : quantity;
    final c = totalCostCents < 0 ? 0 : totalCostCents;
    return db.transaction(() async {
      // 读当前值也要在事务里，并发改同一件物品才不会互相盖掉。
      final current = await (db.select(db.items)
            ..where((i) => i.id.equals(id) & i.deletedAt.isNull()))
          .getSingleOrNull();
      if (expected != null && !sameContent(current, expected)) throw const EditConflict('物品');
      if (current == null) throw StateError('物品不存在或已删除');
      await (db.update(db.items)..where((i) => i.id.equals(id))).write(
        ItemsCompanion(
          typeId: Value(typeId),
          name: Value(trimmed),
          brand: Value(brand.trim()),
          spec: Value(spec.trim()),
          unit: Value(unit.trim().isEmpty ? '件' : unit.trim()),
          quantity: Value(q),
          totalCost: Value(c),
          purchasedAt: Value(purchasedAt),
          channel: Value(channel.trim()),
          location: Value(location.trim()),
          expiryAt: Value(expiryAt),
          trackingMode: Value(trackingMode == 'days' ? 'days' : 'count'),
          targetCost: Value(targetCostCents < 0 ? 0 : targetCostCents),
          updatedAt: Value(now),
          deviceId: Value(db.deviceId),
          rev: Value(current.rev + 1),
        ),
      );
      // 手动改花费也留流水，改完和流水之和对得上，同步重算才不会把它和别人的补货弄混。
      var amount = 0;
      if (c != current.totalCost) {
        final sum = db.itemLogs.amount.sum();
        final row = await (db.selectOnly(db.itemLogs)
              ..addColumns([sum])
              ..where(db.itemLogs.itemId.equals(id) & db.itemLogs.deletedAt.isNull()))
            .getSingle();
        amount = c - (row.read(sum) ?? 0);
      }
      final delta = q - current.quantity;
      if (delta != 0 || amount != 0) {
        return db.into(db.itemLogs).insert(
              ItemLogsCompanion.insert(
                uuid: _uuid.v4(),
                itemId: id,
                kind: const Value('adjust'),
                deltaQuantity: Value(delta),
                amount: Value(amount),
                occurredAt: now,
                createdAt: now,
                updatedAt: now,
                deviceId: Value(db.deviceId),
              ),
            );
      }
      return null;
    });
  }

  /// 只改物品名称，别的字段和库存日志都不动。
  Future<void> renameItem(int id, String name) async {
    final trimmed = name.trim();
    if (trimmed.isEmpty) {
      throw ArgumentError.value(name, 'name', '物品名称不能为空');
    }
    await db.transaction(() async {
      final current = await (db.select(db.items)
            ..where((i) => i.id.equals(id) & i.deletedAt.isNull()))
          .getSingleOrNull();
      if (current == null) throw StateError('物品不存在或已删除');
      if (current.name == trimmed) return;
      await (db.update(db.items)..where((i) => i.id.equals(id))).write(
        ItemsCompanion(
          name: Value(trimmed),
          updatedAt: Value(DateTime.now()),
          deviceId: Value(db.deviceId),
          rev: Value(current.rev + 1),
        ),
      );
    });
  }

  Future<int> addBuy({
    required int itemId,
    required int quantity,
    required int amountCents,
    required DateTime occurredAt,
    String note = '',
  }) async {
    if (quantity <= 0) {
      throw ArgumentError.value(quantity, 'quantity', '买入数量必须大于 0');
    }
    if (amountCents < 0) {
      throw ArgumentError.value(amountCents, 'amountCents', '金额不能为负');
    }
    final now = DateTime.now();
    return db.transaction(() async {
      // 库存和累计成本的读改写放在同一个事务里，否则并发补货会互相盖掉。
      final current = await (db.select(db.items)
            ..where((i) => i.id.equals(itemId) & i.deletedAt.isNull()))
          .getSingleOrNull();
      if (current == null) throw StateError('物品不存在或已删除');
      await (db.update(db.items)..where((i) => i.id.equals(itemId))).write(
        ItemsCompanion(
          quantity: Value(current.quantity + quantity),
          totalCost: Value(current.totalCost + amountCents),
          updatedAt: Value(now),
          deviceId: Value(db.deviceId),
          rev: Value(current.rev + 1),
        ),
      );
      return db.into(db.itemLogs).insert(
            ItemLogsCompanion.insert(
              uuid: _uuid.v4(),
              itemId: itemId,
              kind: const Value('buy'),
              deltaQuantity: Value(quantity),
              amount: Value(amountCents),
              unitPrice: Value(amountCents ~/ quantity),
              note: Value(note.trim()),
              occurredAt: occurredAt,
              createdAt: now,
              updatedAt: now,
              deviceId: Value(db.deviceId),
            ),
          );
    });
  }

  Future<int> addUse({
    required int itemId,
    int quantity = 1,
    required DateTime occurredAt,
    String note = '',
  }) async {
    if (quantity <= 0) {
      throw ArgumentError.value(quantity, 'quantity', '使用数量必须大于 0');
    }
    final now = DateTime.now();
    return db.transaction(() async {
      // 和补货一样，先读库存再写要在同一个事务里。
      final current = await (db.select(db.items)
            ..where((i) => i.id.equals(itemId) & i.deletedAt.isNull()))
          .getSingleOrNull();
      if (current == null) throw StateError('物品不存在或已删除');
      final left = current.quantity - quantity;
      await (db.update(db.items)..where((i) => i.id.equals(itemId))).write(
        ItemsCompanion(
          quantity: Value(left < 0 ? 0 : left),
          usedCount: Value(current.usedCount + quantity),
          updatedAt: Value(now),
          deviceId: Value(db.deviceId),
          rev: Value(current.rev + 1),
        ),
      );
      return db.into(db.itemLogs).insert(
            ItemLogsCompanion.insert(
              uuid: _uuid.v4(),
              itemId: itemId,
              kind: const Value('use'),
              deltaQuantity: Value(-quantity),
              note: Value(note.trim()),
              occurredAt: occurredAt,
              createdAt: now,
              updatedAt: now,
              deviceId: Value(db.deviceId),
            ),
          );
    });
  }

  /// 撤销一条买入、使用或调整记录；库存由调用方改回去。
  Future<void> removeLog(int id) async {
    await db.transaction(() async {
      final log = await (db.select(db.itemLogs)..where((l) => l.id.equals(id) & l.deletedAt.isNull()))
          .getSingleOrNull();
      if (log == null) return;
      final now = DateTime.now();
      await (db.update(db.itemLogs)..where((l) => l.id.equals(id))).write(
        ItemLogsCompanion(
          deletedAt: Value(now),
          updatedAt: Value(now),
          deviceId: Value(db.deviceId),
          rev: Value(log.rev + 1),
        ),
      );
    });
  }

  Future<void> deleteItem(int id) async {
    final now = DateTime.now();
    await db.transaction(() async {
      final current = await (db.select(db.items)
            ..where((i) => i.id.equals(id) & i.deletedAt.isNull()))
          .getSingleOrNull();
      if (current == null) return;
      final logs = await (db.select(db.itemLogs)
            ..where((l) => l.itemId.equals(id) & l.deletedAt.isNull()))
          .get();
      for (final l in logs) {
        await (db.update(db.itemLogs)..where((t) => t.id.equals(l.id))).write(
          ItemLogsCompanion(
            deletedAt: Value(now),
            updatedAt: Value(now),
            deviceId: Value(db.deviceId),
            rev: Value(l.rev + 1),
          ),
        );
      }
      await (db.update(db.items)..where((i) => i.id.equals(id))).write(
        ItemsCompanion(
          deletedAt: Value(now),
          updatedAt: Value(now),
          deviceId: Value(db.deviceId),
          rev: Value(current.rev + 1),
        ),
      );
    });
  }
}
