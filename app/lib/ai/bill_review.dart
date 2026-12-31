import 'dart:io';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;

import '../core/services/gallery_service.dart';
import '../core/utils/money.dart';
import '../data/database/app_database.dart';
import '../data/database/tables.dart';
import '../data/ledgers/ledger_providers.dart';
import '../data/providers.dart';
import '../data/repositories/attachment_repository.dart';
import '../data/repositories/edit_conflict.dart';
import '../data/repositories/models.dart';
import '../data/repositories/refund_repository.dart';
import 'ai_duplicate_checker.dart';
import 'ai_import_job.dart';
import 'ai_preferences.dart';
import 'ai_reflection.dart';
import 'refund_candidates.dart';

/// 把几次识别的账单放在一起核对，清单页和 AI 助手共用。
final billReviewProvider = Provider<BillReview Function(Iterable<AiJob> jobs)>(
  (ref) =>
      (jobs) => BillReview._(ref, [...jobs]),
);

/// 待核对的一条，和它所在的那次识别。
class ReviewEntry {
  const ReviewEntry(this.job, this.draft);

  final AiJob job;
  final AiDraftState draft;

  bool get isRefund => draft.type == 'refund';

  String get title {
    for (final s in [draft.title, draft.merchant, draft.note.trim().split('\n').first]) {
      if (s.trim().isNotEmpty) return s.trim();
    }
    return isRefund ? '退款' : '未命名账单';
  }

  /// 这条的截图路径，按顺序。
  List<String> get imagePaths => [for (final i in draft.imageIndexes) ?job.imagePaths.elementAtOrNull(i)];
}

/// 还要用户处理、不处理就先不记的原因。
enum ReviewIssue { amount, category, refundTarget, refundTooMuch }

/// 退款退到哪：一起核对的另一条，或者已有的账单。
class ReviewRefundTarget {
  const ReviewRefundTarget({this.draft, this.billId, required this.title, required this.leftCents});

  final AiDraftState? draft;
  final int? billId;
  final String title;

  /// 还能退多少，不算这次的。
  final int leftCents;
}

class ReviewSaved {
  ReviewSaved._({
    required this.billIds,
    required this.billDates,
    required this.refunds,
    required this.skippedDuplicates,
    required this.held,
    required this.originals,
    required this.undo,
    required this._canUndo,
  });

  final List<int> billIds;
  final List<DateTime> billDates;
  final int refunds;

  /// 像是记过、没有再记的。
  final int skippedDuplicates;

  /// 还没处理好、留着的。
  final int held;

  /// 记下的这些图在手机相册里的编号。
  final Set<OriginalImage> originals;

  /// 把这次记的删掉，账单回到待核对。
  final Future<void> Function() undo;
  final bool Function() _canUndo;

  /// 之后又记过别的，截图已经清掉，就放不回待核对了。
  bool get canUndo => _canUndo();

  int get count => billIds.length + refunds;
}

class ReviewUndoConflict implements Exception {
  const ReviewUndoConflict();

  @override
  String toString() => '账单或待核对内容后来有变动，已保留当前记录';
}

class BillReview {
  BillReview._(this._ref, this.jobs);

  final Ref _ref;
  final List<AiJob> jobs;

  AiJobsController get _jobs => _ref.read(aiJobsProvider.notifier);

  int _generation = 0;
  Set<CategoryKind> _kinds = {};
  Map<int, ReviewRefundTarget> _bills = {};
  List<BillListItem> _history = const [];

  List<ReviewEntry> get entries => [
    for (final job in jobs)
      if (job.status == AiJobStatus.ready && _jobs.byId(job.id) == job)
        for (final d in job.drafts ?? const <AiDraftState>[]) ReviewEntry(job, d),
  ];

  // ---------------------------------------------------------------------------
  // 查
  // ---------------------------------------------------------------------------

  /// 重新和已有账单比对；改过金额、时间、类型、图片之后要调用。中途又查了一次时返回 false。
  Future<bool> refresh() async {
    final gen = ++_generation;
    final db = _ref.read(appDatabaseProvider);
    final list = entries;
    final shas = <AiDraftState, Set<String>>{};
    final duplicates = <AiDraftState, List<AiDuplicateMatch>>{};
    for (final e in list) {
      final d = e.draft;
      shas[d] = {for (final path in e.imagePaths) ?await _jobs.shaOf(path)};
      duplicates[d] = e.isRefund
          ? const []
          : await findDuplicateBills(
              db,
              type: _billType(d),
              amountCents: d.amountCents,
              occurredAt: d.occurredAt,
              imageShas: [...shas[d]!],
              ignoreBillIds: e.job.savedBillIds,
            );
    }
    final kinds = {
      for (final c in await _ref.read(categoryRepositoryProvider).getCategories()) c.kind,
    };
    final bills = <int, ReviewRefundTarget>{};
    for (final id in {
      for (final e in list) ...[
        ?e.draft.refundBillId,
        if (list.any((r) => r.draft.refundTo == e.draft)) ?duplicates[e.draft]!.firstOrNull?.billId,
      ],
    }) {
      if (await _billTarget(id) case final target?) bills[id] = target;
    }
    final history = list.any((e) => e.isRefund && e.draft.refundTo == null && !bills.containsKey(e.draft.refundBillId))
        ? await _ref.read(billRepositoryProvider).getAllItems()
        : const <BillListItem>[];
    if (gen != _generation) return false;

    _kinds = kinds;
    _bills = bills;
    _history = history;
    for (final (i, e) in list.indexed) {
      final d = e.draft;
      d.duplicates = duplicates[d]!;
      if (!bills.containsKey(d.refundBillId)) d.refundBillId = null;
      d.twin = list
          .take(i)
          .where((o) => o.job != e.job && !o.draft.skip && _sameBill(o.draft, d, shas))
          .firstOrNull
          ?.draft;
      if (!d.skipChosen) d.skip = (d.duplicate?.strong ?? false) || d.twin != null;
    }
    _changed();
    return true;
  }

  static bool _sameBill(AiDraftState a, AiDraftState b, Map<AiDraftState, Set<String>> shas) {
    if (a.type != b.type || a.amountCents != b.amountCents) return false;
    if (shas[a]!.intersection(shas[b]!).isNotEmpty) return true;
    final (x, y) = (a.occurredAt, b.occurredAt);
    return x != null && y != null && isCloseInTime(x, y);
  }

  Future<ReviewRefundTarget?> _billTarget(int id) async {
    final detail = await _ref.read(billRepositoryProvider).getBillDetail(id);
    if (detail == null) return null;
    return ReviewRefundTarget(
      billId: id,
      title: billDisplayTitle(detail.bill, detail.category),
      leftCents: await _ref.read(refundRepositoryProvider).refundableCents(id),
    );
  }

  static BillType _billType(AiDraftState d) => d.type == 'income' ? BillType.income : BillType.expense;

  /// 退款退到哪；还没定下来返回 null。原来那条不记时，跟着找到它对应的账单。
  ReviewRefundTarget? refundTargetOf(ReviewEntry e) {
    final all = entries;
    ReviewRefundTarget? pending(AiDraftState? d) {
      final at = all.where((o) => o.draft == d && !o.isRefund).firstOrNull;
      return at == null
          ? null
          : ReviewRefundTarget(draft: d, title: at.title, leftCents: d!.amountCents - d.refundedCents);
    }

    final to = pending(e.draft.refundTo)?.draft;
    if (to == null) return _bills[e.draft.refundBillId];
    if (!to.skip) return pending(to);
    if (to.twin case final twin? when !twin.skip) return pending(twin);
    return _bills[to.duplicate?.billId];
  }

  /// 这条为什么还不能记；不看它是不是「不记」。
  ReviewIssue? issueOf(ReviewEntry e) {
    final d = e.draft;
    if (d.amountCents <= 0 || d.needsAmountConfirm) return ReviewIssue.amount;
    if (!e.isRefund) {
      final kind = d.type == 'income' ? CategoryKind.income : CategoryKind.expense;
      return d.categoryId == null && _kinds.contains(kind) ? ReviewIssue.category : null;
    }
    final target = refundTargetOf(e);
    if (target == null) return ReviewIssue.refundTarget;
    final asked = entries.where((o) => o.isRefund && !o.draft.skip).fold(0, (sum, o) {
      final t = refundTargetOf(o);
      return t != null && t.draft == target.draft && t.billId == target.billId
          ? sum + o.draft.amountCents
          : sum;
    });
    return asked > target.leftCents ? ReviewIssue.refundTooMuch : null;
  }

  /// 这次先不记、留着的：自己还没处理好，或者要退到的那条还没处理好。
  bool isHeld(ReviewEntry e) {
    if (e.draft.skip) return false;
    if (issueOf(e) != null) return true;
    final to = e.isRefund ? refundTargetOf(e)?.draft : null;
    return to != null && isHeld(entries.firstWhere((o) => o.draft == to));
  }

  /// 要放到前面让用户先看的。
  bool needsLook(ReviewEntry e) =>
      (e.draft.duplicate?.strong ?? false) ||
      e.draft.twin != null ||
      issueOf(e) != null ||
      (!e.draft.amountConfirmed && e.draft.amountCheck?.notBill != null);

  List<ReviewEntry> get ready => [
    for (final e in entries)
      if (!e.draft.skip && !isHeld(e)) e,
  ];

  /// [only] 里现在能记的；退款要退到的那条不一起记，就先不记它。
  List<ReviewEntry> readyIn(Iterable<ReviewEntry>? only) {
    if (only == null) return ready;
    final picked = {for (final e in only) e.draft};
    return [
      for (final e in ready)
        if (picked.contains(e.draft) &&
            (!e.isRefund || switch (refundTargetOf(e)?.draft) { null => true, final to => picked.contains(to) }))
          e,
    ];
  }

  /// 这笔退款最可能退的是哪几笔。
  ({List<ReviewEntry> pending, List<BillListItem> bills}) likelyTargets(ReviewEntry e) {
    final names = [e.draft.title, e.draft.merchant];
    return (
      pending: [
        for (final o in entries)
          if (o.draft.type == 'expense' &&
              !o.draft.skip &&
              o.draft.amountCents - o.draft.refundedCents >= e.draft.amountCents &&
              (o.draft.amountCents == e.draft.amountCents ||
                  sharesName(names, '${o.draft.title}\n${o.draft.merchant}\n${o.draft.note}')))
            o,
      ],
      bills: rankRefundTargets(
        _history,
        amountCents: e.draft.amountCents,
        names: names,
        at: e.draft.occurredAt,
      ).likely,
    );
  }

  /// 记下以后可以移到相册回收站的原图；留着没记的还在用的不算。
  Set<OriginalImage> originalsOf(Iterable<ReviewEntry> saved) {
    final done = saved.toList();
    final drafts = {for (final e in done) e.draft};
    return {
      for (final e in done)
        for (final i in e.draft.imageIndexes)
          if (!entries.any(
            (o) => o.job == e.job && !drafts.contains(o.draft) && !o.draft.skip && o.draft.imageIndexes.contains(i),
          ))
            ?e.job.originals.elementAtOrNull(i),
    };
  }

  // ---------------------------------------------------------------------------
  // 改
  // ---------------------------------------------------------------------------

  void _changed() {
    for (final job in jobs) {
      if (_jobs.byId(job.id) == job) _jobs.notifyChanged(job.id);
    }
  }

  /// 改草稿内容，改完存到本机。会影响查重的改动另外再 [refresh]。
  void edit(void Function() change) {
    change();
    _changed();
  }

  void setSkip(Iterable<ReviewEntry> list, bool skip) => edit(() {
    for (final e in list) {
      e.draft
        ..skip = skip
        ..skipChosen = true;
    }
  });

  /// 只改类型对得上的，返回改了几条。
  int setCategory(Iterable<ReviewEntry> list, Category category, String path) {
    final kind = category.kind == CategoryKind.income ? 'income' : 'expense';
    final fit = [
      for (final e in list)
        if (e.draft.type == kind) e.draft,
    ];
    edit(() {
      for (final d in fit) {
        d
          ..categoryId = category.id
          ..categoryPath = path;
      }
    });
    return fit.length;
  }

  void setAccount(Iterable<ReviewEntry> list, Account? account) => edit(() {
    for (final e in list) {
      e.draft
        ..accountId = account?.id
        ..accountName = account?.name;
    }
  });

  void addTags(Iterable<ReviewEntry> list, Iterable<Tag> tags) => edit(() {
    for (final e in list) {
      for (final t in tags) {
        if (e.draft.tagIds.contains(t.id)) continue;
        e.draft
          ..tagIds = [...e.draft.tagIds, t.id]
          ..tagNames = [...e.draft.tagNames, t.name];
      }
    }
  });

  /// 换成这几张图，没见过的先存一份。
  Future<void> setImages(ReviewEntry e, List<String> paths) async {
    final fresh = [
      for (final path in paths)
        if (!e.job.imagePaths.contains(path)) path,
    ];
    final added = fresh.isEmpty ? const <int>[] : await _jobs.addImages(e.job, fresh);
    edit(() {
      e.draft.imageIndexes = [
        for (final path in paths)
          fresh.contains(path) ? added[fresh.indexOf(path)] : e.job.imagePaths.indexOf(path),
      ];
    });
  }

  /// 合成一笔时金额可以用哪个：加起来的，或者其中一笔的。只有一种可能时不用问。
  static List<({int cents, bool sum})> mergeAmounts(Iterable<ReviewEntry> list) {
    final all = list.toList();
    final bills = [
      for (final e in all)
        if (!e.isRefund) e,
    ];
    final amounts = [for (final e in bills.isEmpty ? all : bills) e.draft.amountCents];
    return [
      for (final cents in {...amounts}) (cents: cents, sum: false),
      if (amounts.length > 1) (cents: amounts.fold(0, (a, b) => a + b), sum: true),
    ];
  }

  static bool canMerge(Iterable<ReviewEntry> list) =>
      list.length > 1 && !{'income', 'expense'}.every((t) => list.any((e) => e.draft.type == t));

  /// 把几条合成一笔：图片、标签、备注都并过去；一起选中的退款算作它已经退掉的钱。
  Future<ReviewEntry> merge(List<ReviewEntry> list, ({int cents, bool sum}) amount) async {
    if (!canMerge(list) || !mergeAmounts(list).contains(amount)) throw StateError('草稿已变化，请重新选择');
    final bills = list.where((e) => !e.isRefund).toList();
    final kin = bills.isEmpty ? list : bills;
    final main = amount.sum
        ? kin.reduce((a, b) => b.draft.amountCents > a.draft.amountCents ? b : a)
        : kin.firstWhere((e) => e.draft.amountCents == amount.cents);
    final to = main.draft;
    // 在跨任务复制图片、修改主项之前检查整组退款，不能部分计入再删掉来源。
    if (bills.isNotEmpty) {
      final refunded = list.fold<int>(0, (sum, e) => sum + (e.isRefund ? e.draft.amountCents : e.draft.refundedCents));
      if (refunded > 0 && to.type != 'expense') throw StateError('退款只能合并到支出，请分开核对');
      if (refunded > amount.cents) throw StateError('退款总额超过合并金额，请分开核对');
      if (!amount.sum && bills.any((e) => e != main && e.draft.refundedCents > 0)) {
        throw StateError('其他账单已有退款，请选择合计金额或分开核对');
      }
    }
    final others = [
      for (final e in list)
        if (e != main) e,
    ];
    final images = <AiDraftState, List<int>>{};
    for (final e in others) {
      images[e.draft] = e.job == main.job
          ? e.draft.imageIndexes
          : await _jobs.addImages(main.job, e.imagePaths, from: e.job);
    }
    if (amount.sum) {
      final before = kin.fold(0, (sum, e) {
        final d = e.draft;
        return sum + (d.discountCents > 0 ? d.originalAmountCents : d.amountCents);
      });
      to
        ..amountCents = amount.cents
        ..discountCents = before - amount.cents
        ..originalAmountCents = before > amount.cents ? before : 0
        ..refundedCents = kin.fold(0, (sum, e) => sum + e.draft.refundedCents);
    }
    to.amountConfirmed = true;
    for (final e in others) {
      final d = e.draft;
      to
        ..imageIndexes = {...to.imageIndexes, ...images[d]!}.toList()
        ..note = mergeNoteLines(to.note, d.note)
        ..title = to.title.trim().isEmpty ? d.title : to.title
        ..merchant = to.merchant.trim().isEmpty ? d.merchant : to.merchant
        ..occurredAt ??= d.occurredAt
        ..accountId ??= d.accountId
        ..accountName ??= d.accountName;
      if (to.categoryId == null && d.type == to.type) {
        to
          ..categoryId = d.categoryId
          ..categoryPath = d.categoryPath;
      }
      for (final (i, id) in d.tagIds.indexed) {
        if (to.tagIds.contains(id)) continue;
        to
          ..tagIds = [...to.tagIds, id]
          ..tagNames = [...to.tagNames, d.tagNames[i]];
      }
      if (e.isRefund && to.type == 'expense') {
        to
          ..refundedCents += d.amountCents
          ..refundedAt ??= d.occurredAt;
      }
    }
    final gone = {for (final e in others) e.draft};
    for (final e in entries) {
      if (gone.contains(e.draft.refundTo)) e.draft.refundTo = to;
    }
    to
      ..refundTo = gone.contains(to.refundTo) || to.refundTo == to ? null : to.refundTo
      ..skip = false
      ..skipChosen = false;
    for (final job in {for (final e in others) e.job}) {
      job.drafts = [
        for (final d in job.drafts!)
          if (!gone.contains(d)) d,
      ];
      if (job.drafts!.isEmpty) _jobs.finish(job);
    }
    await refresh();
    return main;
  }

  /// 记住现在的样子，返回的函数能换回来。
  void Function() snapshot() {
    final before = [
      for (final job in jobs)
        if (_jobs.byId(job.id) == job && job.drafts != null)
          (job, [for (final d in job.drafts!) (d, d.copy())], [...?job.unassigned]),
    ];
    return () {
      for (final (job, drafts, unassigned) in before) {
        for (final (d, was) in drafts) {
          d.restore(was);
        }
        job
          ..drafts = [for (final (d, _) in drafts) d]
          ..unassigned = unassigned;
        _jobs.restoreFinished(job);
      }
    };
  }

  // ---------------------------------------------------------------------------
  // 记
  // ---------------------------------------------------------------------------

  /// 把 [ready] 的记下来，不记的丢掉，没处理好的留在待核对。
  /// 给了 [only] 就只处理这几条，其他的原样留着。
  Future<ReviewSaved> save({Iterable<ReviewEntry>? only, void Function()? checkPreview}) async {
    final all = entries;
    final go = readyIn(only);
    final going = {for (final e in go) e.draft};
    final picked = {for (final e in only ?? all) e.draft};
    final held = {
      for (final e in all)
        if (!picked.contains(e.draft) || (!e.draft.skip && !going.contains(e.draft))) e.draft,
    };
    final targets = {
      for (final e in go)
        if (e.isRefund) e.draft: refundTargetOf(e)!,
    };
    final originals = originalsOf(go);
    // 图片先存好，不占着数据库。
    final images = {for (final e in go) e.draft: await _importImages(e)};
    final db = _ref.read(appDatabaseProvider);
    final ledger = await _ref.read(ledgerRepositoryProvider).getDefaultLedger();
    final now = DateTime.now();
    final billIds = <AiDraftState, int>{};
    final refundIds = <int>[];
    final created = <AiDraftState, int>{};
    final newRefunds = <int>[];
    late final Set<Object> savedRows;
    final billRepo = _ref.read(billRepositoryProvider);
    final refundRepo = _ref.read(refundRepositoryProvider);
    await db.transaction(() async {
      checkPreview?.call();
      final attachments = _ref.read(attachmentRepositoryProvider);
      for (final e in go) {
        if (e.isRefund) continue;
        final d = e.draft;
        final record = await draftRecord(db, d.id);
        // 记过了（包括在「记一笔」里改成退款记的）就还是那一笔，退款、报销、图片都不再加。
        if (record.id ?? await draftRefundedBill(db, d.id) case final id?) {
          billIds[d] = id;
          continue;
        }
        final id = billIds[d] = created[d] = await billRepo.createBill(
          uuid: record.uuid,
          ledgerId: ledger.id,
          type: _billType(d),
          amountCents: d.amountCents,
          originalAmountCents: d.originalAmountCents,
          discountAmountCents: d.discountCents,
          categoryId: d.categoryId,
          accountId: d.accountId,
          account: d.accountName ?? '',
          occurredAt: d.occurredAt ?? now,
          note: d.note.trim(),
          merchant: d.merchant.trim(),
          title: d.title.trim(),
          memberId: d.memberId,
          tagIds: d.tagIds,
        );
        final refunded = d.type == 'expense' ? d.refundedCents : 0;
        if (d.reimbursement case final r? when d.type == 'expense') {
          final done = r.status == ReimburseStatus.done;
          await billRepo.updateReimbursement(
            billId: id,
            status: r.status,
            reimbursedCents: done ? (r.cents > 0 ? r.cents : d.amountCents - refunded) : null,
            reimbursedAt: done ? r.at : null,
            reimburseNote: done ? r.note : '',
          );
        }
        if (refunded > 0) {
          await refundRepo.addRefund(
            billId: id,
            amountCents: refunded,
            occurredAt: d.refundedAt ?? now,
            reason: '记账时已退款',
          );
        }
        if (images[d]!.isNotEmpty) {
          await attachments.addAttachments(ownerType: AttachmentOwnerType.bill, ownerId: id, items: images[d]!);
        }
      }
      for (final MapEntry(key: d, value: to) in targets.entries) {
        final record = await draftRecord(db, d.id, refund: true);
        if (record.id case final id?) {
          refundIds.add(id);
          continue;
        }
        // 改成普通账单记过了。
        if ((await draftRecord(db, d.id)).id != null) continue;
        final id = await refundRepo.addRefund(
          uuid: record.uuid,
          billId: to.billId ?? billIds[to.draft]!,
          amountCents: d.amountCents,
          occurredAt: d.occurredAt ?? now,
          reason: d.note.trim().isNotEmpty ? d.note.trim() : d.merchant.trim(),
        );
        refundIds.add(id);
        newRefunds.add(id);
        if (images[d]!.isNotEmpty) {
          await attachments.addAttachments(ownerType: AttachmentOwnerType.refund, ownerId: id, items: images[d]!);
        }
      }
      savedRows = await billRepo.deletionSnapshot(created.values, newRefunds);
      checkPreview?.call();
    });
    // 并发确认同一批时，只有实际写入的一方能结束任务和恢复草稿。
    // 重放方不能清理第一次确认仍在使用的截图。
    if (created.isEmpty && newRefunds.isEmpty && (billIds.isNotEmpty || refundIds.isNotEmpty)) {
      return ReviewSaved._(
        billIds: [...billIds.values],
        billDates: [for (final d in billIds.keys) d.occurredAt ?? now],
        refunds: refundIds.length,
        skippedDuplicates: 0,
        held: held.length,
        originals: const {},
        canUndo: () => false,
        undo: () async {},
      );
    }
    await _learn(created, ledger.id);

    _jobs.discardFinished();
    final before = [
      for (final job in {for (final e in all) e.job})
        (job, job.drafts!, {...job.savedBillIds}),
    ];
    // 要退到的那笔先记下了，留着的退款改挂到它上面。
    final relinked = [
      for (final e in all)
        if (held.contains(e.draft) && billIds.containsKey(e.draft.refundTo)) e.draft,
    ];
    for (final d in relinked) {
      d.refundBillId = billIds[d.refundTo];
    }
    final after = <AiJob, List<AiDraftState>>{};
    final trashed = <String>[];
    for (final (job, drafts, _) in before) {
      final kept = after[job] = [
        for (final d in drafts)
          if (held.contains(d)) d,
      ];
      // 自己选了不记的在回收站里留一份；因为像是记过了才跳过的不用留，账本里本来就有。
      final dropped = [
        for (final d in drafts)
          if (!held.contains(d) && !billIds.containsKey(d) && d.skip && d.duplicate == null && d.twin == null) d,
      ];
      if (_jobs.trashSkipped(job, dropped) case final key?) trashed.add(key);
      job.savedBillIds.addAll([for (final d in drafts) ?billIds[d]]);
      if (kept.isEmpty) {
        _jobs.finish(job);
      } else {
        job.drafts = kept;
        _jobs.park(job.id);
      }
    }

    var undone = false;
    Future<void>? inFlight;
    bool unchanged() => after.entries.every((e) => e.value.isEmpty
        ? _jobs.isFinished(e.key)
        : _jobs.byId(e.key.id) == e.key && listEquals(e.key.drafts, e.value));

    Future<void> undoOnce() async {
      if (undone) return;
      if (!unchanged()) throw const ReviewUndoConflict();
      await db.transaction(() async {
        final current = await billRepo.deletionSnapshot(created.values, newRefunds);
        if (!sameContentSet(savedRows, current) || !unchanged()) throw const ReviewUndoConflict();
        for (final id in newRefunds) {
          await refundRepo.softDeleteRefund(id);
        }
        await billRepo.batchDeleteBills(created.values);
      });
      undone = true;
      // 不记的那几条跟着草稿一起回来了，回收站里那份不用留。
      trashed.forEach(_jobs.deleteTrashed);
      for (final d in relinked) {
        d.refundBillId = null;
      }
      for (final (job, drafts, saved) in before) {
        job
          ..drafts = drafts
          ..savedBillIds = saved;
        _jobs.restoreFinished(job);
      }
    }

    return ReviewSaved._(
      billIds: [...billIds.values],
      billDates: [for (final d in billIds.keys) d.occurredAt ?? now],
      refunds: refundIds.length,
      skippedDuplicates: all.where((e) => picked.contains(e.draft) && e.draft.skip && (e.draft.duplicate != null || e.draft.twin != null)).length,
      held: held.length,
      originals: originals,
      canUndo: () => !undone && inFlight == null && unchanged(),
      undo: () => inFlight ??= undoOnce().whenComplete(() { inFlight = null; }),
    );
  }

  Future<List<NewAttachment>> _importImages(ReviewEntry e) async {
    final store = _ref.read(mediaStoreProvider);
    final kind = e.isRefund ? 'refund' : 'bill';
    return [
      for (final path in e.imagePaths)
        switch (await store.importBytes(
          await File(path).readAsBytes(),
          extension: switch (p.extension(path).toLowerCase()) {
            final ext when ext.isNotEmpty && ext.length <= 5 => ext,
            _ => '.jpg',
          },
          kind: kind,
        )) {
          final s => NewAttachment(
            sha256: s.sha256,
            originalPath: s.originalPath,
            thumbPath: s.thumbPath,
            width: s.width,
            height: s.height,
            kind: kind,
          ),
        },
    ];
  }

  /// 勾了「记住」的店记下来；每条都留一份 AI 原始草稿给每日总结对比。没做成不影响账单。
  Future<void> _learn(Map<AiDraftState, int> billIds, int ledgerId) async {
    final db = _ref.read(appDatabaseProvider);
    final owner = _ref.read(ledgerIdentityProvider).ownerKey;
    final prefs = AiPreferencesRepository(db);
    try {
      final memoryOn = (await prefs.readProfile(ledgerId: ledgerId, owner: owner)).memoryOn;
      for (final MapEntry(key: d, value: id) in billIds.entries) {
        await AiBillDraftRepository(db).record(billId: id, draft: d.original);
        if (!d.remember || !memoryOn) continue;
        await prefs.learnFromSavedBill(
          ledgerId: ledgerId,
          owner: owner,
          merchant: d.merchant,
          title: d.title,
          note: d.note,
          categoryPath: d.categoryPath ?? '',
          accountName: d.accountName ?? '',
          tagNames: d.tagNames,
        );
      }
    } catch (_) {}
  }

  /// 存的时候出错，说给用户听的话。
  static String errorText(Object e) => e is RefundLimitError
      ? '退款超过了可退金额 ${formatCents(e.maxCents, withSymbol: true)}，改一下再记'
      : '没记成：$e';
}

/// 合并两段备注：逐行去重（忽略首尾空白），保留原有顺序。
String mergeNoteLines(String a, String b) {
  final out = <String>[];
  final seen = <String>{};
  for (final line in '$a\n$b'.split('\n')) {
    final t = line.trim();
    if (t.isEmpty || !seen.add(t)) continue;
    out.add(t);
  }
  return out.join('\n');
}
