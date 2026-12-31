import 'dart:async';

import 'dart:ui' show Rect;

import 'package:drift/drift.dart' show OrderingTerm;
import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import '../data/database/app_database.dart' show AppDatabase;
import '../data/database/tables.dart' show ReimburseStatus;
import '../data/ledgers/ledger_providers.dart';
import '../data/providers.dart';
import '../sync/sync_providers.dart';
import '../core/services/gallery_service.dart';
import '../core/theme/theme_controller.dart';
import 'ai_channel.dart';
import 'ai_context_builder.dart';
import 'ai_draft_resolver.dart';
import 'ai_draft_store.dart';
import 'ai_image_preparer.dart';
import 'ai_import_api.dart';
import 'ai_import_models.dart';
import 'ai_server.dart';
import 'brain/ai_brain.dart';
import 'brain/amount_check.dart';
import 'ai_providers.dart';
import 'local_ocr_service.dart';

/// 识别时怎么判断笔数。入口只有一个，默认 [auto]；判断错了用户可以在结果页一键改判。
enum AiImportMode {
  /// 默认当成一笔，有明确证据才拆成多笔。
  auto,

  /// 用户点了「其实是同一笔」：只出 1 条草稿。
  single,

  /// 用户点了「拆成多笔」：按多笔拆分分组。
  batch;

  /// 一次最多选多少张图。
  static const int maxImages = 30;
}

enum AiJobStatus { queued, preparing, uploading, recognizing, ready, failed }

/// 和已有账单疑似重复的信息。
class AiDuplicateMatch {
  const AiDuplicateMatch({
    required this.billId,
    required this.title,
    required this.amountCents,
    required this.occurredAt,
    required this.strong,
    required this.reason,
    this.memberName,
  });

  final int billId;
  final String title;
  final int amountCents;
  final DateTime occurredAt;

  /// 强匹配（同一张截图已记过 / 金额和时间完全一样）：默认不保存。
  final bool strong;
  final String reason;
  final String? memberName;
}

/// 金额在原图上的位置，给用户对照用。
class AmountShot {
  const AmountShot({required this.image, required this.text, required this.box});

  /// 第几张图，从 0 数。
  final int image;

  /// 本机认出来的字。
  final String text;

  /// 在原图里的像素位置。
  final Rect box;

  /// 按核对结果里的出处取出位置；没有本机认字的位置时为空。
  static List<AmountShot> of(AmountCheck? check, List<List<OcrRow>> rows) => [
    for (final s in check?.sources ?? const <LineRef>[])
      if (s.image < rows.length && s.line <= rows[s.image].length)
        AmountShot(
          image: s.image,
          text: rows[s.image][s.line - 1].text,
          box: rows[s.image][s.line - 1].box,
        ),
  ];

  Map<String, dynamic> toJson() => {
    'image': image,
    'text': text,
    'box': [box.left, box.top, box.right, box.bottom],
  };

  static AmountShot? fromJson(Object? raw) => switch (raw) {
    {
      'image': final int image,
      'text': final String text,
      'box': [final num l, final num t, final num r, final num b],
    } =>
      AmountShot(
        image: image,
        text: text,
        box: Rect.fromLTRB(l.toDouble(), t.toDouble(), r.toDouble(), b.toDouble()),
      ),
    _ => null,
  };
}

const _draftNamespace = 'b3f0c9a4-5d1e-4c7b-9a62-8e4f1d2c7a90';

/// 这条草稿在账本里记过没有（[refund] 查退款）：[id] 非空是记过了，否则新记时用 [uuid]。
/// 账单编号由草稿编号算出，重放旧的草稿文件也不会记两遍。
/// 记过又被删掉（撤销保存、用户自己删）的换下一个编号，换法也是固定的。
///
/// 按周期记的账单编号跟着规则走，所以规则编号（新记时用 [ruleUuid]）也由草稿编号算出，
/// 用它认第一期那笔。[staleRules] 是第一期已经删掉、规则还在的，重记时要停掉。
Future<({String uuid, int? id, String ruleUuid, List<int> staleRules})> draftRecord(
  AppDatabase db,
  String draftId, {
  bool refund = false,
}) async {
  final staleRules = <int>[];
  for (var n = 0; ; n++) {
    final uuid = const Uuid().v5(_draftNamespace, '$draftId|$n');
    final ruleUuid = const Uuid().v5(_draftNamespace, '$draftId|$n|rule');
    ({String uuid, int? id, String ruleUuid, List<int> staleRules}) result(int? id) =>
        (uuid: uuid, id: id, ruleUuid: ruleUuid, staleRules: staleRules);
    if (!refund) {
      final rule = await (db.select(db.recurringRules)..where((r) => r.uuid.equals(ruleUuid)))
          .getSingleOrNull();
      if (rule != null) {
        // 第一期和规则一起建，是这条规则下最早的一笔。
        final first = await (db.select(db.bills)
              ..where((b) => b.recurringRuleId.equals(rule.id))
              ..orderBy([(b) => OrderingTerm.asc(b.id)])
              ..limit(1))
            .getSingleOrNull();
        if (first != null && first.deletedAt == null) return result(first.id);
        if (rule.deletedAt == null) staleRules.add(rule.id);
        continue;
      }
    }
    final row = refund
        ? await (db.select(db.refunds)..where((r) => r.uuid.equals(uuid)))
              .map((r) => (id: r.id, deletedAt: r.deletedAt))
              .getSingleOrNull()
        : await (db.select(db.bills)..where((b) => b.uuid.equals(uuid)))
              .map((b) => (id: b.id, deletedAt: b.deletedAt))
              .getSingleOrNull();
    if (row == null) return result(null);
    if (row.deletedAt == null) return result(row.id);
  }
}

/// 这条草稿在「记一笔」页面改成退款记过的话，返回原账单。
Future<int?> draftRefundedBill(AppDatabase db, String draftId) async {
  final id = (await draftRecord(db, draftId, refund: true)).id;
  if (id == null) return null;
  return (await (db.select(db.refunds)..where((r) => r.id.equals(id))).getSingle()).billId;
}

/// 一条可编辑的草稿（识别结果解析到本地分类/账户后的状态）。
class AiDraftState {
  AiDraftState({
    required this.type,
    required this.amountCents,
    this.originalAmountCents = 0,
    this.discountCents = 0,
    this.refundedCents = 0,
    this.refundedAt,
    this.occurredAt,
    this.merchant = '',
    this.note = '',
    this.title = '',
    this.categoryId,
    this.categoryPath,
    this.tagIds = const [],
    this.tagNames = const [],
    this.accountId,
    this.accountName,
    this.memberId,
    this.memberName,
    this.imageIndexes = const [],
    this.refundBillId,
    this.reason = '',
    this.amountCheck,
    this.original = const {},
  });

  /// 草稿自己的编号，跟着草稿文件走，记账时用它认出记过没有。
  String id = const Uuid().v4();

  String type;
  int amountCents;

  /// 优惠前原价 / 优惠金额（分，仅支出）。
  int originalAmountCents;
  int discountCents;

  /// 截图上已经退到账的金额（分）；保存账单时另记一笔退款。
  int refundedCents;
  DateTime? refundedAt;
  DateTime? occurredAt;
  String merchant;
  String note;
  String title;
  int? categoryId;
  String? categoryPath;
  List<int> tagIds;
  List<String> tagNames;
  int? accountId;
  String? accountName;
  int? memberId;
  String? memberName;
  List<int> imageIndexes;

  /// 退款挂到一起核对的哪一条。重启后只认得同一次识别里的，挂到别次的要重新选。
  AiDraftState? refundTo;

  /// 退款挂到哪笔已有的账单，用户在核对时选的。
  int? refundBillId;
  String reason;

  /// 用户在核对时填的报销。
  DraftReimbursement? reimbursement;

  /// 金额核对结果；没有截图文字可核对时为 null。
  final AmountCheck? amountCheck;

  List<AmountShot> amountShots = const [];

  /// 用户点过「金额没错」，或自己改过金额。
  bool amountConfirmed = false;

  /// 金额还没核对，不能直接保存。
  bool get needsAmountConfirm => !amountConfirmed && amountCheck?.level == AmountCheckLevel.block;

  /// AI 当时填的内容，保存账单后留作每日总结的对比基准。
  final Map<String, String> original;

  /// 用户勾了「记住这家店」。
  bool remember = false;

  /// 疑似重复的已有账单，最像的在前。
  List<AiDuplicateMatch> duplicates = const [];
  AiDuplicateMatch? get duplicate => duplicates.firstOrNull;

  /// 一起核对的另一次识别里，前面那条像是同一笔（同一单截了两次）。
  AiDraftState? twin;

  /// 不记这条：像是记过的默认不记，其余由用户去掉勾。
  bool skip = false;

  /// 记不记是用户自己选的，之后重新查重不再替他改。
  bool skipChosen = false;

  /// 改金额：优惠跟着对上，也算核对过了。
  void setAmount(int cents) {
    amountCents = cents;
    amountConfirmed = true;
    final norm = normalizeAiDiscount(
      type: type,
      amountCents: cents,
      originalCents: originalAmountCents,
      discountCents: discountCents,
    );
    originalAmountCents = norm.originalCents;
    discountCents = norm.discountCents;
    if (refundedCents > cents) refundedCents = cents;
  }

  /// 照现在的样子留一份，撤销时用 [restore] 换回来。
  AiDraftState copy() =>
      AiDraftState(type: type, amountCents: amountCents, amountCheck: amountCheck, original: original)
        ..id = id
        ..restore(this);

  void restore(AiDraftState from) {
    type = from.type;
    amountCents = from.amountCents;
    originalAmountCents = from.originalAmountCents;
    discountCents = from.discountCents;
    refundedCents = from.refundedCents;
    refundedAt = from.refundedAt;
    occurredAt = from.occurredAt;
    merchant = from.merchant;
    note = from.note;
    title = from.title;
    categoryId = from.categoryId;
    categoryPath = from.categoryPath;
    tagIds = [...from.tagIds];
    tagNames = [...from.tagNames];
    accountId = from.accountId;
    accountName = from.accountName;
    memberId = from.memberId;
    memberName = from.memberName;
    imageIndexes = [...from.imageIndexes];
    refundTo = from.refundTo;
    refundBillId = from.refundBillId;
    reason = from.reason;
    reimbursement = from.reimbursement;
    amountShots = from.amountShots;
    amountConfirmed = from.amountConfirmed;
    remember = from.remember;
    duplicates = from.duplicates;
    twin = from.twin;
    skip = from.skip;
    skipChosen = from.skipChosen;
  }

  /// 存到本机用，[batch] 是同一次识别里的全部草稿。
  /// 分类、账户等只存名字，读回来时重新对上本地的；重复账单也重新查。
  Map<String, dynamic> toJson(List<AiDraftState> batch) => {
    'id': id,
    'type': type,
    'amount_cents': amountCents,
    'original_amount_cents': originalAmountCents,
    'discount_cents': discountCents,
    'refunded_cents': refundedCents,
    'refunded_at': refundedAt?.toIso8601String(),
    'occurred_at': occurredAt?.toIso8601String(),
    'merchant': merchant,
    'note': note,
    'title': title,
    'category': categoryPath,
    'tags': tagNames,
    'account': accountName,
    'member': memberName,
    'image_indexes': imageIndexes,
    'refund_of': switch (refundTo) {
      final to? when batch.contains(to) => batch.indexOf(to),
      _ => null,
    },
    'refund_bill_id': ?refundBillId,
    'reimbursement': ?reimbursement?.toJson(),
    'reason': reason,
    'amount_check': amountCheck?.toJson(),
    'amount_shots': [for (final s in amountShots) s.toJson()],
    'amount_confirmed': amountConfirmed,
    'remember': remember,
    if (skipChosen) 'skip': skip,
    'original': original,
  };
}

/// 核对时填的报销，和「记一笔」里的一样。
class DraftReimbursement {
  const DraftReimbursement({required this.status, this.cents = 0, this.at, this.note = ''});

  final ReimburseStatus status;

  /// 已报销的金额，0 表示全额。
  final int cents;
  final DateTime? at;
  final String note;

  Map<String, dynamic> toJson() => {
    'status': status.name,
    'cents': cents,
    'at': at?.toIso8601String(),
    'note': note,
  };

  static DraftReimbursement? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final status = ReimburseStatus.values.asNameMap()['${raw['status']}'];
    if (status == null || status == ReimburseStatus.none) return null;
    return DraftReimbursement(
      status: status,
      cents: raw['cents'] as int? ?? 0,
      at: DateTime.tryParse('${raw['at']}'),
      note: '${raw['note'] ?? ''}',
    );
  }
}

/// 一次 AI 识别任务。识别在后台跑，用户可以离开页面做别的事，回来再确认草稿。
class AiJob {
  AiJob({required this.id, required this.imagePaths, this.mode = AiImportMode.auto,
    DateTime? createdAt,
    List<OriginalImage?>? originals,
  })
    : createdAt = createdAt ?? DateTime.now(),
      originals = originals ?? [for (final path in imagePaths) GalleryService.originalOf(path)];

  final int id;
  AiImportMode mode;
  List<String> imagePaths;

  /// 有账单等着核对。
  bool get reviewable => status == AiJobStatus.ready && (drafts?.isNotEmpty ?? false);

  /// 每张图是手机相册里的哪一张，和 [imagePaths] 一一对应；不知道的为 null。
  final List<OriginalImage?> originals;
  final DateTime createdAt;

  AiJobStatus status = AiJobStatus.queued;
  String progressText = '排队中…';
  double? progressValue;

  AiRecognizeResponse? response;
  String errorCode = '';
  String errorMessage = '';
  List<AiOcrImageInfo> ocrImages = const [];

  /// 认出了账单但没认出金额的笔数。
  int zeroAmountDrafts = 0;

  /// 没认成字、跳过了的图：第几张（从 0 数）→ 原因。
  Map<int, String> unread = const {};

  /// 跳过了哪几张、为什么，给用户看；没有跳过的是空的。
  String get unreadNotice => unread.isEmpty ? '' : '${unreadReason(unread)}，没有识别';

  /// 「第 2、7 张打不开；第 3 张认字出错了」。
  static String unreadReason(Map<int, String> unread) {
    final by = <String, List<int>>{};
    for (final MapEntry(key: i, value: code) in unread.entries) {
      (by[LocalOcrService.reason(code)] ??= []).add(i + 1);
    }
    return [for (final MapEntry(key: why, value: at) in by.entries) '第 ${at.join('、')} 张$why'].join('；');
  }

  /// 实际发给 AI 的截图文字，一张图一段，给用户查看；只在内存里，不写进文件。
  List<String> sent = const [];

  /// 看过、先留着的，或重启后读回来的：打开新截的图时不带上它们。
  bool parked = false;

  /// 已经存到本机，重启不丢。
  bool stored = false;

  /// 识别结果现在的样子没能写到手机上（多半是空间不够），界面要提示。
  bool draftUnsaved = false;

  /// 因为没存下而排着的那一次重试，同时只要一个。
  bool _retrying = false;

  /// 「先存其他的」时已经存下的账单，查重时不算。
  Set<int> savedBillIds = {};

  /// 识别结果解析成的可编辑草稿，离开页面再回来编辑不丢。
  List<AiDraftState>? drafts;
  List<int>? unassigned;

  /// 核对页正在显示这个任务（完成时不再弹「识别好了」提示）。
  bool viewing = false;

  bool get running =>
      status == AiJobStatus.preparing ||
      status == AiJobStatus.uploading ||
      status == AiJobStatus.recognizing;

  bool get active => status == AiJobStatus.queued || running;

  String get _key => '${createdAt.microsecondsSinceEpoch}';

  /// 截图另存到本机这一步；识别要等它做完。
  Future<void> _stashed = Future.value();

  /// 每次重试/取消递增，旧的运行结果作废。
  int _generation = 0;
  AiImportApi? _api;
  bool _cancelled = false;
}

/// [AiJob.draftUnsaved] 时给用户看的话。
const aiDraftUnsavedNotice = '手机空间可能不够，这次识别的结果还没存下来。先核对记账，或腾出空间，别关掉 App。';

/// 识别任务事件：任务完成/失败时通知界面（主页据此弹提示）。
class AiJobEvent {
  const AiJobEvent(this.jobId, this.status);
  final int jobId;
  final AiJobStatus status;
}

/// 管理所有 AI 识别任务；同一时间最多跑 2 个（与服务端并发上限一致），其余排队。
class AiJobsController extends Notifier<List<AiJob>> {
  static const int maxRunning = 2;

  int _nextId = 1;
  bool _disposed = false;

  /// 与 state 同步的任务列表（dispose 时不能再读 state）。
  final List<AiJob> _tracked = <AiJob>[];

  /// 记完了、还能撤销的。
  final List<AiJob> _finished = <AiJob>[];
  final Map<String, String> _shas = {};
  final StreamController<AiJobEvent> _events =
      StreamController<AiJobEvent>.broadcast();

  Stream<AiJobEvent> get events => _events.stream;

  AiDraftStore? _store;

  /// 上次留下的读完了没有。
  Future<void> restored = Future.value();

  @override
  List<AiJob> build() {
    _store = AiDraftStore(ref.read(mediaStoreProvider).rootDir);
    restored = Future.microtask(_restore);
    ref.onDispose(() {
      _disposed = true;
      for (final job in _tracked) {
        job._cancelled = true;
        job._api?.close();
      }
      _events.close();
    });
    return const [];
  }

  AiJob? byId(int id) {
    for (final j in state) {
      if (j.id == id) return j;
    }
    return null;
  }

  /// 读回上次还没确认的草稿。
  Future<void> _restore() async {
    if (_disposed) return;
    _store!.purgeExpiredTrash();
    for (final (:key, :json) in _store!.readAll()) {
      try {
        if (json['pending'] == true) {
          final job = _readPending(key, json);
          if (state.any((j) => j._key == key)) continue;
          _tracked.add(job);
          state = [...state, job];
          continue;
        }
        if ((json['drafts'] as List).isEmpty) {
          _store!.delete(key);
          continue;
        }
        final job = await _readJob(key, json);
        if (_disposed) return;
        if (state.any((j) => j._key == key)) continue;
        if (job.drafts!.isEmpty) {
          _store!.delete(key);
          continue;
        }
        _tracked.add(job);
        state = [...state, job];
        // 去掉了记过的，文件跟着改。
        if (job.drafts!.length < (json['drafts'] as List).length) save(job.id);
      } catch (_) {
        // 这一份读不出来，不影响其他的。
      }
    }
  }

  static const String heldCode = 'held';

  /// 上次没识别完（失败、没网、进程被杀）的：图还在，等用户点重试。
  AiJob _readPending(String key, Map<String, dynamic> json) => AiJob(
    id: _nextId++,
    imagePaths: [for (final n in json['images'] as List) _store!.imagePath(key, '$n')],
    mode: AiImportMode.values.asNameMap()['${json['mode']}'] ?? AiImportMode.auto,
    createdAt: DateTime.fromMicrosecondsSinceEpoch(int.parse(key)),
    originals: (json['originals'] as List?)?.map(OriginalImage.fromJson).toList(),
  )
    ..status = AiJobStatus.failed
    ..errorCode = heldCode
    ..errorMessage = '上次没识别完，点这里重试'
    ..parked = true
    ..stored = true;

  /// 刚拿到截图就另存一份：原文件在缓存里，识别失败或进程被杀以后就没了。
  Future<void> _stash(AiJob job) async {
    try {
      await restored;
      final paths = await _store!.keepImages(job._key, job.imagePaths);
      if (_disposed) return;
      if (byId(job.id) == null) return _forget(job);
      job.imagePaths = List.unmodifiable(paths);
      _store!.write(job._key, {
        'pending': true,
        'mode': job.mode.name,
        'images': [for (final path in paths) p.basename(path)],
        'originals': [for (final o in job.originals) o?.toJson()],
      });
      // 图和说明都写成功才算存好：少了说明，下次打开会当成没存完清掉。
      job.stored = true;
      _tellHeld(job, '截图留着了，还没识别，点这里重试');
    } catch (_) {
      // 存不下（空间不够、图打不开）就只留在内存里，打不开的图识别时会报错。
      if (_disposed || byId(job.id) == null) return;
      _tellHeld(job, '没能保存到本机，关掉 App 就没了；点这里重试');
    }
  }

  static String _unsaved(AiJob job) => job.stored ? '' : '\n截图没能保存到本机，关掉 App 就没了';

  /// 还在等用户点重试的，按存没存好改提示。
  void _tellHeld(AiJob job, String message) {
    if (job.status == AiJobStatus.failed && job.errorCode == heldCode) job.errorMessage = message;
    _touch();
  }

  Future<AiJob> _readJob(String key, Map<String, dynamic> json) async {
    final db = ref.read(appDatabaseProvider);
    final saved = [for (final d in json['drafts'] as List) Map<String, dynamic>.from(d as Map)];
    // 账记进去了、草稿文件还没来得及改就被关掉的：记过的拿掉，不让用户再核对。
    final done = <int, int>{};
    for (final (i, d) in saved.indexed) {
      // 旧版草稿文件没有编号：按在文件里的位置推一个固定的，下次写文件时存进去。
      d['id'] ??= const Uuid().v5(_draftNamespace, '${db.deviceId}|$key|$i');
      final draftId = d['id'] as String;
      // 在「记一笔」里可以把账单改成退款、退款改成账单，两边都要查；值是账单编号，给下面改挂用。
      final id = (await draftRecord(db, draftId)).id ?? await draftRefundedBill(db, draftId);
      if (id != null) done[i] = id;
    }
    final left = [for (var i = 0; i < saved.length; i++) if (!done.containsKey(i)) i];
    for (final i in left) {
      // 拿掉几条后序号变了；退款要退到的那笔记过了，改挂到账单上。
      if (saved[i]['refund_of'] case final int to) {
        if (done[to] case final id?) saved[i]['refund_bill_id'] = id;
        saved[i]['refund_of'] = left.contains(to) ? left.indexOf(to) : null;
      }
    }
    final raw = [for (final i in left) saved[i]];
    final job = AiJob(
      id: _nextId++,
      imagePaths: [for (final n in json['images'] as List) _store!.imagePath(key, '$n')],
      mode: AiImportMode.values.asNameMap()['${json['mode']}'] ?? AiImportMode.auto,
      createdAt: DateTime.fromMicrosecondsSinceEpoch(int.parse(key)),
      originals: (json['originals'] as List?)?.map(OriginalImage.fromJson).toList(),
    );
    // 全记过了就不用解析了。
    final drafts = raw.isEmpty
        ? <AiDraftState>[]
        : await resolveAiDrafts(
            db,
            [for (final d in raw) AiRecognizeDraft.fromJson(d)],
            myMemberUuid: ref.read(ledgerIdentityProvider).memberUuid,
            imageCount: job.imagePaths.length,
            foldRefunds: false,
          );
    for (final (i, d) in drafts.indexed) {
      d
        ..id = raw[i]['id'] as String
        ..amountShots = [
          for (final s in raw[i]['amount_shots'] as List? ?? const []) ?AmountShot.fromJson(s),
        ]
        ..amountConfirmed = raw[i]['amount_confirmed'] == true
        ..remember = raw[i]['remember'] == true
        ..refundBillId = raw[i]['refund_bill_id'] as int?
        ..reimbursement = DraftReimbursement.fromJson(raw[i]['reimbursement'])
        ..skipChosen = raw[i]['skip'] is bool
        ..skip = raw[i]['skip'] == true;
      d.original
        ..clear()
        ..addAll(Map<String, String>.from(raw[i]['original'] as Map? ?? const {}));
    }
    return job
      ..status = AiJobStatus.ready
      ..parked = true
      ..stored = true
      ..zeroAmountDrafts = json['zero_amount_drafts'] as int? ?? 0
      ..unread = {
        for (final MapEntry(:key, :value) in (json['unread'] as Map? ?? const {}).entries) int.parse('$key'): '$value',
      }
      ..savedBillIds = {
        ...(json['saved_bill_ids'] as List? ?? const []).cast<int>(),
        for (final MapEntry(key: i, value: id) in done.entries)
          if (saved[i]['type'] != 'refund') id,
      }
      ..drafts = drafts
      ..unassigned = [...(json['unassigned'] as List? ?? const []).cast<int>()];
  }

  /// 刚识别好：截图另存一份，再把草稿写下来。和 [_stash] 排一条队，不会两个一起复制。
  Future<void> _keep(AiJob job, int gen) => job._stashed = job._stashed.then((_) => _keepNow(job, gen));

  Future<void> _keepNow(AiJob job, int gen) async {
    if (_stale(job, gen)) return;
    if (job.drafts?.isEmpty ?? true) {
      _markUnsaved(job, false);
      return save(job.id);
    }
    try {
      List<String> source, paths;
      do {
        source = job.imagePaths;
        paths = await _store!.keepImages(job._key, source);
        if (_stale(job, gen)) {
          if (!_disposed && byId(job.id) == null) _store!.delete(job._key);
          return;
        }
        // 复制途中又加了图的，连新的一起再来。
      } while (!identical(source, job.imagePaths));
      job.imagePaths = List.unmodifiable(paths);
      job.stored = true;
      save(job.id);
    } catch (_) {
      // 存不下（空间不够等）就先留在内存里，提示用户，之后再试。
      if (!_stale(job, gen)) _markUnsaved(job, true);
    }
  }

  /// 把草稿现在的样子写到本机；草稿页每次改动后调用。上次没存下的从存图开始再来一遍。
  void save(int id) {
    final job = byId(id);
    final drafts = job?.drafts;
    if (job == null || drafts == null) return;
    if (!job.stored) {
      if (job.draftUnsaved && !job._retrying) {
        job._retrying = true;
        unawaited(_keep(job, job._generation).whenComplete(() => job._retrying = false));
      }
      return;
    }
    try {
      _store!.write(job._key, {
        'mode': job.mode.name,
        'images': [for (final path in job.imagePaths) p.basename(path)],
        'originals': [for (final o in job.originals) o?.toJson()],
        'zero_amount_drafts': job.zeroAmountDrafts,
        if (job.unread.isNotEmpty) 'unread': {for (final e in job.unread.entries) '${e.key}': e.value},
        'saved_bill_ids': job.savedBillIds.toList(),
        'unassigned': job.unassigned ?? const [],
        'drafts': [for (final d in drafts) d.toJson(drafts)],
      });
      _markUnsaved(job, false);
    } catch (_) {
      // 空间不够等：内存里的草稿照常用。
      _markUnsaved(job, true);
    }
  }

  /// 没存下的再试一次：回到前台、打开核对页时调用。
  void retryUnsaved() {
    for (final job in state) {
      if (job.draftUnsaved) save(job.id);
    }
  }

  void _markUnsaved(AiJob job, bool unsaved) {
    if (job.draftUnsaved == unsaved) return;
    job.draftUnsaved = unsaved;
    _touch();
  }

  void _forget(AiJob job) {
    try {
      _store!.delete(job._key);
    } catch (_) {
      // 删不掉的下次打开还会出现，可以再丢弃一次。
    }
  }

  /// 截图存进账本后的指纹，查重用。核对时会反复用到，算过就记着。
  Future<String?> shaOf(String path) async {
    if (_shas[path] case final known?) return known;
    final sha = await ref.read(mediaStoreProvider).storedSha256(path);
    if (sha != null) _shas[path] = sha;
    return sha;
  }

  /// 核对时加进来的图（另选的，或从别的识别 [from] 里并过来的）：另存一份，返回它们在 [job] 里的编号。
  Future<List<int>> addImages(AiJob job, List<String> paths, {AiJob? from}) async {
    // 同一任务的追加和首次另存共用队列，在轮到自己时才分配编号。
    final gen = job._generation;
    final input = List<String>.of(paths);
    final result = job._stashed.then((_) => _appendImages(job, gen, input, from));
    // 错误交给本次调用者，后续重试仍能执行。
    job._stashed = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  Future<List<int>> _appendImages(AiJob job, int gen, List<String> paths, AiJob? from) async {
    if (_stale(job, gen)) throw StateError('草稿已变化，请重新打开');
    final at = job.imagePaths.length;
    final kept = job.stored ? await _store!.addImages(job._key, at, paths) : paths;
    if (_stale(job, gen)) throw StateError('草稿已变化，请重新打开');
    job
      ..imagePaths = List.unmodifiable([...job.imagePaths, ...kept])
      ..originals.addAll([
        for (final path in paths)
          from?.originals.elementAtOrNull(from.imagePaths.indexOf(path)) ?? GalleryService.originalOf(path),
      ]);
    save(job.id);
    return [for (var i = 0; i < paths.length; i++) at + i];
  }

  /// 记完了：从列表里拿掉，但截图先留着，撤销时还能放回来。
  /// 之后要么 [restoreFinished]，要么 [discardFinished]；都没来得及时，下次打开 App 会清掉。
  void finish(AiJob job) {
    _tracked.remove(job);
    _finished.add(job);
    try {
      _store!.forgetDraft(job._key);
    } catch (_) {
      // 删不掉的下次打开还会出现，会提示像是记过了。
    }
    state = [
      for (final j in state)
        if (j != job) j,
    ];
  }

  /// 记完了，截图还留着。
  bool isFinished(AiJob job) => _finished.contains(job);

  void restoreFinished(AiJob job) {
    if (_disposed) return;
    job.parked = true;
    _finished.remove(job);
    if (byId(job.id) == null) {
      _tracked.add(job);
      state = [...state, job]..sort((a, b) => a.id.compareTo(b.id));
    }
    notifyChanged(job.id);
  }

  /// 之前记完的不会再撤销了，截图也删掉。
  void discardFinished() {
    if (_disposed) return;
    _finished.forEach(_forget);
    _finished.clear();
  }

  /// 先不处理，留在主页「N 笔待核对」里。
  void park(int id) {
    byId(id)?.parked = true;
    save(id);
    _touch();
  }

  void _touch() => state = List<AiJob>.of(state);

  /// 新建任务并开始（或排队）识别，返回任务 id。
  /// [hold]：现在还识别不了（没同意、没登录），先把图留住，等用户点重试。
  int start(List<String> imagePaths, {bool hold = false}) {
    final job = AiJob(
      id: _nextId++,
      imagePaths: List<String>.unmodifiable(imagePaths),
    );
    if (hold) {
      job
        ..status = AiJobStatus.failed
        ..errorCode = heldCode
        ..errorMessage = '还没识别，点这里重试';
    }
    _tracked.add(job);
    state = [...state, job];
    job._stashed = _stash(job);
    _pump();
    return job.id;
  }

  /// 失败后重试；传 [mode] 表示用户改判了笔数，按新的方式重新识别。
  void retry(int id, {AiImportMode? mode}) {
    final job = byId(id);
    if (job == null || job.active) return;
    if (mode != null) job.mode = mode;
    job._generation++;
    job._cancelled = false;
    job.status = AiJobStatus.queued;
    job.progressText = '排队中…';
    job.progressValue = null;
    job.response = null;
    job.errorCode = '';
    job.errorMessage = '';
    job.ocrImages = const [];
    job.unread = const {};
    job.drafts = null;
    job.unassigned = null;
    job.draftUnsaved = false;
    job.parked = false;
    // 上次没存下的再存一次，可能已经腾出空间了。
    job._stashed = job._stashed.then((_) async {
      if (!job.stored && byId(job.id) != null) await _stash(job);
    });
    _touch();
    _pump();
  }

  /// 用完了（已经记下、收进了时光）的任务，不留底。
  void remove(int id) => _drop(id, keep: false);

  /// 用户不要了（放弃、丢弃、取消识别、全都不要）：截图和认出来的内容挪进回收站，
  /// 留 [AiDraftStore.trashKeep] 这么久，期间能用 [restoreTrashed] 放回待核对。
  void discard(int id) => _drop(id, keep: true);

  void _drop(int id, {required bool keep}) {
    final job = byId(id);
    if (job == null) return;
    job._generation++;
    job._cancelled = true;
    job._api?.close();
    job._api = null;
    _tracked.remove(job);
    if (keep) {
      try {
        _store!.trash(job._key);
      } catch (_) {
        _forget(job);
      }
    } else {
      _forget(job);
    }
    state = [
      for (final j in state)
        if (j.id != id) j,
    ];
    _pump();
  }

  /// 核对时选了不记的那几条，单独在回收站里留一份（截图跟着复制一份）。
  /// 返回它在回收站里的名字；这次保存被撤销时用 [deleteTrashed] 删掉，免得放回来变成两份。
  String? trashSkipped(AiJob job, List<AiDraftState> skipped) {
    if (skipped.isEmpty || !job.stored || _disposed) return null;
    try {
      return _store!.trashCopy(job._key, {
        'mode': job.mode.name,
        'images': [for (final path in job.imagePaths) p.basename(path)],
        'originals': [for (final o in job.originals) o?.toJson()],
        // 放回来时是待核对的样子，不再带着「不记」。
        'drafts': [for (final d in skipped) d.toJson(skipped)..remove('skip')],
      });
    } catch (_) {
      return null;
    }
  }

  /// 回收站里的识别草稿，最近丢的在前；过期的这时候清掉。
  List<TrashedDraft> trashed({DateTime? now}) {
    try {
      return _store?.readTrash(now: now) ?? const [];
    } catch (_) {
      return const [];
    }
  }

  /// 从回收站放回待核对；已经不在了返回 false。
  Future<bool> restoreTrashed(String key) async {
    await restored;
    if (_disposed || _store!.restoreTrashed(key) == null) return false;
    await (restored = _restore());
    return true;
  }

  void deleteTrashed(String key) {
    try {
      _store?.deleteTrashed(key);
    } catch (_) {
      // 删不掉的过期后会再清一次。
    }
  }

  void setViewing(int id, bool viewing) {
    if (_disposed) return;
    final job = byId(id);
    if (job == null) return;
    job.viewing = viewing;
  }

  /// 核对页关掉了。看过还没记的留在「待核对」里，以后不再和新截的放到一起打开。
  void leave(Iterable<AiJob> jobs) {
    if (_disposed) return;
    for (final job in jobs) {
      job.viewing = false;
      if (job.reviewable) job.parked = true;
    }
    // 正在关页面，等这一帧过了再通知。
    Future.microtask(() {
      if (!_disposed) _touch();
    });
  }

  /// 草稿页编辑草稿后调用，让主页的任务条刷新。
  void notifyChanged(int id) {
    if (_disposed) return;
    save(id);
    _touch();
  }

  /// 把识别结果解析成可编辑的草稿，图片归到各条草稿里。
  Future<void> _resolve(
    AiJob job,
    int gen,
    AiRecognizeResponse resp,
    List<List<OcrRow>> rows,
  ) async {
    final total = job.imagePaths.length;
    final drafts = await resolveAiDrafts(
      ref.read(appDatabaseProvider),
      resp.drafts,
      myMemberUuid: ref.read(ledgerIdentityProvider).memberUuid,
      imageCount: total,
    );
    if (_stale(job, gen)) return;
    final used = {for (final d in drafts) ...d.imageIndexes};
    final unassigned = [
      for (final i in resp.unassignedImageIndexes)
        if (i >= 0 && i < total && used.add(i)) i,
      for (var i = 0; i < total; i++)
        if (used.add(i)) i,
    ];
    // 单笔记账（或批量只识别出一条账单）：所有图片都属于这一笔，没归进去的也并进来。
    final singleBill =
        job.mode == AiImportMode.single || (drafts.length == 1 && drafts.first.type != 'refund');
    if (singleBill && drafts.isNotEmpty) {
      // 没认成字的可能是另一笔，用户没说都是同一笔就不并，免得跟着记下、原图被移走。
      bool apart(int i) => job.mode != AiImportMode.single && job.unread.containsKey(i);
      drafts.first.imageIndexes = [
        ...drafts.first.imageIndexes,
        for (final i in unassigned)
          if (!apart(i)) i,
      ];
      unassigned.removeWhere((i) => !apart(i));
    }
    for (final d in drafts) {
      d.amountShots = AmountShot.of(d.amountCheck, rows);
    }
    job
      ..zeroAmountDrafts = resp.zeroAmountDrafts
      ..sent = resp.sent
      ..drafts = drafts
      ..unassigned = unassigned;
  }

  void _pump() {
    var running = state.where((j) => j.running).length;
    for (final job in state) {
      if (running >= maxRunning) break;
      if (job.status != AiJobStatus.queued) continue;
      running++;
      job.status = AiJobStatus.preparing;
      job.progressText = '正在准备图片…';
      unawaited(_run(job, job._generation));
    }
  }

  bool _stale(AiJob job, int gen) =>
      _disposed ||
      job._cancelled ||
      job._generation != gen ||
      byId(job.id) == null;

  void _update(AiJob job, int gen, void Function() change) {
    if (_stale(job, gen)) return;
    change();
    _touch();
  }

  Future<void> _run(AiJob job, int gen) async {
    try {
      await job._stashed;
      if (_stale(job, gen)) return;
      await ref.read(syncServiceProvider).init();
      if (_stale(job, gen)) return;
      final channel = AiChannelSettings.load(ref.read(sharedPreferencesProvider));
      final paths = job.imagePaths;
      if (paths.isEmpty) {
        throw const AiImportException('没有选择图片', code: 'no_images');
      }
      if (channel.isCustom) {
        if (channel.apiKey.trim().isEmpty ||
            channel.baseUrl.trim().isEmpty ||
            channel.model.trim().isEmpty) {
          throw const AiImportException(
            '请先到「我的 › AI 渠道」填好自己的 AI（Base URL / API Key / 模型）',
            code: 'ai_not_configured',
          );
        }
      } else {
        await ref.read(aiServerProvider).open();
        if (_stale(job, gen)) return;
      }

      // 1) 手机本地 OCR：图片不出手机，只把文字交给 AI。
      List<String>? localTexts;
      final rows = <List<OcrRow>>[];
      final unread = <int, String>{};
      if (paths.isNotEmpty) {
        final texts = <String>[];
        var anySuccess = false;
        var anyNonEmpty = false;
        for (var i = 0; i < paths.length; i++) {
          _update(job, gen, () {
            job.status = AiJobStatus.preparing;
            job.progressText = '正在本地识别文字 ${i + 1} / ${paths.length}';
            job.progressValue = paths.isEmpty ? 0 : (i + 1) / paths.length;
          });
          List<OcrRow>? t;
          for (var again = true; ; again = false) {
            try {
              t = await LocalOcrService.recognize(paths[i]);
            } on PlatformException catch (e) {
              if (_stale(job, gen)) return;
              // 内存一时不够的，再试一次可能就过了。
              if (again && e.code != LocalOcrService.unreadable) continue;
              unread[i] = e.code;
            }
            break;
          }
          if (_stale(job, gen)) return;
          if (t != null) anySuccess = true;
          if (t != null && t.isNotEmpty) anyNonEmpty = true;
          rows.add(t ?? const []);
          texts.add(rows.last.map((r) => r.text).join('\n'));
        }
        if (anySuccess && anyNonEmpty) localTexts = texts;
      }
      if (_stale(job, gen)) return;
      job.unread = unread;
      // 出错和「图里没字」要分开：当成没字就会把没遮挡的原图传给服务器。
      AiImportException ocrFailed() =>
          AiImportException('${AiJob.unreadReason(unread)}，图片没有发出去，请重试或换一张', code: 'ocr_failed');
      if (unread.isNotEmpty && localTexts == null) throw ocrFailed();

      final identity = ref.read(ledgerIdentityProvider);
      // 2) 组装 context（分类/标签/账户/成员/hints + 模式 + AI 偏好/规则/记忆）。
      final contextMap = await buildAiImportContext(
        ref.read(appDatabaseProvider),
        myMemberUuid: identity.memberUuid,
        ownerUsername: identity.ownerKey,
        relevantTo: localTexts?.join('\n'),
      );
      contextMap['mode'] = job.mode.name;
      if (_stale(job, gen)) return;

      AiRecognizeResponse resp;
      if (channel.isCustom) {
        if (localTexts == null) {
          throw const AiImportException(
            '自己的 AI 渠道需要手机本地 OCR，但当前设备没有识别出文字；可以换用服务器的 AI，或检查图片',
            code: 'local_ocr_unavailable',
          );
        }
        _update(job, gen, () {
          job.status = AiJobStatus.recognizing;
          job.progressText = '自己的 AI 正在理解账单…（共 ${paths.length} 张）';
          job.progressValue = null;
        });
        final client = DirectAiClient(channel);
        try {
          resp = await recognizeTexts(client, context: contextMap, texts: localTexts);
        } finally {
          client.close();
        }
        if (_stale(job, gen)) return;
      } else {
        final server = await ref.read(aiServerProvider).open();
        if (_stale(job, gen)) return;
        final api = ref
            .read(aiImportApiFactoryProvider)
            .create(baseUrl: server.baseUrl, token: server.token);
        job._api = api;
        if (localTexts != null &&
            api is AiTextRecognitionApi &&
            (api as AiTextRecognitionApi).supportsTextRecognition) {
          _update(job, gen, () {
            job.status = AiJobStatus.recognizing;
            job.progressText = 'AI 正在理解账单…（共 ${paths.length} 张）';
            job.progressValue = null;
          });
          resp = await (api as AiTextRecognitionApi).recognizeText(
            context: contextMap,
            texts: localTexts,
            isCancelled: () => _stale(job, gen),
          );
        } else {
          // 回退：非 Android 或本地 OCR 不可用时压缩上传图片，由服务端 OCR。
          if (unread.isNotEmpty) throw ocrFailed();
          final uploads = <AiUploadImage>[];
          for (var i = 0; i < paths.length; i++) {
            _update(job, gen, () {
              job.status = AiJobStatus.preparing;
              job.progressText = '正在压缩图片 ${i + 1} / ${paths.length}';
              job.progressValue = (i + 1) / paths.length;
            });
            try {
              uploads.add(await prepareAiUploadImage(paths[i], index: i));
            } catch (e) {
              throw AiImportException('读取图片失败：$e', code: 'image_read');
            }
            if (_stale(job, gen)) return;
          }
          _update(job, gen, () {
            job.status = AiJobStatus.uploading;
            job.progressText = '正在上传 0 / ${uploads.length}';
            job.progressValue = 0;
          });
          resp = await api.recognize(
            context: contextMap,
            images: uploads,
            onProgress: (sent, total) {
              _update(job, gen, () {
                if (sent >= total) {
                  job.status = AiJobStatus.recognizing;
                  job.progressText = 'AI 正在识别账单…（共 ${uploads.length} 张）';
                  job.progressValue = null;
                } else {
                  job.status = AiJobStatus.uploading;
                  job.progressText = '正在上传 $sent / $total';
                  job.progressValue = total == 0 ? 1 : sent / total;
                }
              });
            },
            isCancelled: () => _stale(job, gen),
          );
        }
        api.close();
        if (job._api == api) job._api = null;
        if (_stale(job, gen)) return;
      }
      await _resolve(job, gen, resp, rows);
      _update(job, gen, () {
        job.response = resp;
        job.status = AiJobStatus.ready;
        job.progressValue = null;
      });
      _emit(job, AiJobStatus.ready);
      unawaited(_keep(job, gen));
    } on AiImportException catch (e) {
      _closeApi(job);
      if (_stale(job, gen) || e.isCancelled) return;
      _update(job, gen, () {
        job.status = AiJobStatus.failed;
        job.errorCode = e.code;
        job.errorMessage = '${aiErrorMessageFor(e)}${_unsaved(job)}';
        job.ocrImages = e.ocrImages;
        job.progressValue = null;
      });
      _emit(job, AiJobStatus.failed);
    } catch (e) {
      _closeApi(job);
      if (_stale(job, gen)) return;
      _update(job, gen, () {
        job.status = AiJobStatus.failed;
        job.errorCode = 'unknown';
        job.errorMessage = '识别失败：$e${_unsaved(job)}';
        job.progressValue = null;
      });
      _emit(job, AiJobStatus.failed);
    } finally {
      if (!_disposed) _pump();
    }
  }

  void _closeApi(AiJob job) {
    job._api?.close();
    job._api = null;
  }

  void _emit(AiJob job, AiJobStatus status) {
    if (!_disposed && !_events.isClosed) {
      _events.add(AiJobEvent(job.id, status));
    }
  }
}

String aiErrorMessageFor(AiImportException e) {
  switch (e.code) {
    case 'ai_not_configured':
      return '服务器还没配置 AI（需要配置 DeepSeek）；也可以到「我的 › AI 渠道」改用自己的 AI';
    case 'llm_failed':
      return 'AI 识别失败，可以查看 OCR 原文后重试';
    case 'not_logged_in':
      return '请先登录账号，或到「我的 › AI 渠道」改用自己的 AI';
    case 'local_ocr_unavailable':
      return '自己的 AI 渠道需要手机本地 OCR，但当前没有识别出文字；可换用服务器的 AI，或检查图片';
    case 'not_supported':
      return '服务器版本太旧，还不支持本地 OCR 文字识别，请更新服务端';
    case 'unauthorized':
      return '登录已过期，请到「我的 › 账号」重新登录';
    case 'too_large':
      return '图片太多或太大，请减少图片数量后重试';
    case 'timeout':
      return '识别超时，请稍后重试';
    default:
      return e.message;
  }
}

final aiJobsProvider = NotifierProvider<AiJobsController, List<AiJob>>(
  AiJobsController.new,
);
