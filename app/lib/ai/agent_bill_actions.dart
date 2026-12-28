import '../core/utils/money.dart';
import '../data/database/app_database.dart';
import '../data/database/tables.dart';
import '../data/repositories/attachment_repository.dart';
import '../data/repositories/bill_repository.dart';
import '../data/repositories/edit_conflict.dart';
import '../data/repositories/models.dart';
import '../data/repositories/refund_repository.dart';
import 'agent_actions.dart';
import 'ai_time.dart';
import 'assistant_api.dart';

/// 单笔账单的细节：看全部内容，改删退款，删图片、调图片顺序。
extension AgentBillActions on AgentActionExecutor {
  static const _how =
      '{"name":"refund.update","arguments":{"refund_id":1,"amount_cents":0,"occurred_at":"","reason":""}} 只写要改的；'
      '{"name":"refund.delete","arguments":{"refund_id":1}}；'
      '{"name":"bill.images","arguments":{"bill_id":1,"delete":[2],"first":[3]}} 写第几张，delete 删掉，first 排到最前（第一张是封面）；'
      '加图片用 page.open 打开「账单」；照样再记一笔用 page.open 打开「记一笔」，带 "copy":bill_id，图片也会带过去';

  static String _money(int cents) => formatCents(cents, withSymbol: true);

  static String _time(DateTime d) {
    String two(int n) => '$n'.padLeft(2, '0');
    return '${d.year}-${two(d.month)}-${two(d.day)} ${two(d.hour)}:${two(d.minute)}';
  }

  static int _id(Object? raw, String what) =>
      readAgentInt(raw) ?? (throw AgentActionException('$what 必须是整数'));

  Future<BillDetail> _detail(Object? raw) async {
    final id = _id(raw, 'bill_id');
    return await BillRepository(db).getBillDetail(id) ??
        (throw AgentActionException('账单 #$id 不存在或已删除'));
  }

  String _name(BillDetail d) =>
      d.bill.title.trim().isNotEmpty ? d.bill.title.trim() : (d.category?.name ?? '这笔账单');

  Future<AgentObservation> runBillGet(AgentAction action) async {
    final d = await _detail(action.arguments['bill_id']);
    final b = d.bill;
    final parent = d.category?.parentId == null
        ? null
        : await (db.select(db.categories)..where((c) => c.id.equals(d.category!.parentId!))).getSingleOrNull();
    final account = b.accountId == null
        ? null
        : await (db.select(db.accounts)..where((a) => a.id.equals(b.accountId!))).getSingleOrNull();
    return AgentObservation(
      action: action.name,
      summary: '「${_name(d)}」的全部内容',
      data: {
        'bill_id': b.id,
        'type': b.type.name,
        'amount_cents': b.amount,
        if (b.discountAmount > 0) ...{
          'original_amount_cents': b.originalAmount,
          'discount_cents': b.discountAmount,
        },
        'net_cents': d.netAmountCents,
        if (d.overCents > 0) ...{
          'over_cents': d.overCents,
          'needs_check': '待核对：退款和报销超过原金额，这笔按 0 计入',
        },
        'time': _time(b.occurredAt),
        if (d.category != null) 'category': [?parent?.name, d.category!.name].join('/'),
        'account': account?.name ?? b.account,
        if (d.member != null) 'member': d.member!.name,
        'tags': [for (final t in d.tags) t.name],
        'title': b.title,
        if (b.merchant.isNotEmpty) 'merchant': b.merchant,
        if (b.note.isNotEmpty) 'note': b.note,
        'reimburse': b.reimburseStatus.name,
        if (d.hasReimbursement) ...{
          'reimbursed_cents': d.reimbursedCents,
          if (b.reimburseNote.isNotEmpty) 'reimburse_note': b.reimburseNote,
        },
        'refunds': [
          for (final r in d.refunds)
            {
              'refund_id': r.refund.id,
              'amount_cents': r.refund.amount,
              'time': _time(r.refund.occurredAt),
              if (r.refund.reason.isNotEmpty) 'reason': r.refund.reason,
            },
        ],
        'images': d.attachments.length,
        if (b.recurringRuleId != null) 'from_recurring': true,
        'how': _how,
      },
    );
  }

  /// 退款记录和它的账单。
  Future<({RefundWithAttachments refund, BillDetail bill})> _refund(Object? raw) async {
    final id = _id(raw, 'refund_id');
    final row = await (db.select(db.refunds)..where((r) => r.id.equals(id))).getSingleOrNull();
    if (row == null || row.deletedAt != null) {
      throw AgentActionException('退款 #$id 不存在或已删除，先用 bill.get 看看');
    }
    final bill = await _detail(row.billId);
    return (refund: bill.refunds.firstWhere((r) => r.refund.id == id), bill: bill);
  }

  Future<AgentPreparedAction> prepareRefundUpdate(AgentAction action) async {
    final args = action.arguments;
    final (:refund, :bill) = await _refund(args['refund_id']);
    final old = refund.refund;
    final amount = args['amount_cents'] == null ? old.amount : _id(args['amount_cents'], 'amount_cents');
    final at = args['occurred_at'] == null
        ? old.occurredAt
        : parseAiTime(args['occurred_at']) ?? (throw const AgentActionException('occurred_at 写成带时区的 ISO-8601'));
    final reason = args['reason'] == null ? old.reason : '${args['reason']}'.trim();
    if (amount <= 0) throw const AgentActionException('退款金额必须大于 0');
    final max = await RefundRepository(db).refundableCents(bill.bill.id, excludeRefundId: old.id);
    // 和仓储的规则一致：超额账单上改低、只改时间或原因可以。
    if (amount > max && amount > old.amount) {
      throw AgentActionException('退款金额超过可退上限 ${_money(max > old.amount ? max : old.amount)}');
    }
    final diff = [
      if (amount != old.amount) AgentDiffLine('退款金额', _money(old.amount), _money(amount)),
      if (at != old.occurredAt) AgentDiffLine('时间', _time(old.occurredAt), _time(at)),
      if (reason != old.reason) AgentDiffLine('原因', old.reason.isEmpty ? '—' : old.reason, reason.isEmpty ? '—' : reason),
    ];
    if (diff.isEmpty) throw const AgentActionException('没有要改的内容');
    return AgentPreparedAction(
      action: action,
      summary: '修改「${_name(bill)}」的退款',
      preview: '',
      diff: diff,
      normalized: {
        'refund_id': old.id,
        'source': old,
        'amount': amount,
        'at': at.millisecondsSinceEpoch,
        'reason': reason,
        'old': {'amount': old.amount, 'at': old.occurredAt.millisecondsSinceEpoch, 'reason': old.reason},
      },
    );
  }

  Future<void> _writeRefund(int id, Map<String, dynamic> v) => RefundRepository(db).updateRefund(
    id: id,
    amountCents: v['amount'] as int,
    occurredAt: DateTime.fromMillisecondsSinceEpoch(v['at'] as int),
    reason: v['reason'] as String,
  );

  Future<AgentExecution> executeRefundUpdate(AgentPreparedAction prep) => db.transaction(() async {
    final v = prep.normalized;
    final now = (await _refund(v['refund_id'])).refund.refund;
    if (!sameContent(now, v['source'] as Refund)) throw const AgentActionException('这笔退款刚刚被改过，请重新说一次');
    await _writeRefund(now.id, v);
    return AgentExecution(
      cardSummary: '已修改退款',
      observationSummary: '已修改退款 #${now.id}',
      undo: {
        'action': 'refund.update',
        'refund_id': now.id,
        'old': v['old'],
        'new': {'amount': v['amount'], 'at': v['at'], 'reason': v['reason']},
      },
    );
  });

  Future<Refund?> _refundRow(Object? raw) =>
      (db.select(db.refunds)..where((r) => r.id.equals(_id(raw, 'refund_id')))).getSingleOrNull();

  /// 退款还是这一步做完时的样子。旧版记录没存改后的值，只能看版本号是不是停在 [rev]。
  static bool _asLeft(Refund row, Object? after, int rev) => after is Map
      ? row.amount == after['amount'] &&
          row.occurredAt.millisecondsSinceEpoch ~/ 1000 == (after['at'] as int) ~/ 1000 &&
          row.reason == after['reason']
      : row.rev == rev;

  Future<String> undoRefundCreate(Map<String, dynamic> undo) async {
    if (undo['refund_id'] == null) return '已撤销退款';
    final row = await _refundRow(undo['refund_id']);
    if (row == null || row.deletedAt != null) return '这笔退款已经删掉了';
    final images = await AttachmentRepository(db).getAttachments(AttachmentOwnerType.refund, row.id);
    if (!_asLeft(row, undo['new'], 1) || images.isNotEmpty) {
      throw const AgentActionException('这笔退款后来改过或加了图片，没有撤销');
    }
    await RefundRepository(db).softDeleteRefund(row.id);
    return '已撤销退款';
  }

  Future<String> undoRefundUpdate(Map<String, dynamic> undo) async {
    final row = await _refundRow(undo['refund_id']);
    if (row == null || row.deletedAt != null) throw const AgentActionException('这笔退款后来删掉了，没有撤销');
    if (!_asLeft(row, undo['new'], 2)) throw const AgentActionException('这笔退款后来又改过，没有撤销');
    await _writeRefund(row.id, Map<String, dynamic>.from(undo['old'] as Map));
    return '已恢复原来的退款';
  }

  Future<AgentPreparedAction> prepareRefundDelete(AgentAction action) async {
    final (:refund, :bill) = await _refund(action.arguments['refund_id']);
    final r = refund.refund;
    final images = refund.attachments.length;
    return AgentPreparedAction(
      action: action,
      summary: '删除「${_name(bill)}」的退款',
      preview: '账单实付会变回 ${_money(computeNetAmountCents(amountCents: bill.bill.amount, refundedCents: bill.refundedCents - r.amount, reimbursedCents: bill.reimbursedCents))}。${images > 0 ? '退款的 $images 张图片也会一起删掉。' : ''}',
      diff: [AgentDiffLine('退款', '${_money(r.amount)} · ${_time(r.occurredAt)}', '删除')],
      normalized: {'bill': bill, 'refund': refund},
    );
  }

  Future<AgentExecution> executeRefundDelete(AgentPreparedAction prep) async {
    final refund = prep.normalized['refund'] as RefundWithAttachments;
    final now = refund.refund;
    final id = now.id;
    return db.transaction(() async {
      try {
        await RefundRepository(db).softDeleteRefund(
          id, expected: refund, expectedBill: prep.normalized['bill'] as BillDetail,
        );
      } on EditConflict {
        throw const AgentActionException('账单、退款或图片已有变化，请重新确认');
      }
      final images = await (db.select(db.attachments)
            ..where((a) => a.id.isIn([for (final a in refund.attachments) a.id])))
          .get();
      return AgentExecution(
        cardSummary: '已删除退款 ${_money(now.amount)}',
        observationSummary: '已删除退款 #$id',
        undo: {
          'action': 'refund.delete',
          'refund_id': id,
          'refund_uuid': now.uuid,
          'rev_after': (await _refundRow(id))!.rev,
          'images': [for (final a in images) a.id],
          'image_revs': {for (final a in images) '${a.id}': a.rev},
        },
      );
    });
  }

  Future<String> undoRefundDelete(Map<String, dynamic> undo) async {
    final row = await _refundRow(undo['refund_id']);
    // 旧版记录没存版本号：第 2 版说明只删过这一次。
    if (row == null || row.deletedAt == null || row.rev != (undo['rev_after'] ?? 2) ||
        (undo['refund_uuid'] != null && row.uuid != undo['refund_uuid'])) {
      throw const AgentActionException('这笔退款后来又恢复或改过，没有撤销');
    }
    await RefundRepository(db).restoreRefund(row.id);
    final revs = undo['image_revs'] as Map?;
    for (final raw in undo['images'] as List) {
      final id = (raw as num).toInt();
      final image = await (db.select(db.attachments)..where((a) => a.id.equals(id))).getSingleOrNull();
      if (image == null || image.ownerType != AttachmentOwnerType.refund || image.ownerId != row.id) continue;
      await AttachmentRepository(db).restoreAttachment(id, expectedRev: revs?['$id'] as int?);
    }
    return '已恢复这笔退款';
  }

  Future<AgentPreparedAction> prepareBillImages(AgentAction action) async {
    final d = await _detail(action.arguments['bill_id']);
    final all = [for (final a in d.attachments) a.id];
    if (all.isEmpty) throw const AgentActionException('这笔账单没有图片');
    List<int> pick(String key) => {
      for (final n in action.arguments[key] is List ? action.arguments[key] as List : const [])
        switch (_id(n, '$key 里的第几张')) {
          final i when i >= 1 && i <= all.length => all[i - 1],
          final i => throw AgentActionException('没有第 $i 张，一共 ${all.length} 张'),
        },
    }.toList();
    final gone = pick('delete');
    final first = [for (final id in pick('first')) if (!gone.contains(id)) id];
    if (gone.isEmpty && first.isEmpty) throw const AgentActionException('要写 delete 或 first');
    final left = [...first, for (final id in all) if (!gone.contains(id) && !first.contains(id)) id];
    String names(Iterable<int> ids) => ids.isEmpty ? '没有图片' : [for (final id in ids) '第 ${all.indexOf(id) + 1} 张'].join('、');
    return AgentPreparedAction(
      action: action,
      summary: '调整「${_name(d)}」的图片',
      preview: '',
      diff: [
        if (gone.isNotEmpty) AgentDiffLine('删除', names(gone), '剩 ${left.length} 张'),
        if (first.isNotEmpty) AgentDiffLine('顺序', names(all), names(left)),
      ],
      normalized: {'bill_id': d.bill.id, 'images': d.attachments, 'gone': gone, 'left': left},
    );
  }

  Future<AgentExecution> executeBillImages(AgentPreparedAction prep) async {
    final v = prep.normalized;
    final billId = v['bill_id'] as int;
    final images = v['images'] as List<Attachment>;
    final gone = (v['gone'] as List).cast<int>();
    final revs = <String, int>{};
    final repo = AttachmentRepository(db);
    await db.transaction(() async {
      if (!sameContentList(images, (await _detail(billId)).attachments)) {
        throw const AgentActionException('图片刚刚变过，请重新说一次');
      }
      for (final id in gone) {
        final rev = await repo.removeAttachment(id);
        if (rev == null) throw const AgentActionException('图片刚刚变过，请重新说一次');
        revs['$id'] = rev;
      }
      await repo.reorderAttachments(
        ownerType: AttachmentOwnerType.bill,
        ownerId: billId,
        orderedIds: (v['left'] as List).cast<int>(),
      );
    });
    return AgentExecution(
      cardSummary: gone.isEmpty ? '已调整图片顺序' : '已删除 ${gone.length} 张图片',
      observationSummary: '已调整账单 #$billId 的图片',
      undo: {
        'action': 'bill.images', 'bill_id': billId,
        'all': [for (final a in images) a.id], 'gone': gone, 'left': v['left'],
        'image_revs': revs,
        'image_uuids': {for (final a in images) if (revs.containsKey('${a.id}')) '${a.id}': a.uuid},
      },
    );
  }

  Future<String> undoBillImages(Map<String, dynamic> undo) async {
    final billId = _id(undo['bill_id'], 'bill_id');
    List<int> ids(String key) => [for (final id in undo[key] as List) (id as num).toInt()];
    final all = ids('all'), gone = ids('gone');
    final left = undo['left'] is List ? ids('left') : null;
    final repo = AttachmentRepository(db);
    Future<List<int>> order() async =>
        [for (final a in await repo.getAttachments(AttachmentOwnerType.bill, billId)) a.id];
    return db.transaction(() async {
      if (await BillRepository(db).getBill(billId) == null) {
        throw const AgentActionException('账单已经删掉了，没有撤销');
      }
      final before = await order();
      // 这次留下的图相对先后变了就是后来又调过；旧版记录没存改后的顺序，分不清，也不动顺序。
      final reordered = left == null || left.where(before.contains).join(',') != before.where(left.contains).join(',');
      final why = left == null ? '这条记录是旧版本存的，分不清后来有没有调过顺序' : '后来又调过顺序';
      if (reordered && gone.isEmpty) throw AgentActionException('$why，顺序没有动，没有撤销');
      for (final id in gone) {
        final restored = await repo.restoreAttachment(
          id,
          expectedRev: (undo['image_revs'] as Map?)?['$id'] as int?,
          expectedUuid: (undo['image_uuids'] as Map?)?['$id'] as String?,
        );
        if (!restored) throw const AgentActionException('图片后来又改过，没有撤销');
      }
      final now = await order();
      final first = reordered ? before : [...all.where(now.contains)];
      await repo.reorderAttachments(
        ownerType: AttachmentOwnerType.bill,
        ownerId: billId,
        orderedIds: [...first, ...now.where((id) => !first.contains(id))],
      );
      return reordered ? '已恢复删掉的图片。$why，顺序没有动' : '已恢复原来的图片';
    });
  }
}
