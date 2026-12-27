import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:uuid/uuid.dart';

import '../../core/utils/tag_color.dart';
import '../database/app_database.dart';

/// 删除一级标签时，对下面二级标签的处理方式。
enum TagDeleteAction {
  /// 连同二级标签一起删除（它们的账单关联也一起移除）。
  cascade,

  /// 二级标签升级为一级标签（移走），只删除一级标签本身。
  promoteChildren,
}

/// 标签及账单-标签关联。v4 起标签最多两级（`parentId` 为空是一级标签）。
class TagRepository {
  TagRepository(this.db);

  final AppDatabase db;
  static const _uuid = Uuid();

  Future<List<Tag>> getTags() {
    final query = db.select(db.tags)
      ..where((t) => t.deletedAt.isNull())
      ..orderBy([
        (t) => OrderingTerm.asc(t.sort),
        (t) => OrderingTerm.asc(t.id),
      ]);
    return query.get();
  }

  Stream<List<Tag>> watchTags() {
    final query = db.select(db.tags)
      ..where((t) => t.deletedAt.isNull())
      ..orderBy([
        (t) => OrderingTerm.asc(t.sort),
        (t) => OrderingTerm.asc(t.id),
      ]);
    return query.watch();
  }

  Future<Tag?> _getActive(int id) {
    return (db.select(db.tags)
          ..where((t) => t.id.equals(id) & t.deletedAt.isNull()))
        .getSingleOrNull();
  }

  Future<List<Tag>> _activeChildren(int parentId) {
    return (db.select(db.tags)
          ..where((t) => t.parentId.equals(parentId) & t.deletedAt.isNull())
          ..orderBy([
            (t) => OrderingTerm.asc(t.sort),
            (t) => OrderingTerm.asc(t.id),
          ]))
        .get();
  }

  Future<void> _ensureNameAvailable({
    required int ledgerId,
    required int? parentId,
    required String name,
    int? excludeId,
  }) async {
    final rows = await (db.select(db.tags)
          ..where((t) {
            Expression<bool> e = t.ledgerId.equals(ledgerId) &
                t.name.equals(name) &
                t.deletedAt.isNull();
            return parentId == null
                ? e & t.parentId.isNull()
                : e & t.parentId.equals(parentId);
          }))
        .get();
    if (rows.any((t) => t.id != excludeId)) {
      throw StateError('同一级下已存在同名标签「$name」');
    }
  }

  Future<int> _nextSort(int ledgerId, int? parentId) async {
    final maxSort = db.tags.sort.max();
    final query = db.selectOnly(db.tags)
      ..addColumns([maxSort])
      ..where(db.tags.ledgerId.equals(ledgerId) &
          db.tags.deletedAt.isNull() &
          (parentId == null
              ? db.tags.parentId.isNull()
              : db.tags.parentId.equals(parentId)));
    final row = await query.getSingleOrNull();
    final max = row?.read(maxSort);
    return (max ?? -1) + 1;
  }

  Future<int> createTag({
    required int ledgerId,
    required String name,
    int? parentId,
    String emoji = '',
    String color = '',
    int colorSlot = 0,
    int? sort,
  }) => db.transaction(() async {
    final trimmed = name.trim();
    if (trimmed.isEmpty) {
      throw ArgumentError.value(name, 'name', '标签名不能为空');
    }
    if (parentId != null) {
      final parent = await _getActive(parentId);
      if (parent == null) throw StateError('上级标签不存在');
      if (parent.parentId != null) throw ArgumentError('标签最多两级');
    }
    await _ensureNameAvailable(
      ledgerId: ledgerId,
      parentId: parentId,
      name: trimmed,
    );
    final resolvedSort = sort ?? await _nextSort(ledgerId, parentId);
    final now = DateTime.now();
    return db.into(db.tags).insert(
          TagsCompanion.insert(
            uuid: _uuid.v4(),
            ledgerId: ledgerId,
            parentId: Value(parentId),
            name: trimmed,
            emoji: Value(emoji.trim()),
            color: Value(normalizeTagColorHex(color)),
            colorSlot: Value(colorSlot),
            sort: Value(resolvedSort),
            createdAt: now,
            updatedAt: now,
            deviceId: Value(db.deviceId),
          ),
        );
  });

  Future<void> renameTag({
    required int id,
    required String name,
    String? emoji,
    String? color,
  }) => db.transaction(() async {
    final trimmed = name.trim();
    if (trimmed.isEmpty) {
      throw ArgumentError.value(name, 'name', '标签名不能为空');
    }
    final current = await _getActive(id);
    if (current == null) throw StateError('标签不存在或已删除');
    final nextEmoji = emoji == null ? current.emoji : emoji.trim();
    final nextColor = color == null ? current.color : normalizeTagColorHex(color);
    if (trimmed == current.name &&
        nextEmoji == current.emoji &&
        nextColor == current.color) {
      return;
    }
    if (trimmed != current.name) {
      await _ensureNameAvailable(
        ledgerId: current.ledgerId,
        parentId: current.parentId,
        name: trimmed,
        excludeId: id,
      );
    }
    final now = DateTime.now();
    await (db.update(db.tags)..where((t) => t.id.equals(id))).write(
      TagsCompanion(
        name: Value(trimmed),
        emoji: Value(nextEmoji),
        color: Value(nextColor),
        updatedAt: Value(now),
        rev: Value(current.rev + 1),
      ),
    );
  });

  /// 调整标签所属层级：只允许把二级标签移为一级（`parentId = null`），
  /// 或者把没有子标签的一级标签移到另一个一级标签下。
  Future<void> reparentTag({required int id, required int? parentId}) => db.transaction(() async {
    final current = await _getActive(id);
    if (current == null) throw StateError('标签不存在或已删除');
    if (current.parentId == parentId) return;
    if (parentId != null) {
      if (parentId == id) throw ArgumentError('不能把标签挂到自己下面');
      final children = await _activeChildren(id);
      if (children.isNotEmpty) throw StateError('这个标签下面还有二级标签，不能再移到其他标签下');
      final parent = await _getActive(parentId);
      if (parent == null) throw StateError('目标上级标签不存在');
      if (parent.parentId != null) throw ArgumentError('标签最多两级');
    }
    await _ensureNameAvailable(
      ledgerId: current.ledgerId,
      parentId: parentId,
      name: current.name,
      excludeId: id,
    );
    final now = DateTime.now();
    await (db.update(db.tags)..where((t) => t.id.equals(id))).write(
      TagsCompanion(
        parentId: Value(parentId),
        updatedAt: Value(now),
        rev: Value(current.rev + 1),
      ),
    );
  });

  /// 按用户拖拽后的顺序重写同一级的 `sort`。
  /// [orderedIds] 必须恰好包含当前这一级全部未删除标签，不能重复或遗漏。
  Future<void> reorderSiblings({
    int? parentId,
    int? ledgerId,
    required List<int> orderedIds,
  }) => db.transaction(() async {
    final query = db.select(db.tags)
      ..where((t) {
        Expression<bool> e = t.deletedAt.isNull();
        if (ledgerId != null) e = e & t.ledgerId.equals(ledgerId);
        return parentId == null
            ? e & t.parentId.isNull()
            : e & t.parentId.equals(parentId);
      });
    final current = await query.get();
    final byId = {for (final t in current) t.id: t};
    if (orderedIds.length != current.length ||
        orderedIds.toSet().length != orderedIds.length ||
        !orderedIds.every(byId.containsKey)) {
      throw ArgumentError('orderedIds 必须恰好包含当前同一级的全部未删除标签，且不能重复');
    }
    final now = DateTime.now();
    for (var i = 0; i < orderedIds.length; i++) {
      final tag = byId[orderedIds[i]]!;
      await (db.update(db.tags)..where((t) => t.id.equals(tag.id))).write(
        TagsCompanion(
          sort: Value(i),
          updatedAt: Value(now),
          rev: Value(tag.rev + 1),
        ),
      );
    }
  });

  /// 删除标签（软删除）并移除它的账单关联。
  ///
  /// 一级标签下还有二级标签时，按 [childAction] 一并删除或先把二级标签移为一级。
  Future<void> deleteTag(
    int id, {
    TagDeleteAction childAction = TagDeleteAction.cascade,
  }) => db.transaction(() async {
    final current = await _getActive(id);
    if (current == null) return;
    final now = DateTime.now();
    final children = await _activeChildren(id);
    final idsToDelete = <int>[id];
    if (children.isNotEmpty) {
      if (childAction == TagDeleteAction.cascade) {
        idsToDelete.addAll(children.map((c) => c.id));
      } else {
        for (final child in children) {
          await (db.update(db.tags)..where((t) => t.id.equals(child.id))).write(
            TagsCompanion(
              parentId: const Value(null),
              updatedAt: Value(now),
              rev: Value(child.rev + 1),
            ),
          );
        }
      }
    }
    final links = await (db.select(db.billTags)
          ..where((bt) => bt.tagId.isIn(idsToDelete) & bt.deletedAt.isNull()))
        .get();
    for (final link in links) {
      await (db.update(db.billTags)..where((bt) => bt.id.equals(link.id))).write(
        BillTagsCompanion(
          deletedAt: Value(now),
          updatedAt: Value(now),
          rev: Value(link.rev + 1),
        ),
      );
    }
    await _replaceRuleTags(current.ledgerId, {
      for (final t in [current, ...children])
        if (idsToDelete.contains(t.id)) t.uuid,
    });
    for (final tagId in idsToDelete) {
      final tag = tagId == id ? current : children.firstWhere((c) => c.id == tagId);
      await (db.update(db.tags)..where((t) => t.id.equals(tag.id))).write(
        TagsCompanion(
          deletedAt: Value(now),
          updatedAt: Value(now),
          rev: Value(tag.rev + 1),
        ),
      );
    }
  });

  /// 把 [fromId]（连同一级标签下的二级标签）合并到 [toId]：
  /// 带旧标签的账单都加上目标标签（已有的不重复加），再软删除旧标签和关联。
  /// 返回受影响的账单数。
  Future<int> mergeTag({required int fromId, required int toId}) => db.transaction(() async {
    if (fromId == toId) throw ArgumentError('合并目标不能是要删除的标签');
    final from = await _getActive(fromId);
    if (from == null) throw StateError('标签不存在或已删除');
    final target = await _getActive(toId);
    if (target == null) throw StateError('目标标签不存在或已删除');
    final children = await _activeChildren(fromId);
    final sourceIds = [fromId, for (final c in children) c.id];
    if (sourceIds.contains(toId)) {
      throw ArgumentError('合并目标不能是要删除的标签');
    }
    final now = DateTime.now();
    final links = await (db.select(db.billTags)
          ..where((bt) => bt.tagId.isIn(sourceIds) & bt.deletedAt.isNull()))
        .get();
    final byBill = <int, List<BillTag>>{};
    for (final link in links) {
      byBill.putIfAbsent(link.billId, () => []).add(link);
    }
    var affected = 0;
    for (final entry in byBill.entries) {
      final billId = entry.key;
      final bill = await (db.select(db.bills)
            ..where((b) => b.id.equals(billId) & b.deletedAt.isNull()))
          .getSingleOrNull();
      if (bill == null) continue;
      affected++;
      final active = await (db.select(db.billTags)
            ..where((bt) => bt.billId.equals(billId) & bt.deletedAt.isNull()))
          .get();
      final hasTarget = active.any((l) => l.tagId == toId);
      if (!hasTarget) {
        await db.into(db.billTags).insert(
              BillTagsCompanion.insert(
                uuid: _uuid.v4(),
                billId: billId,
                tagId: toId,
                createdAt: now,
                updatedAt: now,
                deviceId: Value(db.deviceId),
              ),
            );
      }
      for (final link in entry.value) {
        await (db.update(db.billTags)..where((bt) => bt.id.equals(link.id))).write(
          BillTagsCompanion(
            deletedAt: Value(now),
            updatedAt: Value(now),
            rev: Value(link.rev + 1),
          ),
        );
      }
      await (db.update(db.bills)..where((b) => b.id.equals(billId))).write(
        BillsCompanion(updatedAt: Value(now), rev: Value(bill.rev + 1)),
      );
    }
    // 周期规则按 uuid 记标签模板，不换的话下一期就没有标签了。
    await _replaceRuleTags(
      from.ledgerId,
      {for (final t in [from, ...children]) t.uuid},
      to: target.uuid,
    );
    for (final tag in [...children, from]) {
      await (db.update(db.tags)..where((t) => t.id.equals(tag.id))).write(
        TagsCompanion(
          deletedAt: Value(now),
          updatedAt: Value(now),
          rev: Value(tag.rev + 1),
        ),
      );
    }
    return affected;
  });

  /// 周期规则模板里的 [from] 换成 [to]（null 为去掉），换完不留重复。
  Future<void> _replaceRuleTags(int ledgerId, Set<String> from, {String? to}) async {
    final rules = await (db.select(db.recurringRules)
          ..where((r) => r.ledgerId.equals(ledgerId) & r.deletedAt.isNull()))
        .get();
    for (final rule in rules) {
      final List<String> uuids;
      try {
        uuids = (jsonDecode(rule.tagUuids) as List).cast<String>().toList();
      } catch (_) {
        continue; // 模板标签损坏时不动它，生成账单时本来就按无标签处理。
      }
      if (!uuids.any(from.contains)) continue;
      final next = <String>{
        for (final uuid in uuids)
          if (!from.contains(uuid)) uuid else ?to,
      };
      await (db.update(db.recurringRules)..where((r) => r.id.equals(rule.id))).write(
        RecurringRulesCompanion(
          tagUuids: Value(jsonEncode(next.toList())),
          updatedAt: Value(DateTime.now()),
          rev: Value(rule.rev + 1),
        ),
      );
    }
  }

  Future<void> softDeleteTag(int id) => deleteTag(id);

  /// 筛选时用：选中一级标签要包含它下面所有二级标签的 id；选中二级标签只有它自己。
  Future<Set<int>> tagIdsWithChildren(int tagId) async {
    final all = await getTags();
    Tag? selected;
    for (final t in all) {
      if (t.id == tagId) {
        selected = t;
        break;
      }
    }
    if (selected == null) return {tagId};
    return {
      tagId,
      for (final t in all)
        if (t.parentId == tagId) t.id,
    };
  }

  Future<List<Tag>> getTagsForBill(int billId) async {
    final rows = await (db.select(db.billTags).join([
      innerJoin(db.tags, db.tags.id.equalsExp(db.billTags.tagId)),
    ])
          ..where(
            db.billTags.billId.equals(billId) &
                db.billTags.deletedAt.isNull() &
                db.tags.deletedAt.isNull(),
          ))
        .get();
    final tags = rows.map((row) => row.readTable(db.tags)).toList();
    tags.sort((a, b) {
      final cmp = a.sort.compareTo(b.sort);
      return cmp != 0 ? cmp : a.id.compareTo(b.id);
    });
    return tags;
  }

  /// 用 [tagIds] 替换某账单的标签（旧的软删除，新的插入）。
  Future<void> setTagsForBill(int billId, List<int> tagIds) => db.transaction(() async {
    final bill = await (db.select(db.bills)
          ..where((b) => b.id.equals(billId) & b.deletedAt.isNull()))
        .getSingleOrNull();
    if (bill == null) {
      throw StateError('账单不存在或已删除');
    }
    final now = DateTime.now();
    final activeLinks = await (db.select(db.billTags)
          ..where((bt) => bt.billId.equals(billId) & bt.deletedAt.isNull()))
        .get();
    for (final link in activeLinks) {
      await (db.update(db.billTags)..where((bt) => bt.id.equals(link.id))).write(
        BillTagsCompanion(
          deletedAt: Value(now),
          updatedAt: Value(now),
          rev: Value(link.rev + 1),
        ),
      );
    }
    for (final tagId in tagIds.toSet()) {
      await db.into(db.billTags).insert(
            BillTagsCompanion.insert(
              uuid: _uuid.v4(),
              billId: billId,
              tagId: tagId,
              createdAt: now,
              updatedAt: now,
              deviceId: Value(db.deviceId),
            ),
          );
    }
    await (db.update(db.bills)..where((b) => b.id.equals(billId))).write(
      BillsCompanion(
        updatedAt: Value(now),
        rev: Value(bill.rev + 1),
      ),
    );
  });
}
