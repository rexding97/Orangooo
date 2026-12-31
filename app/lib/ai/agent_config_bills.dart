part of 'agent_config_actions.dart';

/// 账单的不计入收支、主从关联、合并、从回收站放回：校验、执行、撤销。
const Set<String> _billChanges = {'bill.exclude', 'bill.link', 'bill.unlink', 'bill.merge', 'bill.restore'};

List<int> _billIdList(Object? raw, String key, {int min = 1}) {
  if (raw is! List) throw AgentActionException('$key 要写成数组，里面是查账得到的账单 id');
  final ids = {for (final v in raw) _requirePositiveInt(v, key)}.toList();
  if (ids.length < min) throw AgentActionException('$key 至少写 $min 个');
  if (ids.length > 200) throw AgentActionException('$key 一次最多 200 个');
  return ids;
}

Map<String, dynamic> _normalizeBills(String doName, Map<String, dynamic> map) {
  switch (doName) {
    case 'bill.exclude':
      if (map['excluded'] is! bool) {
        throw const AgentActionException('excluded 写 true（不计入收支）或 false（照常计入）');
      }
      return {'do': doName, 'bill_ids': _billIdList(map['bill_ids'], 'bill_ids'), 'excluded': map['excluded']};
    case 'bill.link':
      return {
        'do': doName,
        'main_id': _requirePositiveInt(map['main_id'], 'main_id'),
        'sub_ids': _billIdList(map['sub_ids'], 'sub_ids'),
      };
    case 'bill.merge':
      return {
        'do': doName,
        'bill_ids': _billIdList(map['bill_ids'], 'bill_ids', min: 2),
        if (map['amount_cents'] != null) 'amount_cents': _requirePositiveInt(map['amount_cents'], 'amount_cents'),
      };
    case 'bill.unlink':
    case 'bill.restore':
      return {'do': doName, 'bill_ids': _billIdList(map['bill_ids'], 'bill_ids')};
    default:
      throw AgentActionException('不支持的操作：$doName');
  }
}

/// 回收站里现在有哪些账单，给助手看了才知道能放回哪几笔。
Future<List<Map<String, dynamic>>> _trashForAgent(AppDatabase db) async => [
  for (final d in await BillRepository(db).getDeletedBills(since: DateTime.now().subtract(recycleBinKeep)))
    {
      'bill_id': d.bill.id,
      'title': d.title,
      'amount_cents': d.bill.amount,
      'date': occurrenceDateKey(d.bill.occurredAt),
      'deleted_at': d.deletedAt.toIso8601String(),
    },
];

Future<void> _applyBills(
  AppDatabase db,
  Map<String, dynamic> change,
  _ConfigBatchResult result, {
  required bool recordUndo,
}) async {
  final doName = change['do'] as String;
  void undo(Map<String, dynamic> entry) {
    if (recordUndo) result.undo.add({'do': doName, ...entry});
  }

  final repo = BillRepository(db);
  final categories = {for (final c in await db.select(db.categories).get()) c.id: c};
  String name(Bill b) => '${billDisplayTitle(b, categories[b.categoryId])} ${_yuan(b.amount)}';
  String names(Iterable<Bill> bills) {
    final list = bills.toList();
    return list.length <= 3 ? list.map(name).join('、') : '${list.take(3).map(name).join('、')} 等 ${list.length} 笔';
  }

  Future<List<Bill>> load(List<int> ids) async {
    final rows = await (db.select(db.bills)..where((b) => b.deletedAt.isNull() & b.id.isIn(ids))).get();
    final missing = ids.where((id) => rows.every((b) => b.id != id));
    if (missing.isNotEmpty) throw AgentActionException('没有 ${missing.join('、')} 这笔账单，id 要用查账得到的');
    return [for (final id in ids) rows.firstWhere((b) => b.id == id)];
  }

  Map<String, String?> packed(Map<int, String?> before) => {for (final e in before.entries) '${e.key}': e.value};

  switch (doName) {
    case 'bill.exclude':
      final ids = (change['bill_ids'] as List).cast<int>();
      final bills = await load(ids);
      final to = change['excluded'] as bool;
      final changed = await repo.setExcluded(ids, to);
      if (changed.isEmpty) throw AgentActionException(to ? '这几笔本来就不计入收支（转账本来就不算）' : '这几笔本来就照常计入');
      result.diff.add(AgentDiffLine(
        names(bills.where((b) => changed.contains(b.id))),
        to ? '计入收支' : '不计入收支',
        to ? '不计入收支' : '计入收支',
      ));
      undo({'ids': changed, 'excluded': to});
      return;

    case 'bill.link':
      final mainId = change['main_id'] as int;
      final subIds = (change['sub_ids'] as List).cast<int>();
      final main = (await load([mainId])).single;
      final subs = await load(subIds);
      final before = await repo.linkSubBills(mainId, subIds);
      if (before.isEmpty) throw AgentActionException('这几笔已经都挂在「${name(main)}」下面了');
      result.diff.add(AgentDiffLine('挂到主账单「${name(main)}」下面', '', names(subs.where((b) => before.containsKey(b.id)))));
      undo({'before': packed(before)});
      return;

    case 'bill.unlink':
      final ids = (change['bill_ids'] as List).cast<int>();
      final bills = await load(ids);
      final before = await repo.unlinkSubBills(ids);
      if (before.isEmpty) throw const AgentActionException('这几笔本来就没有挂在主账单下面');
      result.diff.add(AgentDiffLine('解除主从关联', names(bills.where((b) => before.containsKey(b.id))), '各自变回单独的账单'));
      undo({'before': packed(before)});
      return;

    case 'bill.merge':
      final ids = (change['bill_ids'] as List).cast<int>();
      final bills = await load(ids);
      final merged = await BillMerger(db).merge(ids, amountCents: change['amount_cents'] as int?);
      final kept = (await repo.getBill(merged.keptId))!;
      result.diff.add(AgentDiffLine(
        '${bills.length} 笔合成一笔',
        names(bills),
        '${_yuan(kept.amount)}，其余 ${merged.mergedCount - 1} 笔在回收站里留三天',
      ));
      undo({'merged': merged.toJson()});
      return;

    case 'bill.restore':
      final ids = (change['bill_ids'] as List).cast<int>();
      final since = DateTime.now().subtract(recycleBinKeep);
      final inTrash = {for (final d in await repo.getDeletedBills(since: since)) d.bill.id: d};
      final missing = ids.where((id) => !inTrash.containsKey(id));
      if (missing.isNotEmpty) {
        throw AgentActionException('回收站里没有 ${missing.join('、')} 这笔；只留三天内删的，先 config.get 看 bills 里的 trash');
      }
      final restored = <int>[];
      for (final id in ids) {
        if (await repo.restoreBills([id]) > 0) restored.add(id);
      }
      if (restored.isEmpty) throw const AgentActionException('这几笔没能放回去，可能刚被改过');
      result.diff.add(AgentDiffLine(
        '从回收站放回账本',
        '',
        names([for (final id in restored) inTrash[id]!.bill]),
      ));
      undo({'ids': restored});
      return;

    default:
      throw AgentActionException('不支持的操作：$doName');
  }
}

Future<bool> _undoBills(AppDatabase db, Map<String, dynamic> entry) async {
  final repo = BillRepository(db);
  List<int> ints(Object? raw) => [for (final v in raw as List? ?? const []) (v as num).toInt()];
  switch (entry['do']) {
    case 'bill.exclude':
      return (await repo.setExcluded(ints(entry['ids']), !(entry['excluded'] as bool))).isNotEmpty;
    case 'bill.link':
    case 'bill.unlink':
      final before = {
        for (final e in (entry['before'] as Map? ?? const {}).entries) int.parse('${e.key}'): e.value as String?,
      };
      return (await repo.setMainUuids(before)).isNotEmpty;
    case 'bill.merge':
      final merged = BillMerged.fromJson(Map<String, dynamic>.from(entry['merged'] as Map));
      if (!await BillMerger(db).undo(merged)) throw const _UndoBlocked('合并以后这笔账单又改过');
      return true;
    case 'bill.restore':
      // 放回来的再删掉，回到回收站里。
      final ids = ints(entry['ids']);
      final alive = await (db.select(db.bills)..where((b) => b.deletedAt.isNull() & b.id.isIn(ids))).get();
      if (alive.isEmpty) return false;
      await repo.batchDeleteBills([for (final b in alive) b.id]);
      return true;
    default:
      return false;
  }
}
