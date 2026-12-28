import 'package:drift/drift.dart';
import 'package:uuid/uuid.dart';

import '../database/app_database.dart';
import '../database/tables.dart';
import 'edit_conflict.dart';
import 'stream_utils.dart';

/// 一个存钱目标 + 它的流水 + 已存金额。
class SavingsGoalDetail {
  const SavingsGoalDetail({
    required this.goal,
    required this.entries,
    required this.savedCents,
    this.attachments = const [],
  });

  final SavingsGoal goal;

  /// 按发生时间倒序。
  final List<SavingsEntry> entries;
  final int savedCents;

  /// 目标图片附件（按 sortKey 升序）。
  final List<Attachment> attachments;

  int get targetCents => goal.targetAmount;
  int get remainingCents => targetCents - savedCents;

  /// 取出比存入多出的金额（分）。多端各自取款合并后会出现，大于 0 就是「待核对」。
  int get overdrawnCents => savedCents < 0 ? -savedCents : 0;
  double get progress {
    if (targetCents <= 0) return 0;
    return (savedCents / targetCents).clamp(0.0, 1.0);
  }

  bool get isCompleted => targetCents > 0 && savedCents >= targetCents;
}

class SavingsBalanceError extends StateError {
  SavingsBalanceError(this.availableCents) : super('余额不足，请核对可取金额');

  final int availableCents;
}

/// 存钱计划：目标 + 存入 / 取出流水。
class SavingsRepository {
  SavingsRepository(this.db);

  final AppDatabase db;
  static const _uuid = Uuid();

  Future<List<SavingsGoalDetail>> getGoalDetails() async {
    final goals = await (db.select(db.savingsGoals)
          ..where((g) => g.deletedAt.isNull() & g.archived.equals(false))
          ..orderBy([
            (g) => OrderingTerm.asc(g.sort),
            (g) => OrderingTerm.asc(g.id),
          ]))
        .get();
    if (goals.isEmpty) return const [];
    final ids = goals.map((g) => g.id).toList();
    final entries = await (db.select(db.savingsEntries)
          ..where(
            (e) => e.deletedAt.isNull() & e.goalId.isIn(ids),
          )
          ..orderBy([
            (e) => OrderingTerm.desc(e.occurredAt),
            (e) => OrderingTerm.desc(e.id),
          ]))
        .get();
    final byGoal = <int, List<SavingsEntry>>{};
    for (final e in entries) {
      byGoal.putIfAbsent(e.goalId, () => []).add(e);
    }
    final atts = await (db.select(db.attachments)
          ..where((a) =>
              a.ownerType.equalsValue(AttachmentOwnerType.savingsGoal) &
              a.ownerId.isIn(ids) &
              a.deletedAt.isNull())
          ..orderBy([
            (a) => OrderingTerm.asc(a.sortKey),
            (a) => OrderingTerm.asc(a.id),
          ]))
        .get();
    final attsByGoal = <int, List<Attachment>>{};
    for (final a in atts) {
      attsByGoal.putIfAbsent(a.ownerId, () => []).add(a);
    }
    return [
      for (final g in goals)
        SavingsGoalDetail(
          goal: g,
          entries: byGoal[g.id] ?? const [],
          savedCents: (byGoal[g.id] ?? const <SavingsEntry>[])
              .fold<int>(0, (sum, e) => sum + e.amount),
          attachments: attsByGoal[g.id] ?? const [],
        ),
    ];
  }

  Stream<List<SavingsGoalDetail>> watchGoalDetails() =>
      watchWithTableUpdates(db, getGoalDetails);

  /// 余额为负、等着核对的目标。
  Future<List<SavingsGoalDetail>> getOverdrawnGoals() async =>
      [for (final g in await getGoalDetails()) if (g.overdrawnCents > 0) g];

  Stream<List<SavingsGoalDetail>> watchOverdrawnGoals() =>
      watchWithTableUpdates(db, getOverdrawnGoals);

  Future<int> createGoal({
    required int ledgerId,
    required String name,
    required int targetAmountCents,
    DateTime? deadline,
    String note = '',
    int colorSlot = 0,
  }) async {
    final trimmed = name.trim();
    if (trimmed.isEmpty) {
      throw ArgumentError.value(name, 'name', '存钱目标名称不能为空');
    }
    if (targetAmountCents <= 0) {
      throw ArgumentError.value(targetAmountCents, 'targetAmountCents', '目标金额必须大于 0');
    }
    final now = DateTime.now();
    return db.transaction(() async {
      final maxSort = db.savingsGoals.sort.max();
      final row = await (db.selectOnly(db.savingsGoals)
            ..addColumns([maxSort])
            ..where(db.savingsGoals.ledgerId.equals(ledgerId) &
                db.savingsGoals.deletedAt.isNull()))
          .getSingleOrNull();
      final sort = (row?.read(maxSort) ?? -1) + 1;
      return db.into(db.savingsGoals).insert(
            SavingsGoalsCompanion.insert(
              uuid: _uuid.v4(),
              ledgerId: ledgerId,
              name: trimmed,
              targetAmount: targetAmountCents,
              deadline: Value(deadline),
              note: Value(note.trim()),
              colorSlot: Value(colorSlot),
              sort: Value(sort),
              createdAt: now,
              updatedAt: now,
              deviceId: Value(db.deviceId),
            ),
          );
    });
  }

  Future<void> updateGoal({
    required int id,
    SavingsGoal? expected,
    required String name,
    required int targetAmountCents,
    DateTime? deadline,
    String note = '',
  }) async {
    final trimmed = name.trim();
    if (trimmed.isEmpty) {
      throw ArgumentError.value(name, 'name', '存钱目标名称不能为空');
    }
    if (targetAmountCents <= 0) {
      throw ArgumentError.value(targetAmountCents, 'targetAmountCents', '目标金额必须大于 0');
    }
    final now = DateTime.now();
    await db.transaction(() async {
      // 读当前值也在事务里，并发修改同一个目标才不会互相盖掉。
      final current = await (db.select(db.savingsGoals)
            ..where((g) => g.id.equals(id) & g.deletedAt.isNull()))
          .getSingleOrNull();
      if (expected != null && !sameContent(current, expected)) throw const EditConflict('存钱目标');
      if (current == null) throw StateError('存钱目标不存在或已删除');
      await (db.update(db.savingsGoals)..where((g) => g.id.equals(id))).write(
        SavingsGoalsCompanion(
          name: Value(trimmed),
          targetAmount: Value(targetAmountCents),
          deadline: Value(deadline),
          note: Value(note.trim()),
          updatedAt: Value(now),
          rev: Value(current.rev + 1),
        ),
      );
    });
  }

  Future<void> deleteGoal(int id) async {
    final now = DateTime.now();
    await db.transaction(() async {
      final current = await (db.select(db.savingsGoals)
            ..where((g) => g.id.equals(id) & g.deletedAt.isNull()))
          .getSingleOrNull();
      if (current == null) return;
      final entries = await (db.select(db.savingsEntries)
            ..where((e) => e.goalId.equals(id) & e.deletedAt.isNull()))
          .get();
      for (final e in entries) {
        await (db.update(db.savingsEntries)..where((t) => t.id.equals(e.id))).write(
          SavingsEntriesCompanion(
            deletedAt: Value(now),
            updatedAt: Value(now),
            rev: Value(e.rev + 1),
          ),
        );
      }
      await (db.update(db.savingsGoals)..where((g) => g.id.equals(id))).write(
        SavingsGoalsCompanion(
          deletedAt: Value(now),
          updatedAt: Value(now),
          rev: Value(current.rev + 1),
        ),
      );
    });
  }

  Future<int> addEntry({
    required int goalId,
    required int amountCents,
    required DateTime occurredAt,
    String note = '',
  }) async {
    if (amountCents == 0) {
      throw ArgumentError.value(amountCents, 'amountCents', '金额不能为 0');
    }
    final now = DateTime.now();
    return db.transaction(() async {
      // 目标和流水一起读改写，避免并发的存入/取出把目标的版本号盖掉。
      final goal = await (db.select(db.savingsGoals)
            ..where((g) => g.id.equals(goalId) & g.deletedAt.isNull()))
          .getSingleOrNull();
      if (goal == null) throw StateError('存钱目标不存在或已删除');
      // 弹窗打开后余额仍可能改变，取款与余额核对必须在同一个本地事务里完成。
      if (amountCents < 0) {
        final entries = db.savingsEntries;
        final total = entries.amount.sum();
        final row = await (db.selectOnly(entries)
              ..addColumns([total])
              ..where(entries.goalId.equals(goalId) & entries.deletedAt.isNull()))
            .getSingle();
        final available = row.read(total) ?? 0;
        if (available + amountCents < 0) throw SavingsBalanceError(available);
      }
      final id = await db.into(db.savingsEntries).insert(
            SavingsEntriesCompanion.insert(
              uuid: _uuid.v4(),
              goalId: goalId,
              amount: amountCents,
              occurredAt: occurredAt,
              note: Value(note.trim()),
              createdAt: now,
              updatedAt: now,
              deviceId: Value(db.deviceId),
            ),
          );
      await (db.update(db.savingsGoals)..where((g) => g.id.equals(goalId))).write(
        SavingsGoalsCompanion(
          updatedAt: Value(now),
          rev: Value(goal.rev + 1),
        ),
      );
      return id;
    });
  }

  Future<void> deleteEntry(int entryId) async {
    await db.transaction(() async {
      final current = await (db.select(db.savingsEntries)
            ..where((e) => e.id.equals(entryId) & e.deletedAt.isNull()))
          .getSingleOrNull();
      if (current == null) return;
      final now = DateTime.now();
      await (db.update(db.savingsEntries)..where((e) => e.id.equals(entryId))).write(
        SavingsEntriesCompanion(
          deletedAt: Value(now),
          updatedAt: Value(now),
          rev: Value(current.rev + 1),
        ),
      );
    });
  }
}
