import 'package:drift/drift.dart';
import 'package:uuid/uuid.dart';

import '../../core/utils/money.dart';
import '../database/app_database.dart';
import '../database/tables.dart';
import 'bill_repository.dart';
import 'event_repository.dart';
import 'models.dart';

/// 合并做不成的原因，直接给用户看。
class BillMergeError extends StateError {
  BillMergeError(super.message);

  @override
  String toString() => message;
}

/// 一次合并动了什么，撤销时照着放回去。
class BillMerged {
  const BillMerged({
    required this.keptBefore,
    required this.keptRev,
    required this.movedAttachments,
    required this.movedRefunds,
    required this.addedTagLinks,
    required this.deletions,
    required this.relinked,
    required this.joinedEvents,
  });

  /// 留下来的那笔在合并之前的样子。
  final Bill keptBefore;

  /// 合并完它的版本号；之后又被改过就不撤销了。
  final int keptRev;

  /// 挪过来的图片：编号 → 原来属于哪笔、原来排在哪。
  final Map<int, (int, double)> movedAttachments;

  /// 挪过来的退款：编号 → 原来属于哪笔。
  final Map<int, int> movedRefunds;

  /// 新加的标签关联。
  final List<int> addedTagLinks;

  /// 被合并掉、进了回收站的那几笔。
  final List<BillDeletion> deletions;

  /// 改挂过来的从账单：编号 → 原来的主账单。
  final Map<int, String?> relinked;

  /// 替被合并的账单顶进去的「一件事」。
  final List<int> joinedEvents;

  int get keptId => keptBefore.id;
  int get mergedCount => deletions.length + 1;

  /// 助手的操作记录里存一份，重开 App 以后还能撤销。
  Map<String, dynamic> toJson() => {
    'kept': keptBefore.toJson(),
    'rev': keptRev,
    'attachments': {for (final e in movedAttachments.entries) '${e.key}': [e.value.$1, e.value.$2]},
    'refunds': {for (final e in movedRefunds.entries) '${e.key}': e.value},
    'tag_links': addedTagLinks,
    'deletions': [for (final d in deletions) d.toJson()],
    'relinked': {for (final e in relinked.entries) '${e.key}': e.value},
    'events': joinedEvents,
  };

  factory BillMerged.fromJson(Map<String, dynamic> json) {
    int n(Object? v) => (v as num).toInt();
    Map<int, T> byId<T>(String key, T Function(Object? v) of) => {
      for (final e in (json[key] as Map? ?? const {}).entries) int.parse('${e.key}'): of(e.value),
    };
    return BillMerged(
      keptBefore: Bill.fromJson(Map<String, dynamic>.from(json['kept'] as Map)),
      keptRev: n(json['rev']),
      movedAttachments: byId('attachments', (v) => (n((v as List)[0]), (v[1] as num).toDouble())),
      movedRefunds: byId('refunds', n),
      addedTagLinks: [for (final v in json['tag_links'] as List? ?? const []) n(v)],
      deletions: [
        for (final d in json['deletions'] as List? ?? const []) BillDeletion.fromJson(Map<String, dynamic>.from(d as Map)),
      ],
      relinked: byId('relinked', (v) => v as String?),
      joinedEvents: [for (final v in json['events'] as List? ?? const []) n(v)],
    );
  }
}

/// 把几笔已经记下的账单合成一笔：金额相加（或者只留其中一笔的，用来处理记重了的），
/// 图片、退款、标签并到留下的那笔上，其余几笔进回收站。
class BillMerger {
  BillMerger(this.db);

  final AppDatabase db;
  static const _uuid = Uuid();

  late final _bills = BillRepository(db);

  /// 合并后的金额能选哪些：相加排第一个，后面是各笔不同的金额。
  static List<int> amountChoices(Iterable<Bill> bills) {
    final sum = bills.fold(0, (s, b) => s + b.amount);
    return [sum, ...{for (final b in bills) b.amount}.where((a) => a != sum)];
  }

  /// 能不能合；不能时抛 [BillMergeError]。返回按规矩挑出来留下的那笔。
  ///
  /// 留带着从账单的那笔（免得从账单没了主）；其次留金额对得上的；相加时留最大的一笔。
  static Bill check(List<Bill> bills, {required int amountCents, required Set<String> leading}) {
    if (bills.length < 2) throw BillMergeError('至少选两笔才能合并');
    if (bills.any((b) => b.type == BillType.transfer)) throw BillMergeError('转账不能合并');
    if ({for (final b in bills) b.type}.length > 1) throw BillMergeError('支出和收入不能合成一笔');
    if ({for (final b in bills) b.excluded}.length > 1) {
      throw BillMergeError('有的计入收支、有的不计入，先改成一样的再合并');
    }
    if ({for (final b in bills) b.reimburseStatus}.length > 1) {
      throw BillMergeError('这几笔的报销情况不一样，先分别处理好再合并');
    }
    if (!amountChoices(bills).contains(amountCents)) throw BillMergeError('合并后的金额只能是几笔相加，或者其中一笔的金额');
    final sum = bills.fold(0, (s, b) => s + b.amount);
    int rank(Bill b) => leading.contains(b.uuid)
        ? 0
        : amountCents != sum && b.amount == amountCents
        ? 1
        : 2;
    final sorted = [...bills]..sort((a, b) {
      final byRank = rank(a).compareTo(rank(b));
      if (byRank != 0) return byRank;
      final byAmount = b.amount.compareTo(a.amount);
      if (byAmount != 0) return byAmount;
      final byTime = a.occurredAt.compareTo(b.occurredAt);
      return byTime != 0 ? byTime : a.id.compareTo(b.id);
    });
    return sorted.first;
  }

  /// [amountCents] 不写就是几笔相加。
  Future<BillMerged> merge(Iterable<int> ids, {int? amountCents}) => db.transaction(() async {
    final wanted = ids.toSet();
    final bills = await (db.select(db.bills)..where((b) => b.deletedAt.isNull() & b.id.isIn(wanted))).get();
    if (bills.length != wanted.length) throw BillMergeError('有账单不在了，重新选一下');
    final sum = bills.fold(0, (s, b) => s + b.amount);
    final amount = amountCents ?? sum;
    final uuids = [for (final b in bills) b.uuid];
    final subs = await (db.select(db.bills)..where((b) => b.deletedAt.isNull() & b.mainUuid.isIn(uuids))).get();
    final leading = {for (final s in subs) s.mainUuid!};
    final keep = check(bills, amountCents: amount, leading: leading);
    final others = [for (final b in bills) if (b.id != keep.id) b];
    final otherIds = [for (final b in others) b.id];
    final otherUuids = {for (final b in others) b.uuid};

    // 留下的这笔还挂着别人的话，被合并的那些带着的从账单就没处去了。
    final keepHasMain = keep.mainUuid != null && !otherUuids.contains(keep.mainUuid);
    final orphans = [for (final s in subs) if (otherUuids.contains(s.mainUuid) && s.id != keep.id) s];
    if (keepHasMain && orphans.isNotEmpty) {
      throw BillMergeError('要留下的那笔挂在别的主账单下面，被合并的又带着从账单：先解除一边的关联');
    }

    final allIds = [for (final b in bills) b.id];
    final refunds = await (db.select(db.refunds)..where((r) => r.deletedAt.isNull() & r.billId.isIn(allIds))).get();
    final refunded = refunds.fold(0, (s, r) => s + r.amount);
    final summing = amount == sum;
    final done = keep.reimburseStatus == ReimburseStatus.done;
    final reimbursed = !done
        ? 0
        : summing
        ? bills.fold(0, (s, b) => s + b.reimbursedAmount)
        : keep.reimbursedAmount;
    if (refunded + reimbursed > amount) {
      throw BillMergeError(
        '这几笔已经退的、报销的加起来有 ${formatCents(refunded + reimbursed, withSymbol: true)}，'
        '比合并后的 ${formatCents(amount, withSymbol: true)} 多',
      );
    }

    final now = DateTime.now();
    String first(String Function(Bill b) of) =>
        [keep, ...others].map(of).firstWhere((v) => v.trim().isNotEmpty, orElse: () => '');
    final categories = {for (final c in await db.select(db.categories).get()) c.id: c};
    final discount = summing ? bills.fold(0, (s, b) => s + (b.discountAmount > 0 ? b.discountAmount : 0)) : keep.discountAmount;
    final account = [keep, ...others].firstWhere((b) => b.accountId != null || b.account.trim().isNotEmpty, orElse: () => keep);
    final dates = [for (final b in bills) ?b.reimbursedAt]..sort();
    await (db.update(db.bills)..where((b) => b.id.equals(keep.id))).write(
      BillsCompanion(
        amount: Value(amount),
        originalAmount: Value(discount > 0 ? amount + discount : 0),
        discountAmount: Value(discount > 0 ? discount : 0),
        title: Value(first((b) => b.title)),
        merchant: Value(first((b) => b.merchant)),
        categoryId: Value(keep.categoryId ?? others.map((b) => b.categoryId).nonNulls.firstOrNull),
        account: Value(account.account),
        accountId: Value(account.accountId),
        memberId: Value(keep.memberId ?? others.map((b) => b.memberId).nonNulls.firstOrNull),
        note: Value(_notes(keep, others, categories)),
        reimbursedAmount: Value(reimbursed),
        reimbursedAt: Value(done ? (summing && dates.isNotEmpty ? dates.last : keep.reimbursedAt) : null),
        reimburseNote: Value(summing ? _lines([keep.reimburseNote, for (final b in others) b.reimburseNote]) : keep.reimburseNote),
        // 主账单被合并进来了：自己顶上去当主账单。
        mainUuid: Value(keepHasMain ? keep.mainUuid : null),
        updatedAt: Value(now),
        rev: Value(keep.rev + 1),
      ),
    );

    // 标签取并集。
    final links = await (db.select(db.billTags)..where((l) => l.deletedAt.isNull() & l.billId.isIn(allIds))).get();
    final has = {for (final l in links) if (l.billId == keep.id) l.tagId};
    final addedTagLinks = <int>[];
    for (final tagId in {for (final l in links) if (l.billId != keep.id) l.tagId}.difference(has)) {
      addedTagLinks.add(await db.into(db.billTags).insert(
        BillTagsCompanion.insert(
          uuid: _uuid.v4(), billId: keep.id, tagId: tagId, createdAt: now, updatedAt: now, deviceId: Value(db.deviceId),
        ),
      ));
    }

    // 图片接在后面，退款跟着走。
    final images = await (db.select(db.attachments)
          ..where((a) => a.deletedAt.isNull() & a.ownerType.equalsValue(AttachmentOwnerType.bill) & a.ownerId.isIn(allIds))
          ..orderBy([(a) => OrderingTerm.asc(a.ownerId), (a) => OrderingTerm.asc(a.sortKey)]))
        .get();
    var sortKey = images.where((a) => a.ownerId == keep.id).fold(0.0, (m, a) => a.sortKey > m ? a.sortKey : m);
    final movedAttachments = <int, (int, double)>{};
    for (final image in images.where((a) => a.ownerId != keep.id)) {
      sortKey += 1024;
      movedAttachments[image.id] = (image.ownerId, image.sortKey);
      await (db.update(db.attachments)..where((a) => a.id.equals(image.id))).write(
        AttachmentsCompanion(ownerId: Value(keep.id), sortKey: Value(sortKey), updatedAt: Value(now), rev: Value(image.rev + 1)),
      );
    }
    final movedRefunds = <int, int>{};
    for (final refund in refunds.where((r) => r.billId != keep.id)) {
      movedRefunds[refund.id] = refund.billId;
      await (db.update(db.refunds)..where((r) => r.id.equals(refund.id))).write(
        RefundsCompanion(billId: Value(keep.id), updatedAt: Value(now), rev: Value(refund.rev + 1)),
      );
    }

    // 被合并的账单带着的从账单，改挂到留下的这笔下面。
    final relinked = await _bills.setMainUuids({for (final s in orphans) s.id: keep.uuid});

    // 被合并的账单在哪件事里，留下的这笔就顶进去，那件事的合计才不会少。
    final events = EventRepository(db);
    final joinedEvents = <int>[];
    for (final e in await events.getEvents()) {
      final inside = {for (final l in await events.getLinks(e.event.id)) ?l.bill};
      if (inside.contains(keep.uuid) || inside.intersection(otherUuids).isEmpty) continue;
      await events.attach(e.event.id, billUuids: [keep.uuid]);
      joinedEvents.add(e.event.id);
    }

    final deletions = await _bills.batchDeleteBills(otherIds);
    return BillMerged(
      keptBefore: keep,
      keptRev: keep.rev + 1,
      movedAttachments: movedAttachments,
      movedRefunds: movedRefunds,
      addedTagLinks: addedTagLinks,
      deletions: deletions,
      relinked: relinked,
      joinedEvents: joinedEvents,
    );
  });

  /// 撤销一次合并。留下的那笔之后又被改过、或者已经删了，就不动，返回 false。
  Future<bool> undo(BillMerged m) => db.transaction(() async {
    final kept = await _bills.getBill(m.keptId);
    if (kept == null || kept.rev != m.keptRev) return false;
    final now = DateTime.now();
    final events = EventRepository(db);
    for (final id in m.joinedEvents) {
      if (await events.getRow(id) != null) await events.detach(id, billUuid: kept.uuid);
    }
    await _bills.restoreDeletions(m.deletions);
    for (final MapEntry(key: id, value: billId) in m.movedRefunds.entries) {
      final refund = await (db.select(db.refunds)..where((r) => r.id.equals(id))).getSingleOrNull();
      if (refund == null || refund.billId != m.keptId) continue;
      await (db.update(db.refunds)..where((r) => r.id.equals(id))).write(
        RefundsCompanion(billId: Value(billId), updatedAt: Value(now), rev: Value(refund.rev + 1)),
      );
    }
    for (final MapEntry(key: id, value: (owner, sortKey)) in m.movedAttachments.entries) {
      final image = await (db.select(db.attachments)..where((a) => a.id.equals(id))).getSingleOrNull();
      if (image == null || image.ownerId != m.keptId || image.ownerType != AttachmentOwnerType.bill) continue;
      await (db.update(db.attachments)..where((a) => a.id.equals(id))).write(
        AttachmentsCompanion(ownerId: Value(owner), sortKey: Value(sortKey), updatedAt: Value(now), rev: Value(image.rev + 1)),
      );
    }
    for (final id in m.addedTagLinks) {
      final link = await (db.select(db.billTags)..where((l) => l.id.equals(id))).getSingleOrNull();
      if (link == null || link.deletedAt != null) continue;
      await (db.update(db.billTags)..where((l) => l.id.equals(id))).write(
        BillTagsCompanion(deletedAt: Value(now), updatedAt: Value(now), rev: Value(link.rev + 1)),
      );
    }
    await _bills.setMainUuids(m.relinked);
    final b = m.keptBefore;
    await (db.update(db.bills)..where((x) => x.id.equals(b.id))).write(
      BillsCompanion(
        amount: Value(b.amount),
        originalAmount: Value(b.originalAmount),
        discountAmount: Value(b.discountAmount),
        title: Value(b.title),
        merchant: Value(b.merchant),
        categoryId: Value(b.categoryId),
        account: Value(b.account),
        accountId: Value(b.accountId),
        memberId: Value(b.memberId),
        note: Value(b.note),
        reimbursedAmount: Value(b.reimbursedAmount),
        reimbursedAt: Value(b.reimbursedAt),
        reimburseNote: Value(b.reimburseNote),
        mainUuid: Value(b.mainUuid),
        updatedAt: Value(now),
        rev: Value(kept.rev + 1),
      ),
    );
    return true;
  });

  static String _lines(Iterable<String> texts) {
    final out = <String>[];
    for (final line in texts.expand((t) => t.split('\n'))) {
      final clean = line.trim();
      if (clean.isNotEmpty && !out.contains(clean)) out.add(clean);
    }
    return out.join('\n');
  }

  /// 备注合到一起，末尾写明合并了哪几笔：被合并的进了回收站，这一行说得清这笔钱是怎么来的。
  static String _notes(Bill keep, List<Bill> others, Map<int, Category> categories) {
    String name(Bill b) =>
        '${billDisplayTitle(b, categories[b.categoryId])} ${formatCents(b.amount, withSymbol: true)}';
    final shown = [keep, ...others].take(4).map(name).join('、');
    final more = others.length + 1 > 4 ? ' 等' : '';
    return _lines([keep.note, for (final b in others) b.note, '合并了 ${others.length + 1} 笔：$shown$more']);
  }
}
