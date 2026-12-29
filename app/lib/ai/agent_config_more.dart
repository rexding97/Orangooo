part of 'agent_config_actions.dart';

/// 存取钱、物品全流程、遮挡词、时光记录：校验、执行、撤销。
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
  'moment.add',
  'moment.update',
  'moment.delete',
  'event.add',
  'event.rename',
  'event.delete',
  'event.attach',
  'event.detach',
};

const _moods = {'', '开心', '平静', '期待', '疲惫', '低落'};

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
    case 'moment.add':
    case 'moment.update':
      final add = doName == 'moment.add';
      final out = <String, dynamic>{'do': doName};
      if (!add) out['moment_id'] = _requirePositiveInt(map['moment_id'], 'moment_id');
      if (map['date'] != null) out['date'] = _requireDateText(map['date'], '日期');
      for (final k in const ['title', 'body', 'mood']) {
        if (add || map.containsKey(k)) out[k] = '${map[k] ?? ''}'.trim();
      }
      if (add && map['kind'] != null) {
        if (!const [MomentRepository.note, MomentRepository.collect].contains(map['kind'])) {
          throw const AgentActionException('kind 只能是 note（时光）或 collect（收藏），不写就是时光');
        }
        out['kind'] = map['kind'];
      }
      if (out['mood'] != null && !_moods.contains(out['mood'])) {
        throw const AgentActionException('mood 只能是 开心、平静、期待、疲惫、低落，或留空');
      }
      if ('${out['title'] ?? ''}'.characters.length > 40) throw const AgentActionException('标题最多 40 个字');
      if ('${out['body'] ?? ''}'.length > MomentRepository.maxBody) {
        throw const AgentActionException('正文最多 ${MomentRepository.maxBody} 个字');
      }
      if (add && [out['title'], out['body'], out['mood']].every((v) => v == '')) {
        throw const AgentActionException('title、body、mood 至少写一样');
      }
      if (!add && out.length == 2) throw const AgentActionException('没有要修改的内容');
      return out;
    case 'moment.delete':
      return {'do': doName, 'moment_id': _requirePositiveInt(map['moment_id'], 'moment_id')};
    case 'event.add':
      return {'do': doName, 'name': _eventName(map['name'])};
    case 'event.rename':
      return {'do': doName, 'event': _requireText(map['event'], '这件事的名字'), 'name': _eventName(map['name'])};
    case 'event.delete':
      return {'do': doName, 'event': _requireText(map['event'], '这件事的名字')};
    case 'event.attach':
    case 'event.detach':
      List<int> ids(String key) {
        final raw = map[key];
        if (raw == null) return const [];
        if (raw is! List) throw AgentActionException('$key 要写成数组');
        return {for (final v in raw) _requirePositiveInt(v, key)}.toList();
      }
      final bills = ids('bill_ids'), moments = ids('moment_ids');
      if (bills.isEmpty && moments.isEmpty) throw const AgentActionException('bill_ids 和 moment_ids 至少写一样');
      return {
        'do': doName, 'event': _requireText(map['event'], '这件事的名字'),
        'bill_ids': bills, 'moment_ids': moments,
      };
    default:
      final word = _requireText(map['word'], '遮挡词');
      if (AiPrivateWords.clean([word]).isEmpty) {
        throw const AgentActionException('遮挡词要 2 到 ${AiPrivateWords.maxLength} 个字');
      }
      return {'do': doName, 'word': word};
  }
}

String _eventName(Object? raw) {
  final name = _requireText(raw, '这件事的名字');
  if (name.characters.length > 40) throw const AgentActionException('名字最多 40 个字');
  return name;
}

String _eventCounts(EventDetail e) => e.isEmpty
    ? '空的'
    : [if (e.bills.isNotEmpty) '${e.bills.length} 笔账单', if (e.moments.isNotEmpty) '${e.moments.length} 条时光'].join('、');

/// 确认卡片上的一行：有标题用标题，没有就用正文开头。
String _momentLine(Moment m) {
  final text = m.title.isNotEmpty ? m.title : m.body.replaceAll(RegExp(r'\s+'), ' ');
  final short = text.characters.length > 24 ? '${text.characters.take(24)}…' : text;
  return [if (short.isNotEmpty) short, if (m.mood.isNotEmpty) m.mood].join(' · ');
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
      undo({'id': id, 'uuid': entry.uuid, 'rev': entry.rev + 1, 'goal': entry.goalId});
      return;

    case 'moment.add':
      final member = await (db.select(db.members)
            ..where((m) => m.deletedAt.isNull())
            ..orderBy([(m) => OrderingTerm.desc(m.isDefault), (m) => OrderingTerm.asc(m.id)])
            ..limit(1))
          .getSingleOrNull();
      final at = _momentOf(change['date']);
      final id = await MomentRepository(db).createMoment(
        ledgerId: ledgerId,
        memberId: member?.id,
        occurredAt: at,
        title: change['title'] as String,
        body: change['body'] as String,
        mood: change['mood'] as String,
        kind: change['kind'] as String? ?? MomentRepository.note,
      );
      final made = (await MomentRepository(db).getMoment(id))!.moment;
      result.diff.add(AgentDiffLine(
        made.kind == MomentRepository.collect ? '放进收藏' : '写进时光', '', '${occurrenceDateKey(at)} ${_momentLine(made)}',
      ));
      undo({'id': id, 'uuid': made.uuid, 'rev': made.rev});
      return;

    case 'moment.update':
    case 'moment.delete':
      final id = change['moment_id'] as int;
      final repo = MomentRepository(db);
      final current = await repo.getMoment(id);
      if (current == null) throw AgentActionException('没有 $id 这条时光记录，先 config.get 看 moments');
      final old = current.moment;
      if (doName == 'moment.delete') {
        await repo.deleteMoment(id, expected: current);
        result.diff.add(AgentDiffLine('删除时光', '${occurrenceDateKey(old.occurredAt)} ${_momentLine(old)}', '删除'));
        undo({'id': id, 'uuid': old.uuid, 'rev': old.rev + 1, 'images': [for (final a in current.images) a.id]});
        return;
      }
      final day = change['date'] == null ? null : _parseStoredDate(change['date']);
      await repo.updateMoment(
        id: id,
        expected: current,
        // 只换日期，原来的时刻留着，同一天几条的先后才不变。
        occurredAt: day == null
            ? old.occurredAt
            : DateTime(day.year, day.month, day.day, old.occurredAt.hour, old.occurredAt.minute, old.occurredAt.second),
        title: change['title'] as String? ?? old.title,
        body: change['body'] as String? ?? old.body,
        mood: change['mood'] as String? ?? old.mood,
        imageCount: current.images.length,
      );
      final now = (await repo.getMoment(id))!.moment;
      result.diff.add(AgentDiffLine(
        '修改时光',
        '${occurrenceDateKey(old.occurredAt)} ${_momentLine(old)}',
        '${occurrenceDateKey(now.occurredAt)} ${_momentLine(now)}',
      ));
      undo({
        'id': id, 'uuid': old.uuid, 'rev': now.rev,
        'old': {'at': old.occurredAt.millisecondsSinceEpoch, 'title': old.title, 'body': old.body, 'mood': old.mood},
      });
      return;

    case 'event.add':
      final repo = EventRepository(db);
      final name = change['name'] as String;
      if ((await repo.getEvents()).any((e) => e.event.title == name)) {
        throw AgentActionException('已经有「$name」这件事了，往里圈东西用 event.attach');
      }
      final id = await repo.createEvent(ledgerId: ledgerId, name: name);
      final made = (await repo.getEvent(id))!.event;
      result.diff.add(AgentDiffLine('新建一件事', '', name));
      undo({'id': id, 'uuid': made.uuid, 'rev': made.rev});
      return;

    case 'event.rename':
    case 'event.delete':
    case 'event.attach':
    case 'event.detach':
      final repo = EventRepository(db);
      final name = change['event'] as String;
      final detail = (await repo.getEvents()).where((e) => e.event.title == name).firstOrNull;
      if (detail == null) throw AgentActionException('没有「$name」这件事，先 config.get 看 moments 里的 events');
      final event = detail.event;
      if (doName == 'event.rename') {
        final to = change['name'] as String;
        await repo.renameEvent(event.id, to);
        result.diff.add(AgentDiffLine('一件事改名', name, to));
        undo({'id': event.id, 'uuid': event.uuid, 'rev': event.rev + 1, 'old': name});
        return;
      }
      if (doName == 'event.delete') {
        final links = [for (final l in await repo.getLinks(event.id)) l.uuid];
        await repo.deleteEvent(event.id);
        result.diff.add(AgentDiffLine('拆掉一件事', '$name（${_eventCounts(detail)}）', '账单和时光都留着'));
        undo({'id': event.id, 'uuid': event.uuid, 'rev': event.rev + 1, 'links': links});
        return;
      }
      final bills = <String>[];
      for (final billId in (change['bill_ids'] as List).cast<int>()) {
        final bill = await (db.select(db.bills)..where((b) => b.id.equals(billId) & b.deletedAt.isNull()))
            .getSingleOrNull();
        if (bill == null) throw AgentActionException('没有 $billId 这笔账单');
        bills.add(bill.uuid);
      }
      final moments = <String>[];
      for (final momentId in (change['moment_ids'] as List).cast<int>()) {
        final moment = (await MomentRepository(db).getMoment(momentId))?.moment;
        if (moment == null || moment.kind == MomentRepository.event || moment.kind == MomentRepository.link) {
          throw AgentActionException('没有 $momentId 这条时光记录');
        }
        moments.add(moment.uuid);
      }
      final inBills = {for (final b in detail.bills) b.bill.uuid};
      final inMoments = {for (final m in detail.moments) m.moment.uuid};
      final attach = doName == 'event.attach';
      // 圈进去只算原来不在里面的，移出只算原来在里面的，撤销时才不会多动别的。
      final changedBills = [for (final u in bills) if (inBills.contains(u) != attach) u];
      final changedMoments = [for (final u in moments) if (inMoments.contains(u) != attach) u];
      if (changedBills.isEmpty && changedMoments.isEmpty) {
        throw AgentActionException(attach ? '这些已经都在「$name」里了' : '这些本来就不在「$name」里');
      }
      if (attach) {
        await repo.attach(event.id, billUuids: changedBills, momentUuids: changedMoments);
      } else {
        for (final u in changedBills) {
          await repo.detach(event.id, billUuid: u);
        }
        for (final u in changedMoments) {
          await repo.detach(event.id, momentUuid: u);
        }
      }
      final what = [
        if (changedBills.isNotEmpty) '${changedBills.length} 笔账单',
        if (changedMoments.isNotEmpty) '${changedMoments.length} 条时光',
      ].join('、');
      result.diff.add(AgentDiffLine('「$name」${attach ? '圈进' : '移出'}', _eventCounts(detail), what));
      undo({'id': event.id, 'uuid': event.uuid, 'bills': changedBills, 'moments': changedMoments});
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
      final created = (await ItemRepository(db).getItemDetail(id))!.item;
      undo({'id': id, 'new': _ItemFields.of(created).toJson()});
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
      // 记下实际写成了什么，撤销时靠它认出改了哪几项、后来又被改过没有。
      final written = (await ItemRepository(db).getItemDetail(old.id))!.item;
      // seen：这次改完时最新的流水，撤销时用来认出之后的手动调整（只改了花费时可能没有自己的流水）。
      final seen = (await ItemRepository(db).getItemDetail(old.id))!.logs.fold(0, (n, l) => math.max(n, l.id));
      undo({
        'id': old.id,
        'old': _ItemFields.of(old).toJson(),
        'new': _ItemFields.of(written).toJson(),
        'log': log,
        'seen': seen,
      });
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
      if (entry.containsKey('uuid') &&
          (entry['uuid'] != row.uuid || entry['rev'] != row.rev || entry['goal'] != row.goalId)) {
        throw const _UndoBlocked('这条存取记录后来又改过');
      }
      final goal = await (db.select(db.savingsGoals)
            ..where((g) => g.id.equals(row.goalId) & g.deletedAt.isNull()))
          .getSingleOrNull();
      if (goal == null) throw const _UndoBlocked('原来的存钱目标已删除');
      await (db.update(db.savingsEntries)..where((e) => e.id.equals(id))).write(
        SavingsEntriesCompanion(deletedAt: const Value(null), updatedAt: Value(now), rev: Value(row.rev + 1)),
      );
      return true;
    case 'moment.add':
    case 'moment.update':
    case 'moment.delete':
      final deleted = entry['do'] == 'moment.delete';
      final row = await (db.select(db.moments)..where((m) => m.id.equals(id))).getSingleOrNull();
      if (row == null || row.uuid != entry['uuid']) return false;
      if ((row.deletedAt != null) != deleted) return false;
      // 之后又被人或另一部手机改过，撤销会盖掉新内容。
      if (row.rev != entry['rev']) throw const _UndoBlocked('这条时光后来又改过');
      final repo = MomentRepository(db);
      if (entry['do'] == 'moment.add') {
        await repo.deleteMoment(id);
        return true;
      }
      if (deleted) {
        await (db.update(db.moments)..where((m) => m.id.equals(id))).write(
          MomentsCompanion(deletedAt: const Value(null), updatedAt: Value(now), deviceId: Value(db.deviceId), rev: Value(row.rev + 1)),
        );
        for (final image in (entry['images'] as List? ?? const [])) {
          await AttachmentRepository(db).restoreAttachment((image as num).toInt());
        }
        return true;
      }
      final old = entry['old'] as Map;
      final images = await AttachmentRepository(db).getAttachments(AttachmentOwnerType.moment, id);
      await repo.updateMoment(
        id: id,
        occurredAt: DateTime.fromMillisecondsSinceEpoch((old['at'] as num).toInt()),
        title: old['title'] as String,
        body: old['body'] as String,
        mood: old['mood'] as String,
        imageCount: images.length,
      );
      return true;
    case 'event.add':
    case 'event.rename':
    case 'event.delete':
    case 'event.attach':
    case 'event.detach':
      final repo = EventRepository(db);
      final row = await (db.select(db.moments)..where((m) => m.id.equals(id))).getSingleOrNull();
      if (row == null || row.uuid != entry['uuid']) return false;
      final what = entry['do'] as String;
      if ((row.deletedAt != null) != (what == 'event.delete')) return false;
      if (entry.containsKey('rev') && row.rev != entry['rev']) throw const _UndoBlocked('这件事后来又改过');
      switch (what) {
        case 'event.add':
          await repo.deleteEvent(id);
        case 'event.rename':
          await repo.renameEvent(id, entry['old'] as String);
        case 'event.delete':
          await repo.restoreEvent(id, (entry['links'] as List).cast<String>());
        default:
          final bills = (entry['bills'] as List).cast<String>(), moments = (entry['moments'] as List).cast<String>();
          if (what == 'event.attach') {
            for (final u in bills) {
              await repo.detach(id, billUuid: u);
            }
            for (final u in moments) {
              await repo.detach(id, momentUuid: u);
            }
          } else {
            await repo.attach(id, billUuids: bills, momentUuids: moments);
          }
      }
      return true;
    case 'item.add':
      final detail = await ItemRepository(db).getItemDetail(id);
      if (detail == null) return true;
      // 后来又买过、用过、加了图片的不能整个删掉。
      if (detail.logs.any((l) => l.kind != 'create') || detail.attachments.isNotEmpty) return false;
      // 只改名称、位置这些不留流水。旧版记录没存新建时的值，版本号还是初始的才算没人动过。
      final created = entry['new'] as Map?;
      final current = _ItemFields.of(detail.item).toJson();
      if (detail.item.archived ||
          (created == null ? detail.item.rev != 1 : current.keys.any((k) => current[k] != created[k]))) {
        throw _UndoBlocked('「${detail.item.name}」后来又改过');
      }
      await ItemRepository(db).deleteItem(id);
      return true;
    case 'item.update':
      return _undoItemUpdate(db, id, entry);
    case 'item.buy':
    case 'item.use':
      final item = (await ItemRepository(db).getItemDetail(id))?.item;
      if (item == null) return false;
      if (await _adjustedSince(
        db,
        id,
        (entry['log'] as num).toInt(),
        quantity: entry['quantity'] != 0,
        cost: entry['cost'] != 0,
      )) {
        throw _UndoBlocked('「${item.name}」后来又改过');
      }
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

/// 这一项后来又改过等原因撤不了。抛它之前什么都没写。
class _UndoBlocked implements Exception {
  const _UndoBlocked(this.reason);

  final String reason;
}

/// 第 [log] 条流水之后又手动改过数量或花费（只看这次也动过的那样）。
/// 用户填的是盘出来的数，再按差额退会得到两次都没填过的值。撤销掉的调整流水已删，不算。
Future<bool> _adjustedSince(AppDatabase db, int itemId, int log, {required bool quantity, required bool cost}) async {
  final later = await (db.select(db.itemLogs)
        ..where((l) =>
            l.itemId.equals(itemId) &
            l.id.isBiggerThanValue(log) &
            l.kind.equals('adjust') &
            l.deletedAt.isNull()))
      .get();
  return later.any((l) => (quantity && l.deltaQuantity != 0) || (cost && l.amount != 0));
}

/// 只把这次改过的换回去：数量和花费按差额退，之后的买入、使用照样算数。
Future<bool> _undoItemUpdate(AppDatabase db, int id, Map<String, dynamic> entry) async {
  final item = (await ItemRepository(db).getItemDetail(id))?.item;
  if (item == null) return false;
  final logId = (entry['log'] as num?)?.toInt();
  final logs = await (db.select(db.itemLogs)..where((l) => l.itemId.equals(id) & l.deletedAt.isNull())).get();
  final old = Map<String, dynamic>.from(entry['old'] as Map);
  final current = _ItemFields.of(item).toJson();
  var after = entry['new'] is Map ? Map<String, dynamic>.from(entry['new'] as Map) : null;
  if (after == null) {
    // 旧版记录没存改后的值：这一行最后一次写入就是这次改动，才能确定没人再动过。
    final log = logs.where((l) => l.id == logId).firstOrNull;
    if (log == null || item.updatedAt != log.updatedAt || logs.any((l) => l.id > log.id)) {
      throw _UndoBlocked('「${item.name}」的记录是旧版本存的，分不清后来有没有改过');
    }
    after = current;
  }
  final changed = {for (final k in old.keys) if (old[k] != after[k]) k};
  if (changed.any((k) => k != 'quantity' && k != 'cost' && current[k] != after![k]) ||
      await _adjustedSince(
        db,
        id,
        ((entry['seen'] ?? logId ?? 0) as num).toInt(),
        quantity: changed.contains('quantity'),
        cost: changed.contains('cost'),
      )) {
    throw _UndoBlocked('「${item.name}」后来又改过');
  }
  final before = _ItemFields.fromJson(old);
  if (changed.contains('type_id') &&
      before.typeId != null &&
      !(await _typeNames(db, item.ledgerId)).containsKey(before.typeId)) {
    throw _UndoBlocked('「${item.name}」原来的类型已经删掉了');
  }
  if (changed.contains('name') &&
      (await _activeItems(db, item.ledgerId)).any((i) => i.id != id && i.name == before.name)) {
    throw _UndoBlocked('「${before.name}」这个名字已经被用了');
  }
  int back(int now, String key) => math.max(0, now - ((after![key] as num).toInt() - (old[key] as num).toInt()));
  var quantity = back(item.quantity, 'quantity');
  // 调整之后用到过 0，按差额退会和流水对不上：本来对得上的，照剩下的流水算，和同步时一致。
  if (logId != null && logs.any((l) => l.kind == 'create') && item.quantity == replayQuantity(logs)) {
    quantity = replayQuantity(logs.where((l) => l.id != logId));
  }
  Value<T> put<T>(String key, T value) => changed.contains(key) ? Value(value) : const Value.absent();
  await (db.update(db.items)..where((i) => i.id.equals(id))).write(
    ItemsCompanion(
      typeId: put('type_id', before.typeId),
      name: put('name', before.name),
      brand: put('brand', before.brand),
      spec: put('spec', before.spec),
      unit: put('unit', before.unit),
      quantity: Value(quantity),
      totalCost: Value(back(item.totalCost, 'cost')),
      purchasedAt: put('purchased_at', before.purchasedAt),
      channel: put('channel', before.channel),
      location: put('location', before.location),
      expiryAt: put('expiry_at', before.expiryAt),
      trackingMode: put('tracking', before.tracking),
      targetCost: put('target', before.target),
      updatedAt: Value(DateTime.now()),
      deviceId: Value(db.deviceId),
      rev: Value(item.rev + 1),
    ),
  );
  if (logId != null) await ItemRepository(db).removeLog(logId);
  return true;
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
