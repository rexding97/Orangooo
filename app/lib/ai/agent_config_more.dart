part of 'agent_config_actions.dart';

/// 存取钱、物品全流程、遮挡词：校验、执行、撤销。
const Set<String> _moreChanges = {
  'savings.deposit',
  'savings.withdraw',
  'savings.entry_delete',
  'item.add',
  'item.update',
  'item.buy',
  'item.use',
  'word.add',
  'word.remove',
};

const _itemTexts = {'brand': '品牌', 'spec': '规格', 'unit': '单位', 'channel': '购买渠道', 'location': '存放位置'};

String _yuan(int cents) => formatCents(cents, withSymbol: true);

int _requireCents(Object? raw, String what) {
  final v = readAgentInt(raw);
  if (v == null || v < 0) throw AgentActionException('$what必须是 0 或更大的整数（分）');
  return v;
}

Map<String, dynamic> _normalizeMore(String doName, Map<String, dynamic> map) {
  Map<String, dynamic> itemFields({required bool create}) {
    final out = <String, dynamic>{};
    if (create || map.containsKey('name')) out['name'] = _requireText(map['name'], '物品名称');
    if (map.containsKey('type')) out['type'] = _optionalText(map['type']) ?? '';
    for (final k in _itemTexts.keys) {
      if (map.containsKey(k)) out[k] = '${map[k] ?? ''}'.trim();
    }
    if (map.containsKey('quantity')) out['quantity'] = _requireCents(map['quantity'], '数量');
    if (map.containsKey('cost_cents')) out['cost_cents'] = _requireCents(map['cost_cents'], '总花费');
    if (map.containsKey('target_cents')) out['target_cents'] = _requireCents(map['target_cents'], '目标成本');
    if (map.containsKey('purchased_at')) out['purchased_at'] = _requireDateText(map['purchased_at'], '购买日期');
    if (map.containsKey('expiry_at')) out['expiry_at'] = _optionalDateText(map['expiry_at'], '到期日');
    if (map.containsKey('tracking')) {
      if (!const ['count', 'days'].contains(map['tracking'])) {
        throw const AgentActionException('tracking 只能是 count（按次数）或 days（按天数）');
      }
      out['tracking'] = map['tracking'];
    }
    return out;
  }

  switch (doName) {
    case 'savings.deposit':
    case 'savings.withdraw':
      return {
        'do': doName,
        'goal': _requireText(map['goal'], '存钱目标'),
        'amount_cents': _requirePositiveInt(map['amount_cents'], '金额'),
        'date': _optionalDateText(map['date'], '日期'),
        'note': '${map['note'] ?? ''}'.trim(),
      };
    case 'savings.entry_delete':
      return {'do': doName, 'entry_id': _requirePositiveInt(map['entry_id'], 'entry_id')};
    case 'item.add':
      return {'do': doName, ...itemFields(create: true)};
    case 'item.update':
      final fields = itemFields(create: false);
      if (fields.isEmpty) throw const AgentActionException('没有要修改的内容');
      return {'do': doName, 'item': _requireText(map['item'], '物品'), ...fields};
    case 'item.buy':
      return {
        'do': doName,
        'item': _requireText(map['item'], '物品'),
        'quantity': _requirePositiveInt(map['quantity'] ?? 1, '数量'),
        'amount_cents': _requireCents(map['amount_cents'] ?? 0, '花费'),
        'date': _optionalDateText(map['date'], '日期'),
        'note': '${map['note'] ?? ''}'.trim(),
      };
    case 'item.use':
      return {
        'do': doName,
        'item': _requireText(map['item'], '物品'),
        'quantity': _requirePositiveInt(map['quantity'] ?? 1, '数量'),
        'date': _optionalDateText(map['date'], '日期'),
        'note': '${map['note'] ?? ''}'.trim(),
      };
    default:
      final word = _requireText(map['word'], '遮挡词');
      if (AiPrivateWords.clean([word]).isEmpty) {
        throw const AgentActionException('遮挡词要 2 到 ${AiPrivateWords.maxLength} 个字');
      }
      return {'do': doName, 'word': word};
  }
}

/// 只给了日期时用当天中午，没给用现在。
DateTime _momentOf(Object? day) {
  if (day == null) return DateTime.now();
  final d = _parseStoredDate(day);
  final now = DateTime.now();
  return dateOnly(now) == d ? now : DateTime(d.year, d.month, d.day, 12);
}

Future<void> _applyMore(
  AppDatabase db,
  int ledgerId,
  Map<String, dynamic> change,
  _ConfigBatchResult result, {
  required bool recordUndo,
}) async {
  final doName = change['do'] as String;
  void undo(Map<String, dynamic> entry) {
    if (recordUndo) result.undo.add({'do': doName, ...entry});
  }

  switch (doName) {
    case 'savings.deposit':
    case 'savings.withdraw':
      final goal = await _findSavingsGoalByName(db, ledgerId, change['goal'] as String);
      final saved = (await SavingsRepository(db).getGoalDetails()).firstWhere((g) => g.goal.id == goal.id).savedCents;
      final deposit = doName == 'savings.deposit';
      final cents = change['amount_cents'] as int;
      if (!deposit && cents > saved) {
        throw AgentActionException(
          saved > 0
              ? '「${goal.name}」最多能取出 ${_yuan(saved)}'
              : '「${goal.name}」已经没有可取的了${saved < 0 ? '，取出的比存入的多 ${_yuan(-saved)}，待核对' : ''}',
        );
      }
      final next = deposit ? saved + cents : saved - cents;
      final id = await SavingsRepository(db).addEntry(
        goalId: goal.id,
        amountCents: deposit ? cents : -cents,
        occurredAt: _momentOf(change['date']),
        note: change['note'] as String,
      );
      result.diff.add(AgentDiffLine('「${goal.name}」${deposit ? '存入' : '取出'} ${_yuan(cents)}', _yuan(saved), _yuan(next)));
      undo({'id': id});
      return;

    case 'savings.entry_delete':
      final id = change['entry_id'] as int;
      final entry = await (db.select(db.savingsEntries)..where((e) => e.id.equals(id) & e.deletedAt.isNull()))
          .getSingleOrNull();
      if (entry == null) throw AgentActionException('没有 $id 这条存取记录');
      await SavingsRepository(db).deleteEntry(id);
      result.diff.add(AgentDiffLine(
        '删除存取记录',
        '${occurrenceDateKey(entry.occurredAt)} ${entry.amount > 0 ? '存入' : '取出'} ${_yuan(entry.amount.abs())}',
        '删除',
      ));
      undo({'id': id});
      return;

    case 'item.add':
      final item = await _itemFrom(db, ledgerId, change, null);
      if ((await _activeItems(db, ledgerId)).any((i) => i.name == item.name)) {
        throw AgentActionException('已经有「${item.name}」了，再买的用 item.buy');
      }
      final id = await ItemRepository(db).createItem(
        ledgerId: ledgerId,
        typeId: item.typeId,
        name: item.name,
        brand: item.brand,
        spec: item.spec,
        unit: item.unit,
        quantity: item.quantity,
        totalCostCents: item.cost,
        purchasedAt: item.purchasedAt,
        channel: item.channel,
        location: item.location,
        expiryAt: item.expiryAt,
        trackingMode: item.tracking,
        targetCostCents: item.target,
      );
      result.diff.add(AgentDiffLine('新建物品', '', '${item.name} · ${item.quantity}${item.unit} · ${_yuan(item.cost)}'));
      undo({'id': id});
      return;

    case 'item.update':
      final old = await _findActiveItemByName(db, ledgerId, change['item'] as String);
      final next = await _itemFrom(db, ledgerId, change, old);
      final before = _itemLines(await _typeNames(db, ledgerId), _ItemFields.of(old));
      final after = _itemLines(await _typeNames(db, ledgerId), next);
      final changed = [for (final k in after.keys) if (after[k] != before[k]) k];
      if (changed.isEmpty) throw AgentActionException('物品「${old.name}」没有需要修改的内容');
      final log = await _writeItem(db, old.id, next);
      for (final k in changed) {
        result.diff.add(AgentDiffLine('「${old.name}」$k', before[k]!, after[k]!));
      }
      undo({'id': old.id, 'old': _ItemFields.of(old).toJson(), 'log': log});
      return;

    case 'item.buy':
      final item = await _findActiveItemByName(db, ledgerId, change['item'] as String);
      final n = change['quantity'] as int, cents = change['amount_cents'] as int;
      final log = await ItemRepository(db).addBuy(
        itemId: item.id,
        quantity: n,
        amountCents: cents,
        occurredAt: _momentOf(change['date']),
        note: change['note'] as String,
      );
      result.diff.add(AgentDiffLine(
        '买入「${item.name}」${cents > 0 ? _yuan(cents) : ''}',
        '${item.quantity}${item.unit}',
        '${item.quantity + n}${item.unit}',
      ));
      undo({'id': item.id, 'log': log, 'quantity': -n, 'cost': -cents, 'used': 0});
      return;

    case 'item.use':
      final item = await _findActiveItemByName(db, ledgerId, change['item'] as String);
      final n = change['quantity'] as int;
      final left = item.quantity > n ? item.quantity - n : 0;
      final log = await ItemRepository(db).addUse(
        itemId: item.id,
        quantity: n,
        occurredAt: _momentOf(change['date']),
        note: change['note'] as String,
      );
      result.diff.add(AgentDiffLine('使用「${item.name}」', '${item.quantity}${item.unit}', '$left${item.unit}'));
      undo({'id': item.id, 'log': log, 'quantity': item.quantity - left, 'cost': 0, 'used': -n});
      return;

    case 'word.add':
    case 'word.remove':
      final word = change['word'] as String;
      final repo = AiPreferencesRepository(db);
      final words = await repo.privateWords(ledgerId);
      final add = doName == 'word.add';
      if (words.contains(word) == add) throw AgentActionException(add ? '「$word」已经在遮挡了' : '遮挡词里没有「$word」');
      if (add && words.length >= AiPrivateWords.maxCount) {
        throw const AgentActionException('遮挡词最多 ${AiPrivateWords.maxCount} 个');
      }
      await repo.savePrivateWords(ledgerId, add ? [...words, word] : [...words]..remove(add ? '' : word));
      result.diff.add(AgentDiffLine('遮挡词「$word」', add ? '会发给 AI' : '不发给 AI', add ? '不发给 AI' : '会发给 AI'));
      undo({'id': 0, 'word': word});
      return;
  }
}

Future<bool> _undoMore(AppDatabase db, Map<String, dynamic> entry) async {
  final id = (entry['id'] as num).toInt();
  final now = DateTime.now();
  switch (entry['do'] as String) {
    case 'savings.deposit':
    case 'savings.withdraw':
      await SavingsRepository(db).deleteEntry(id);
      return true;
    case 'savings.entry_delete':
      final row = await (db.select(db.savingsEntries)..where((e) => e.id.equals(id))).getSingleOrNull();
      if (row == null || row.deletedAt == null) return false;
      await (db.update(db.savingsEntries)..where((e) => e.id.equals(id))).write(
        SavingsEntriesCompanion(deletedAt: const Value(null), updatedAt: Value(now), rev: Value(row.rev + 1)),
      );
      return true;
    case 'item.add':
      final detail = await ItemRepository(db).getItemDetail(id);
      if (detail == null) return true;
      // 后来又买过、用过的不能整个删掉。
      if (detail.logs.any((l) => l.kind != 'create')) return false;
      await ItemRepository(db).deleteItem(id);
      return true;
    case 'item.update':
      if (await ItemRepository(db).getItemDetail(id) == null) return false;
      final added = await _writeItem(db, id, _ItemFields.fromJson(Map<String, dynamic>.from(entry['old'] as Map)));
      for (final log in [entry['log'], added]) {
        if (log != null) await ItemRepository(db).removeLog((log as num).toInt());
      }
      return true;
    case 'item.buy':
    case 'item.use':
      final item = (await ItemRepository(db).getItemDetail(id))?.item;
      if (item == null) return false;
      int back(int now, String key) {
        final v = now + (entry[key] as num).toInt();
        return v < 0 ? 0 : v;
      }

      await (db.update(db.items)..where((i) => i.id.equals(id))).write(
        ItemsCompanion(
          quantity: Value(back(item.quantity, 'quantity')),
          totalCost: Value(back(item.totalCost, 'cost')),
          usedCount: Value(back(item.usedCount, 'used')),
          updatedAt: Value(now),
          deviceId: Value(db.deviceId),
          rev: Value(item.rev + 1),
        ),
      );
      await ItemRepository(db).removeLog((entry['log'] as num).toInt());
      return true;
    default:
      final repo = AiPreferencesRepository(db);
      final ledgerId = await _defaultLedgerId(db);
      final words = await repo.privateWords(ledgerId);
      final word = entry['word'] as String;
      await repo.savePrivateWords(
        ledgerId,
        entry['do'] == 'word.add' ? [for (final w in words) if (w != word) w] : [...words, word],
      );
      return true;
  }
}

/// 物品能编辑的内容。
class _ItemFields {
  const _ItemFields({
    required this.typeId,
    required this.name,
    required this.brand,
    required this.spec,
    required this.unit,
    required this.quantity,
    required this.cost,
    required this.purchasedAt,
    required this.channel,
    required this.location,
    required this.expiryAt,
    required this.tracking,
    required this.target,
  });

  factory _ItemFields.of(Item i) => _ItemFields(
    typeId: i.typeId,
    name: i.name,
    brand: i.brand,
    spec: i.spec,
    unit: i.unit,
    quantity: i.quantity,
    cost: i.totalCost,
    purchasedAt: i.purchasedAt,
    channel: i.channel,
    location: i.location,
    expiryAt: i.expiryAt,
    tracking: i.trackingMode,
    target: i.targetCost,
  );

  factory _ItemFields.fromJson(Map<String, dynamic> j) => _ItemFields(
    typeId: (j['type_id'] as num?)?.toInt(),
    name: j['name'] as String,
    brand: j['brand'] as String,
    spec: j['spec'] as String,
    unit: j['unit'] as String,
    quantity: (j['quantity'] as num).toInt(),
    cost: (j['cost'] as num).toInt(),
    purchasedAt: DateTime.fromMillisecondsSinceEpoch((j['purchased_at'] as num).toInt()),
    channel: j['channel'] as String,
    location: j['location'] as String,
    expiryAt: j['expiry_at'] == null ? null : DateTime.fromMillisecondsSinceEpoch((j['expiry_at'] as num).toInt()),
    tracking: j['tracking'] as String,
    target: (j['target'] as num).toInt(),
  );

  final int? typeId;
  final String name, brand, spec, unit, channel, location, tracking;
  final int quantity, cost, target;
  final DateTime purchasedAt;
  final DateTime? expiryAt;

  Map<String, dynamic> toJson() => {
    'type_id': typeId,
    'name': name,
    'brand': brand,
    'spec': spec,
    'unit': unit,
    'quantity': quantity,
    'cost': cost,
    'purchased_at': purchasedAt.millisecondsSinceEpoch,
    'channel': channel,
    'location': location,
    'expiry_at': expiryAt?.millisecondsSinceEpoch,
    'tracking': tracking,
    'target': target,
  };
}

/// 把 [change] 里写了的字段换上，其余照 [old]（新建时用默认值）。
Future<_ItemFields> _itemFrom(AppDatabase db, int ledgerId, Map<String, dynamic> change, Item? old) async {
  var typeId = old?.typeId;
  if (change['type'] case final String name) {
    typeId = name.isEmpty
        ? null
        : (_findItemType(await _activeItemTypes(db, ledgerId), name) ??
                  (throw AgentActionException('找不到物品类型「$name」')))
              .id;
  }
  String text(String key, String fallback) => change[key] as String? ?? fallback;
  final newName = text('name', old?.name ?? '');
  if (old != null && newName != old.name && (await _activeItems(db, ledgerId)).any((i) => i.name == newName)) {
    throw AgentActionException('已经有「$newName」了');
  }
  return _ItemFields(
    typeId: typeId,
    name: newName,
    brand: text('brand', old?.brand ?? ''),
    spec: text('spec', old?.spec ?? ''),
    unit: text('unit', old?.unit ?? '件').isEmpty ? '件' : text('unit', old?.unit ?? '件'),
    quantity: change['quantity'] as int? ?? old?.quantity ?? 1,
    cost: change['cost_cents'] as int? ?? old?.totalCost ?? 0,
    purchasedAt: change['purchased_at'] == null
        ? old?.purchasedAt ?? dateOnly(DateTime.now())
        : _parseStoredDate(change['purchased_at']),
    channel: text('channel', old?.channel ?? ''),
    location: text('location', old?.location ?? ''),
    expiryAt: !change.containsKey('expiry_at')
        ? old?.expiryAt
        : (change['expiry_at'] == null ? null : _parseStoredDate(change['expiry_at'])),
    tracking: text('tracking', old?.trackingMode ?? 'count'),
    target: change['target_cents'] as int? ?? old?.targetCost ?? 0,
  );
}

Future<int?> _writeItem(AppDatabase db, int id, _ItemFields v) => ItemRepository(db).updateItem(
  id: id,
  typeId: v.typeId,
  name: v.name,
  brand: v.brand,
  spec: v.spec,
  unit: v.unit,
  quantity: v.quantity,
  totalCostCents: v.cost,
  purchasedAt: v.purchasedAt,
  channel: v.channel,
  location: v.location,
  expiryAt: v.expiryAt,
  trackingMode: v.tracking,
  targetCostCents: v.target,
);

Future<Map<int, String>> _typeNames(AppDatabase db, int ledgerId) async => {
  for (final t in await _activeItemTypes(db, ledgerId)) t.id: t.name,
};

/// 每个字段写给人看的样子，用来列出改了哪几项。
Map<String, String> _itemLines(Map<int, String> types, _ItemFields v) {
  String or(String s) => s.isEmpty ? '没填' : s;
  return {
    '名称': v.name,
    '类型': types[v.typeId] ?? '未分类',
    '品牌': or(v.brand),
    '规格': or(v.spec),
    '单位': v.unit,
    '数量': '${v.quantity}',
    '总花费': _yuan(v.cost),
    '购买日期': occurrenceDateKey(v.purchasedAt),
    '购买渠道': or(v.channel),
    '存放位置': or(v.location),
    '到期日': v.expiryAt == null ? '没填' : occurrenceDateKey(v.expiryAt!),
    '成本算法': v.tracking == 'days' ? '按天数' : '按次数',
    '目标成本': v.target == 0 ? '没填' : _yuan(v.target),
  };
}

/// 发给 AI 看的物品情况：库存、到期、成本；没填的不写。
Map<String, dynamic> _itemInfo(ItemDetail d) => {
  'name': d.item.name,
  'type': d.typeName,
  'stock': '${d.item.quantity}${d.item.unit}',
  'cost_cents': d.item.totalCost,
  if (d.usesDays) 'per_day_cents': d.perDayCents else 'per_use_cents': d.perUseCents,
  if (d.item.usedCount > 0) 'used': d.item.usedCount,
  if (d.item.targetCost > 0) 'target_cents': d.item.targetCost,
  'purchased_at': occurrenceDateKey(d.item.purchasedAt),
  if (d.item.expiryAt != null) ...{
    'expiry_at': occurrenceDateKey(d.item.expiryAt!),
    'days_left': d.daysToExpiry,
  },
  if (d.item.brand.isNotEmpty) 'brand': d.item.brand,
  if (d.item.spec.isNotEmpty) 'spec': d.item.spec,
  if (d.item.location.isNotEmpty) 'location': d.item.location,
};
