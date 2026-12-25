import 'dart:async';
import 'dart:io';

import 'package:drift/drift.dart' hide Column;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../../ai/ai_channel.dart';
import '../../ai/ai_duplicate_checker.dart';
import '../../ai/ai_import_job.dart';
import '../../ai/ai_import_models.dart';
import '../../ai/ai_preferences.dart';
import '../../ai/ai_reflection.dart';
import '../../ai/ai_server.dart';
import '../../core/services/gallery_service.dart';
import '../../core/router/app_router.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_tints.dart';
import '../../core/theme/theme_controller.dart';
import '../../core/utils/tag_style.dart';
import '../../core/widgets/tag_picker_sheet.dart';
import '../../core/utils/money.dart';
import '../../core/widgets/account_picker_sheet.dart';
import '../../core/widgets/candy_widgets.dart';
import '../../data/database/app_database.dart';
import '../../data/database/tables.dart';
import '../../data/ledgers/ledger_providers.dart';
import '../../data/media/media_store.dart';
import '../../data/providers.dart';
import '../../data/repositories/attachment_repository.dart';
import '../add_bill/add_bill_page.dart';
import '../add_bill/widgets/ai_remember_row.dart';
import '../add_bill/widgets/amount_review_card.dart';
import '../add_bill/widgets/refunded_chip.dart';
import '../bill_detail/duplicate_bills.dart';
import '../image_viewer/fullscreen_image_viewer.dart';
import '../image_order/image_order_sheet.dart';
import '../ledgers/ledger_widgets.dart';
import '../ledgers/ledger_writable.dart';
import '../settings/ai_server_gate.dart';
import 'ai_sent_sheet.dart';
import 'refund_target_picker_page.dart';

enum _AiPhase { preparing, uploading, recognizing, result, error }

/// AI 智能导入：选图 → 压缩上传 → AI 识别 → 草稿编辑（改字段/调图片顺序/合并/删除/未归类）→ 保存。
/// AI 导入保存后的结果：条数 + 新建账单的发生时间（主页据此跳到对应月份）。
class AiImportSaveResult {
  const AiImportSaveResult({
    required this.count,
    required this.billDates,
    this.billIds = const [],
    this.skippedDuplicates = 0,
    this.held = 0,
  });

  final int count;
  final List<DateTime> billDates;

  /// 本次新保存的账单 id（用于点通知直接跳到刚记的账单）。
  final List<int> billIds;

  /// 因疑似重复而没有保存的草稿条数。
  final int skippedDuplicates;

  /// 金额还没核对、留在「待核对」里的条数。
  final int held;
}

/// 识别本身在 [aiJobsProvider] 里后台进行；这个页面只负责显示进度和编辑草稿，
/// 识别中可以点「后台识别」先离开，识别好后从主页的任务条回来确认。
class AiImportPage extends ConsumerStatefulWidget {
  const AiImportPage({super.key, required this.jobId});

  final int jobId;

  @override
  ConsumerState<AiImportPage> createState() => _AiImportPageState();
}

class _AiImportPageState extends ConsumerState<AiImportPage> {
  late final AiJobsController _jobs = ref.read(aiJobsProvider.notifier);
  AiJob? _job;
  bool _saving = false;
  bool _closing = false;

  /// 单笔记账识别好后，直接打开预填好的「记一笔」页面确认保存（退款草稿仍走这里的确认页）。
  bool _handingOff = false;
  bool _dupReady = false;

  /// 批量导入时当前看的是第几条草稿（一次显示一条，界面和「记一笔」一致）。
  int _draftIndex = 0;
  final ScrollController _resultScroll = ScrollController();

  List<AiDraftState> _drafts = <AiDraftState>[];
  List<int> _unassigned = <int>[];
  final Map<int, String?> _shaCache = <int, String?>{};
  int _dupGen = 0;

  List<String> get _paths => _job?.imagePaths ?? const <String>[];
  AiImportMode get _mode => _job?.mode ?? AiImportMode.auto;
  String get _progressText => _job?.progressText ?? '';

  /// 只有一条草稿（例如单独一张退款截图）：隐藏删除、合并这些多笔才用得上的操作。
  bool get _singleUi => _drafts.length == 1;

  /// 只有一条非退款草稿时（不管单笔还是批量入口），都用和单笔一样的「记一笔」页面确认。
  bool get _useAddBill =>
      _drafts.length == 1 && _drafts.first.type != 'refund';
  double? get _progressValue => _job?.progressValue;
  String get _errorMessage => _job?.errorMessage ?? '';
  String get _errorCode => _job?.errorCode ?? '';
  List<AiOcrImageInfo> get _ocrImages => _job?.ocrImages ?? const [];

  _AiPhase get _phase {
    final job = _job;
    if (job == null) return _AiPhase.preparing;
    switch (job.status) {
      case AiJobStatus.queued:
      case AiJobStatus.preparing:
        return _AiPhase.preparing;
      case AiJobStatus.uploading:
        return _AiPhase.uploading;
      case AiJobStatus.recognizing:
        return _AiPhase.recognizing;
      case AiJobStatus.failed:
        return _AiPhase.error;
      case AiJobStatus.ready:
        return job.drafts == null ? _AiPhase.recognizing : _AiPhase.result;
    }
  }

  @override
  void initState() {
    super.initState();
    _job = _jobs.byId(widget.jobId);
    _jobs.setViewing(widget.jobId, true);
  }

  @override
  void dispose() {
    _jobs.setViewing(widget.jobId, false);
    _resultScroll.dispose();
    super.dispose();
  }

  void _selectDraft(int index) {
    if (index < 0 || index >= _drafts.length || index == _draftIndex) return;
    setState(() => _draftIndex = index);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_resultScroll.hasClients) _resultScroll.jumpTo(0);
    });
  }

  // ---------------------------------------------------------------------------
  // 识别流程（真正的识别在 AiJobsController 里后台进行）
  // ---------------------------------------------------------------------------

  /// 识别好了（或重新识别好了）就接过草稿来编辑。
  void _syncFromJob() {
    final job = _job;
    if (job == null || job.status != AiJobStatus.ready) return;
    final drafts = job.drafts;
      if (drafts == null || identical(drafts, _drafts)) return;
    _drafts = drafts;
    _unassigned = job.unassigned ??= <int>[];
    _draftIndex = 0;
    _dupReady = false;
    WidgetsBinding.instance.addPostFrameCallback((_) => _prepareDrafts(job));
        }

  Future<void> _prepareDrafts(AiJob job) async {
    if (!mounted) return;
    final db = ref.read(appDatabaseProvider);
    final ledger = await ref.read(ledgerRepositoryProvider).getDefaultLedger();
    if (!mounted) return;
    _memoryOn = (await AiPreferencesRepository(
      db,
    ).readProfile(ledgerId: ledger.id, owner: ref.read(ledgerIdentityProvider).ownerKey)).memoryOn;
    await _refreshDuplicates(initial: !job.duplicatesChecked);
    job.duplicatesChecked = true;
    if (mounted && identical(_drafts, job.drafts)) setState(() => _dupReady = true);
  }

  /// 每次改动都顺手存到本机，中途关掉 App 也不丢。
  @override
  void setState(VoidCallback fn) {
    super.setState(fn);
    _jobs.save(widget.jobId);
  }

  /// 重新识别；传 [mode] 表示用户改判了「是一笔还是多笔」。
  void _runRecognize([AiImportMode? mode]) {
    _drafts = <AiDraftState>[];
    _unassigned = <int>[];
    _draftIndex = 0;
    _dupReady = false;
    _jobs.retry(widget.jobId, mode: mode);
  }

  void _cancel() {
    if (_closing) return;
    _closing = true;
    _jobs.remove(widget.jobId);
    if (mounted) Navigator.of(context).pop();
  }

  /// 识别中先离开，识别继续在后台进行。
  void _runInBackground() {
    if (_closing) return;
    _closing = true;
    Navigator.of(context).pop();
  }

  /// 「AI 记忆」总开关；关掉时不显示「记住」。
  bool _memoryOn = false;

  static String _rememberName(AiDraftState d) =>
      d.merchant.trim().isNotEmpty ? d.merchant.trim() : d.title.trim();

  /// 单笔：打开「记一笔」页面，内容和截图都填好，用户核对后点保存。
  Future<void> _handOffToAddBill() async {
    if (_handingOff || _closing || !mounted) return;
    _handingOff = true;
    final d = _drafts.first;
    int? savedId;
    final popped = await Navigator.of(context).push<Object?>(
      MaterialPageRoute(
        builder: (_) => AddBillPage(
          prefill: BillPrefill(
            isIncome: d.type == 'income',
            amountCents: d.amountCents,
            originalAmountCents: d.originalAmountCents,
            discountAmountCents: d.discountCents,
            refundedCents: d.refundedCents,
            refundedAt: d.refundedAt,
            categoryId: d.categoryId,
            accountId: d.accountId,
            accountName: d.accountName ?? '',
            memberId: d.memberId,
            occurredAt: d.occurredAt,
            title: d.title.trim(),
            note: d.note.trim(),
            merchant: d.merchant.trim(),
            tagIds: d.tagIds,
            imagePaths: [
              for (final i in d.imageIndexes)
                if (i >= 0 && i < _paths.length) _paths[i],
            ],
            originals: {
              for (final i in d.imageIndexes)
                if (i >= 0 && i < _paths.length) _paths[i]: ?_originalOf(i),
            },
            duplicates: d.duplicates,
            unreadDrafts: _job?.zeroAmountDrafts ?? 0,
            // 有几笔已经先存下了就不能整批重来，会记重。
            canSplit: _mode == AiImportMode.auto && _paths.length > 1 &&
                !(_job?.savedBillIds.isNotEmpty ?? false),
            canKeep: true,
            amountReview: _reviewOf(d),
            amountConfirmed: d.amountConfirmed,
            sentToAi: _job?.sent ?? const [],
          ),
          onCreated: (id) => savedId = id,
        ),
      ),
    );
    if (!mounted) return;
    if (popped == BillPrefill.splitResult) {
      _handingOff = false;
      _runRecognize(AiImportMode.batch);
      return;
    }
    _closing = true;
    if (popped == BillPrefill.keepResult) {
      _jobs.park(widget.jobId);
      Navigator.of(context).pop();
      return;
    }
    _jobs.remove(widget.jobId);
    final id = savedId;
    if (id == null) {
      // 在记一笔页面选了「放弃」：这次识别结果不要了。
      Navigator.of(context).pop();
      return;
    }
    final bill = await ref.read(billRepositoryProvider).getBill(id);
    // 留一份 AI 原始草稿：用户当场或以后改了哪里，每日总结能对比出来。
    try {
      await AiBillDraftRepository(
        ref.read(appDatabaseProvider),
      ).record(billId: id, draft: d.original);
    } catch (_) {}
    if (!mounted) return;
    Navigator.of(context).pop(
      AiImportSaveResult(
        count: 1,
        billDates: [bill?.occurredAt ?? DateTime.now()],
        billIds: [id],
        skippedDuplicates: 0,
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // 重复账单检测
  // ---------------------------------------------------------------------------

  Future<String?> _shaOf(int idx) async {
    if (_shaCache.containsKey(idx)) return _shaCache[idx];
    if (idx < 0 || idx >= _paths.length) return null;
    final sha = await ref.read(mediaStoreProvider).storedSha256(_paths[idx]);
    _shaCache[idx] = sha;
    return sha;
  }

  /// 逐条草稿和已有账单比对。[initial] 为 true 时，强重复默认勾上「不保存」。
  Future<void> _refreshDuplicates({bool initial = false}) async {
    final db = ref.read(appDatabaseProvider);
    final gen = ++_dupGen;
    final drafts = List<AiDraftState>.of(_drafts);
    for (final d in drafts) {
      if (d.type == 'refund') {
        d.duplicates = const [];
        d.skip = false;
        continue;
      }
      final shas = <String>[];
      for (final idx in List<int>.of(d.imageIndexes)) {
        final sha = await _shaOf(idx);
        if (sha != null) shas.add(sha);
      }
      final matches = await findDuplicateBills(
        db,
        type: d.type == 'income' ? BillType.income : BillType.expense,
        amountCents: d.amountCents,
        occurredAt: d.occurredAt,
        imageShas: shas,
        ignoreBillIds: _job?.savedBillIds ?? const {},
      );
      if (!mounted || gen != _dupGen) return;
      final before = d.duplicate;
      d.duplicates = matches;
      final match = matches.firstOrNull;
      if (match == null) {
        d.skip = false;
      } else if (initial || before == null || before.billId != match.billId) {
        d.skip = match.strong;
      }
    }
    if (!mounted) return;
    setState(() {});
    _jobs.notifyChanged(widget.jobId);
  }

  // ---------------------------------------------------------------------------
  // 草稿编辑
  // ---------------------------------------------------------------------------

  String _shortTime(DateTime d) {
    String two(int n) => n.toString().padLeft(2, '0');
    return '${d.month}-${d.day} ${two(d.hour)}:${two(d.minute)}';
  }

  String _draftTitle(AiDraftState d) {
    if (d.title.trim().isNotEmpty) return d.title.trim();
    if (d.merchant.trim().isNotEmpty) return d.merchant.trim();
    if (d.note.trim().isNotEmpty) return d.note.trim();
    return d.type == 'refund' ? '退款' : '未命名账单';
  }

  String _draftHeading(AiDraftState d) {
    final title = d.title.trim();
    if (title.isNotEmpty) return title;
    final note = d.note.trim();
    if (note.isNotEmpty) return note;
    final merchant = d.merchant.trim();
    if (merchant.isNotEmpty) return merchant;
    return '未命名账单';
  }

  String _refundTargetLabel(AiDraftState d) {
    final ref = d.refundOf;
    if (ref != null &&
        ref >= 0 &&
        ref < _drafts.length &&
        ref != _drafts.indexOf(d) &&
        _drafts[ref].type != 'refund') {
      return '退款挂到：第 ${ref + 1} 条 · ${_draftTitle(_drafts[ref])}（点此修改）';
    }
    return '退款挂到哪笔？保存时选已有账单（点此修改）';
  }

  Future<T?> _pickSheet<T>({
    required String title,
    required List<T> options,
    required String Function(T) keyOf,
    required String Function(T) labelOf,
    String Function(T)? subtitleOf,
  }) {
    return showCandySheet<T>(
      context,
      builder: (ctx) {
        final c = ctx.colors;
        return ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 440),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(4, 0, 4, 8),
                child: Text(
                  title,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w800,
                    color: c.text,
                  ),
                ),
              ),
              Flexible(
                child: ListView(
                  shrinkWrap: true,
                  children: [
                    for (final opt in options)
                      InkWell(
                        key: ValueKey(keyOf(opt)),
                        onTap: () => Navigator.of(ctx).pop(opt),
                        borderRadius: BorderRadius.circular(12),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            vertical: 9,
                            horizontal: 6,
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                labelOf(opt),
                                style: TextStyle(
                                  fontSize: 12.5,
                                  fontWeight: FontWeight.w700,
                                  color: c.text,
                                ),
                              ),
                              if (subtitleOf != null &&
                                  subtitleOf(opt).isNotEmpty) ...[
                                const SizedBox(height: 1),
                                Text(
                                  subtitleOf(opt),
                                  style: TextStyle(
                                    fontSize: 9.5,
                                    fontWeight: FontWeight.w600,
                                    color: c.text2,
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                      ),
                  ],
                ),
              ),
              const SizedBox(height: 6),
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(),
                child: Text(
                  '取消',
                  style: TextStyle(color: c.text2, fontWeight: FontWeight.w700),
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Future<void> _editAmount(int i) async {
    final d = _drafts[i];
    final controller = TextEditingController(text: formatCents(d.amountCents));
    final value = await showDialog<String>(
      context: context,
      builder: (ctx) {
        final c = ctx.colors;
        return AlertDialog(
          backgroundColor: c.surface,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(20),
          ),
          title: Text(
            '修改金额（元）',
            style: TextStyle(
              fontSize: 15,
              fontWeight: FontWeight.w800,
              color: c.text,
            ),
          ),
          content: TextField(
            key: const ValueKey('ai-edit-amount-field'),
            controller: controller,
            autofocus: true,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            style: TextStyle(
              fontSize: 16,
              fontWeight: FontWeight.w800,
              color: c.text,
            ),
            decoration: const InputDecoration(hintText: '例如 23.50'),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: Text('取消', style: TextStyle(color: c.text2)),
            ),
            TextButton(
              key: const ValueKey('ai-edit-amount-save'),
              onPressed: () => Navigator.of(ctx).pop(controller.text.trim()),
              child: Text(
                '保存',
                style: TextStyle(color: c.pInk, fontWeight: FontWeight.w800),
              ),
            ),
          ],
        );
      },
    );
    if (value == null || !mounted) return;
    final cents = parseYuanToCents(value);
    if (cents == null || cents <= 0) {
      showAppSnack(context, '请输入正确的金额');
      return;
    }
    setState(() {
      d.amountCents = cents;
      d.amountConfirmed = true;
      final norm = normalizeAiDiscount(
        type: d.type,
        amountCents: cents,
        originalCents: d.originalAmountCents,
        discountCents: d.discountCents,
      );
      d.originalAmountCents = norm.originalCents;
      d.discountCents = norm.discountCents;
      if (d.refundedCents > cents) d.refundedCents = cents;
    });
    unawaited(_refreshDuplicates());
  }

  Future<void> _editType(int i) async {
    final d = _drafts[i];
    final picked = await _pickSheet<String>(
      title: '修改类型',
      options: const ['expense', 'income', 'refund'],
      keyOf: (t) => 'ai-edit-type-$t',
      labelOf: (t) => t == 'expense' ? '支出' : (t == 'income' ? '收入' : '退款'),
      subtitleOf: (t) => t == 'refund' ? '退款会挂到原账单下，需要选择或识别原账单' : '',
    );
    if (picked == null || !mounted) return;
    setState(() {
      d.type = picked;
      if (picked != 'refund') d.refundOf = null;
    });
    unawaited(_refreshDuplicates());
  }

  Future<void> _editNote(int i) async {
    final d = _drafts[i];
    final result =
        await showDialog<({String title, String merchant, String note})>(
          context: context,
          builder: (_) => _NoteEditDialog(
            title: d.title,
            merchant: d.merchant,
            note: d.note,
          ),
        );
    if (result == null || !mounted) return;
    setState(() {
      d.title = result.title.trim();
      d.merchant = result.merchant.trim();
      d.note = result.note.trim();
    });
  }

  Future<void> _editCategory(int i) async {
    final d = _drafts[i];
    final db = ref.read(appDatabaseProvider);
    final categories =
        await (db.select(db.categories)
              ..where((c) => c.deletedAt.isNull() & c.hidden.equals(false))
              ..orderBy([
                (c) => OrderingTerm.asc(c.sort),
                (c) => OrderingTerm.asc(c.id),
              ]))
            .get();
    if (!mounted) return;
    final catById = {for (final c in categories) c.id: c};
    String path(Category c) {
      if (c.parentId == null) return c.name;
      final parent = catById[c.parentId];
      return parent == null ? c.name : '${parent.name}/${c.name}';
    }

    final tops = categories.where((c) => c.parentId == null).toList();
    final ordered = <Category>[];
    for (final top in tops) {
      ordered.add(top);
      ordered.addAll(categories.where((c) => c.parentId == top.id));
    }
    final options = <int>[0, for (final c in ordered) c.id];
    final picked = await _pickSheet<int>(
      title: '修改分类',
      options: options,
      keyOf: (id) => 'ai-category-$id',
      labelOf: (id) => id == 0 ? '不选分类' : path(catById[id]!),
      subtitleOf: (id) {
        if (id == 0) return '';
        final c = catById[id]!;
        return c.parentId == null ? '一级分类' : '二级分类';
      },
    );
    if (picked == null || !mounted) return;
    setState(() {
      if (picked == 0) {
        d.categoryId = null;
        d.categoryPath = null;
      } else {
        d.categoryId = picked;
        d.categoryPath = path(catById[picked]!);
      }
    });
  }

  Future<void> _editTags(int i) async {
    final d = _drafts[i];
    final db = ref.read(appDatabaseProvider);
    final tags = await (db.select(
      db.tags,
    )..where((t) => t.deletedAt.isNull())).get();
    if (!mounted) return;
    final tagById = {for (final t in tags) t.id: t};
    final picked = await showTagPickerSheet(
      context,
      initialSelected: d.tagIds.where(tagById.containsKey).toSet(),
      keyPrefix: 'ai-tag',
      confirmKey: 'ai-tags-confirm',
      title: '修改标签',
      confirmLabel: '确定',
    );
    if (picked == null || !mounted) return;
    setState(() {
      d.tagIds = [];
      d.tagNames = [];
      for (final t in tags) {
        if (picked.contains(t.id)) {
          d.tagIds.add(t.id);
          d.tagNames.add(t.name);
        }
      }
    });
  }

  Future<void> _editAccount(int i) async {
    final d = _drafts[i];
    final db = ref.read(appDatabaseProvider);
    final accounts =
        await (db.select(db.accounts)
              ..where((a) => a.deletedAt.isNull() & a.archived.equals(false))
              ..orderBy([
                (a) => OrderingTerm.asc(a.sort),
                (a) => OrderingTerm.asc(a.id),
              ]))
            .get();
    if (!mounted) return;
    final accById = {for (final a in accounts) a.id: a};
    final picked = await showAccountPicker(
      context,
      title: '修改账户',
      accounts: accounts,
      keyPrefix: 'ai-account-',
      noneLabel: '暂不选择',
    );
    if (picked == null || !mounted) return;
    setState(() {
      if (picked == 0) {
        d.accountId = null;
        d.accountName = null;
      } else {
        d.accountId = picked;
        d.accountName = accById[picked]!.name;
      }
    });
  }

  Future<void> _editMember(int i) async {
    final d = _drafts[i];
    final db = ref.read(appDatabaseProvider);
    final members =
        await (db.select(db.members)
              ..where((m) => m.deletedAt.isNull())
              ..orderBy([
                (m) => OrderingTerm.asc(m.sortOrder),
                (m) => OrderingTerm.asc(m.id),
              ]))
            .get();
    if (!mounted) return;
    final byId = {for (final m in members) m.id: m};
    final picked = await _pickSheet<int>(
      title: '修改成员',
      options: [for (final m in members) m.id],
      keyOf: (id) => 'ai-member-$id',
      labelOf: (id) => byId[id]!.name,
    );
    if (picked == null || !mounted) return;
    setState(() {
      d.memberId = picked;
      d.memberName = byId[picked]!.name;
    });
  }

  Future<void> _editTime(int i) async {
    final d = _drafts[i];
    final now = DateTime.now();
    final initial = d.occurredAt ?? now;
    final date = await showDatePicker(
      context: context,
      initialDate: initial,
      firstDate: DateTime(2000),
      lastDate: DateTime(2100),
      helpText: '选择账单日期',
    );
    if (!mounted || date == null) return;
    final time = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(initial),
      helpText: '选择账单时间',
    );
    if (!mounted || time == null) return;
    setState(() {
      d.occurredAt = DateTime(
        date.year,
        date.month,
        date.day,
        time.hour,
        time.minute,
      );
    });
    unawaited(_refreshDuplicates());
  }

  Future<void> _orderImages(int i) async {
    final d = _drafts[i];
    if (d.imageIndexes.length < 2) return;
    final ids = await showImageOrderSheet(
      context,
      images: [
        for (final idx in d.imageIndexes)
          OrderableImage(
            id: idx,
            file: (idx >= 0 && idx < _paths.length) ? File(_paths[idx]) : null,
            seed: '$idx',
          ),
      ],
    );
    if (ids == null || !mounted) return;
    setState(() {
      d.imageIndexes = [for (final id in ids) id as int];
    });
  }

  Future<void> _deleteDraft(int i) async {
    // 删除前留个快照，误删可以撤销。_drafts 和任务共用同一个列表，原地恢复。
    final draftsBefore = List<AiDraftState>.of(_drafts);
    final unassignedBefore = List<int>.of(_unassigned);
    final refundOfBefore = [for (final d in _drafts) d.refundOf];
    final selectedBefore = _draftIndex;
    final title = _draftTitle(_drafts[i]);
    setState(() {
      final removed = _drafts.removeAt(i);
      for (final idx in removed.imageIndexes) {
        if (!_unassigned.contains(idx)) _unassigned.add(idx);
      }
      for (final other in _drafts) {
        final ref = other.refundOf;
        if (ref == null) continue;
        if (ref == i) {
          other.refundOf = null;
        } else if (ref > i) {
          other.refundOf = ref - 1;
        }
      }
      if (_draftIndex > i) _draftIndex--;
      if (_draftIndex >= _drafts.length) {
        _draftIndex = _drafts.isEmpty ? 0 : _drafts.length - 1;
      }
    });
    _jobs.notifyChanged(widget.jobId);
    if (!mounted) return;
    final c = context.colors;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          behavior: SnackBarBehavior.floating,
          backgroundColor: c.text,
          elevation: 0,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
          ),
          margin: const EdgeInsets.fromLTRB(20, 0, 20, 20),
          content: Text(
            '已删除「$title」，图片移到未归类',
            style: TextStyle(
              color: c.bg,
              fontSize: 12.5,
              fontWeight: FontWeight.w700,
            ),
          ),
          persist: false,
          action: SnackBarAction(
            key: const ValueKey('ai-delete-undo'),
            label: '撤销',
            textColor: c.primary,
            onPressed: () {
              if (!mounted) return;
              setState(() {
                _drafts
                  ..clear()
                  ..addAll(draftsBefore);
                for (var k = 0; k < draftsBefore.length; k++) {
                  draftsBefore[k].refundOf = refundOfBefore[k];
                }
                _unassigned
                  ..clear()
                  ..addAll(unassignedBefore);
                _draftIndex = selectedBefore.clamp(0, _drafts.length - 1);
              });
              _jobs.notifyChanged(widget.jobId);
            },
          ),
        ),
      );
  }

  Future<void> _mergeDraft(int i) async {
    if (_drafts.length < 2) {
      showAppSnack(context, '只有一条草稿，不需要合并');
      return;
    }
    final targets = <int>[
      for (var j = 0; j < _drafts.length; j++)
        if (j != i) j,
    ];
    final picked = await _pickSheet<int>(
      title: '把第 ${i + 1} 条合并到哪一条？（图片和标签并入目标，当前条删除）',
      options: targets,
      keyOf: (j) => 'ai-merge-to-$j',
      labelOf: (j) =>
          '第 ${j + 1} 条 · ${_draftTitle(_drafts[j])} · ${formatCents(_drafts[j].amountCents, withSymbol: true)}',
      subtitleOf: (j) {
        final d = _drafts[j];
        return '${d.imageIndexes.length} 张图${d.tagNames.isEmpty ? '' : ' · ${d.tagNames.map(tagLabel).join(' ')}'}';
      },
    );
    if (picked == null || !mounted) return;
    setState(() {
      final source = _drafts[i];
      final target = _drafts[picked];
      for (final idx in source.imageIndexes) {
        if (!target.imageIndexes.contains(idx)) target.imageIndexes.add(idx);
      }
      for (var k = 0; k < source.tagIds.length; k++) {
        final tagId = source.tagIds[k];
        if (!target.tagIds.contains(tagId)) {
          target.tagIds.add(tagId);
          if (k < source.tagNames.length) {
            target.tagNames.add(source.tagNames[k]);
          }
        }
      }
      if (target.title.trim().isEmpty && source.title.trim().isNotEmpty) {
        target.title = source.title;
      }
      if (target.merchant.trim().isEmpty && source.merchant.trim().isNotEmpty) {
        target.merchant = source.merchant;
      }
      target.note = mergeNoteLines(target.note, source.note);
      // 退款并进原来那笔：算作它已经退掉的钱。
      if (source.type == 'refund' &&
          target.type == 'expense' &&
          target.refundedCents + source.amountCents <= target.amountCents) {
        target.refundedCents += source.amountCents;
        target.refundedAt ??= source.occurredAt;
      }
      _drafts.removeAt(i);
      final newTargetIndex = i < picked ? picked - 1 : picked;
      for (final d in _drafts) {
        final ref = d.refundOf;
        if (ref == null) continue;
        if (ref == i) {
          d.refundOf = newTargetIndex;
        } else if (ref > i) {
          d.refundOf = ref - 1;
        }
      }
      if (_draftIndex == i) {
        _draftIndex = newTargetIndex;
      } else if (_draftIndex > i) {
        _draftIndex--;
      }
      if (_drafts.isEmpty) {
        _draftIndex = 0;
      } else if (_draftIndex >= _drafts.length) {
        _draftIndex = _drafts.length - 1;
      }
      // 被合并掉的草稿如果是退款，其退款关系已无意义，忽略。
    });
    if (mounted) {
      showAppSnack(context, '已合并到第 ${picked < i ? picked + 1 : picked} 条');
    }
    unawaited(_refreshDuplicates());
  }

  Future<void> _editRefundTarget(int i) async {
    final d = _drafts[i];
    final targets = <int>[
      for (var j = 0; j < _drafts.length; j++)
        if (j != i && _drafts[j].type != 'refund') j,
    ];
    final options = <int>[-1, ...targets];
    final picked = await _pickSheet<int>(
      title: '这笔退款对应哪笔原账单？',
      options: options,
      keyOf: (j) => j < 0 ? 'ai-refund-target-none' : 'ai-refund-target-$j',
      labelOf: (j) => j < 0
          ? '不在本批草稿里（保存时从已有账单选）'
          : '第 ${j + 1} 条 · ${_draftTitle(_drafts[j])}',
      subtitleOf: (j) => j < 0
          ? '保存时可以选一笔已有账单，或跳过这笔退款'
          : formatCents(_drafts[j].amountCents, withSymbol: true),
    );
    if (picked == null || !mounted) return;
    setState(() {
      d.refundOf = picked < 0 ? null : picked;
    });
  }

  Future<void> _assignUnassigned(int idx) async {
    if (_drafts.isEmpty) {
      showAppSnack(context, '先保留一条草稿才能把图片归进去');
      return;
    }
    final picked = await _pickSheet<int>(
      title: '把这张图放到哪条草稿？',
      options: [for (var j = 0; j < _drafts.length; j++) j],
      keyOf: (j) => 'ai-assign-to-$j',
      labelOf: (j) => '第 ${j + 1} 条 · ${_draftTitle(_drafts[j])}',
      subtitleOf: (j) => formatCents(_drafts[j].amountCents, withSymbol: true),
    );
    if (picked == null || !mounted) return;
    setState(() {
      _unassigned.remove(idx);
      final d = _drafts[picked];
      if (!d.imageIndexes.contains(idx)) d.imageIndexes.add(idx);
    });
    unawaited(_refreshDuplicates());
  }

  // ---------------------------------------------------------------------------
  // 保存
  // ---------------------------------------------------------------------------

  Future<List<NewAttachment>> _importDraftImages(
    MediaStore store,
    List<int> indexes, {
    required String kind,
  }) async {
    final items = <NewAttachment>[];
    for (final idx in indexes) {
      if (idx < 0 || idx >= _paths.length) continue;
      final path = _paths[idx];
      final bytes = await File(path).readAsBytes();
      var ext = p.extension(path).toLowerCase();
      if (ext.isEmpty || ext.length > 5) ext = '.jpg';
      final stored = await store.importBytes(bytes, extension: ext, kind: kind);
      items.add(
        NewAttachment(
          sha256: stored.sha256,
          originalPath: stored.originalPath,
          thumbPath: stored.thumbPath,
          width: stored.width,
          height: stored.height,
          kind: kind,
        ),
      );
    }
    return items;
  }

  late bool _trashOriginals = TrashOriginals.byDefault(ref.read(sharedPreferencesProvider));

  int? _originalOf(int image) => _job?.originals.elementAtOrNull(image);

  /// [saved] 这几条草稿的图在手机相册里的编号；还有没存的草稿用着同一张时先不动。
  Set<int> _originalsOf(Iterable<int> saved) {
    final kept = saved.toSet();
    final waiting = {
      for (final (i, d) in _drafts.indexed)
        if (!kept.contains(i) && !d.skip) ...d.imageIndexes,
    };
    return {
      for (final i in kept)
        for (final image in _drafts[i].imageIndexes)
          if (!waiting.contains(image)) ?_originalOf(image),
    };
  }

  static String _unreadText(int n) => '还有 $n 笔没认出金额';

  AmountReview? _reviewOf(AiDraftState d) => d.amountCheck == null
      ? null
      : AmountReview(check: d.amountCheck!, shots: d.amountShots, imagePaths: _paths);

  /// 这次先不存的：金额还没核对的，以及要挂到它们上面的退款。
  Set<int> _heldDrafts() {
    final held = {
      for (final (i, d) in _drafts.indexed)
        if (d.needsAmountConfirm && !d.skip) i,
    };
    return {
      ...held,
      for (final (i, d) in _drafts.indexed)
        if (d.type == 'refund' && held.contains(d.refundOf)) i,
    };
  }

  /// 存完其他的，只留下 [held] 里的，放进主页「待核对」。
  void _keepOnly(Set<int> held, Iterable<int> savedBillIds) {
    final order = held.toList()..sort();
    final kept = [for (final i in order) _drafts[i]];
    for (final d in kept) {
      final at = d.refundOf == null ? -1 : order.indexOf(d.refundOf!);
      d.refundOf = at < 0 ? null : at;
    }
    _drafts
      ..clear()
      ..addAll(kept);
    _job?.savedBillIds.addAll(savedBillIds);
    _jobs.park(widget.jobId);
    }

  Future<void> _save() async {
    if (_saving) return;
    if (_drafts.isEmpty) {
      showAppSnack(context, '没有可以保存的草稿');
      return;
    }
    final held = _heldDrafts();
    if (held.length == _drafts.length) return;
    for (final (i, d) in _drafts.indexed) {
      if (d.amountCents <= 0 && !held.contains(i)) {
        showAppSnack(context, '有一条草稿金额不正确，请先修改或删除');
        return;
      }
    }
    setState(() => _saving = true);
    try {
      // 1) 为没有指向同批草稿的退款草稿选已有账单或跳过。
      final existingTargets = <int, int>{};
      for (var i = 0; i < _drafts.length; i++) {
        final d = _drafts[i];
        if (d.type != 'refund' || held.contains(i)) continue;
        final ref = d.refundOf;
        final sameBatch =
            ref != null &&
            ref >= 0 &&
            ref < _drafts.length &&
            ref != i &&
            _drafts[ref].type != 'refund';
        if (sameBatch) continue;
        final picked = await Navigator.of(context).push<int>(
          MaterialPageRoute(
            builder: (_) => RefundTargetPickerPage(
              amountCents: d.amountCents,
              title: _draftTitle(d),
              merchant: d.merchant,
              occurredAt: d.occurredAt,
            ),
          ),
        );
        if (!mounted) return;
        if (picked == null) {
          // 返回键：取消保存，草稿保留。
          setState(() => _saving = false);
          return;
        }
        if (picked > 0) existingTargets[i] = picked;
      }
      if (!mounted) return;

      // 1.5) 退款不能超过原账单可退金额：同批草稿按草稿金额算，已有账单按库里的可退金额算。
      final refundRepo0 = ref.read(refundRepositoryProvider);
      final perTarget = <String, int>{};
      final capOf = <String, int>{};
      final nameOf = <String, String>{};
      for (var i = 0; i < _drafts.length; i++) {
        final d = _drafts[i];
        if (d.type != 'refund' || held.contains(i)) continue;
        final r = d.refundOf;
        final sameBatch = r != null &&
            r >= 0 &&
            r < _drafts.length &&
            r != i &&
            _drafts[r].type != 'refund';
        String key;
        if (sameBatch && !_drafts[r].skip) {
          key = 'd$r';
          capOf[key] = _drafts[r].amountCents - _drafts[r].refundedCents;
          nameOf[key] = _draftTitle(_drafts[r]);
        } else {
          final billId = sameBatch
              ? _drafts[r].duplicate?.billId
              : existingTargets[i];
          if (billId == null) continue;
          key = 'b$billId';
          capOf[key] ??= await refundRepo0.refundableCents(billId);
          nameOf[key] = sameBatch ? _draftTitle(_drafts[r]) : '所选账单';
        }
        perTarget[key] = (perTarget[key] ?? 0) + d.amountCents;
      }
      for (final key in perTarget.keys) {
        final cap = capOf[key] ?? 0;
        if (perTarget[key]! > cap) {
          if (!mounted) return;
          setState(() => _saving = false);
          showAppSnack(
            context,
            cap <= 0
                ? '「${nameOf[key]}」已经没有可退的金额了，请修改退款草稿'
                : '退给「${nameOf[key]}」的退款超过可退金额 ${formatCents(cap, withSymbol: true)}，请先修改金额',
          );
          return;
        }
      }
      if (!mounted) return;

      // 2) 先把要保存的图片落盘（文件 IO 在数据库事务之外）。
      final mediaStore = ref.read(mediaStoreProvider);
      final billAttachments = <int, List<NewAttachment>>{};
      final refundAttachments = <int, List<NewAttachment>>{};
      for (var i = 0; i < _drafts.length; i++) {
        final d = _drafts[i];
        if (held.contains(i)) continue;
        if (d.type == 'refund') {
          final ref = d.refundOf;
          final sameBatch =
              ref != null &&
              ref >= 0 &&
              ref < _drafts.length &&
              ref != i &&
              _drafts[ref].type != 'refund';
          if (!sameBatch && !existingTargets.containsKey(i)) continue; // 跳过
          refundAttachments[i] = await _importDraftImages(
            mediaStore,
            d.imageIndexes,
            kind: 'refund',
          );
        } else if (!d.skip) {
          billAttachments[i] = await _importDraftImages(
            mediaStore,
            d.imageIndexes,
            kind: 'bill',
          );
        }
      }
      if (!mounted) return;

      // 3) 一个事务里创建账单、退款和附件（图片按草稿顺序）。
      final db = ref.read(appDatabaseProvider);
      final ledger = await ref
          .read(ledgerRepositoryProvider)
          .getDefaultLedger();
      final fallbackNow = DateTime.now();
      final billIds = <int, int>{};
      final savedBillIds = <int>[];
      var savedRefunds = 0;
      final billDates = <DateTime>[];
      await db.transaction(() async {
        final billRepo = ref.read(billRepositoryProvider);
        final refundRepo = ref.read(refundRepositoryProvider);
        final attachRepo = ref.read(attachmentRepositoryProvider);
        for (var i = 0; i < _drafts.length; i++) {
          final d = _drafts[i];
          if (d.type == 'refund' || d.skip || held.contains(i)) continue;
          final billId = await billRepo.createBill(
            ledgerId: ledger.id,
            type: d.type == 'income' ? BillType.income : BillType.expense,
            amountCents: d.amountCents,
            originalAmountCents: d.originalAmountCents,
            discountAmountCents: d.discountCents,
            categoryId: d.categoryId,
            accountId: d.accountId,
            account: d.accountName ?? '',
            occurredAt: d.occurredAt ?? fallbackNow,
            note: d.note.trim(),
            merchant: d.merchant.trim(),
            title: d.title.trim(),
            memberId: d.memberId,
            tagIds: d.tagIds,
          );
          billIds[i] = billId;
          savedBillIds.add(billId);
          billDates.add(d.occurredAt ?? fallbackNow);
          if (d.type == 'expense' && d.refundedCents > 0) {
            await refundRepo.addRefund(
              billId: billId,
              amountCents: d.refundedCents,
              occurredAt: d.refundedAt ?? fallbackNow,
              reason: '记账时已退款',
            );
          }
          final atts = billAttachments[i];
          if (atts != null && atts.isNotEmpty) {
            await attachRepo.addAttachments(
              ownerType: AttachmentOwnerType.bill,
              ownerId: billId,
              items: atts,
            );
          }
        }
        for (var i = 0; i < _drafts.length; i++) {
          final d = _drafts[i];
          if (d.type != 'refund' || held.contains(i)) continue;
          final ref = d.refundOf;
          final sameBatch =
              ref != null &&
              ref >= 0 &&
              ref < _drafts.length &&
              ref != i &&
              _drafts[ref].type != 'refund';
          // 原账单这条因重复没保存时，退款挂到那笔已有的账单上。
          final targetBillId = sameBatch
              ? (billIds[ref] ?? _drafts[ref].duplicate?.billId)
              : existingTargets[i];
          if (targetBillId == null) continue; // 跳过这笔退款
          final reason = d.note.trim().isNotEmpty
              ? d.note.trim()
              : d.merchant.trim();
          final refundId = await refundRepo.addRefund(
            billId: targetBillId,
            amountCents: d.amountCents,
            occurredAt: d.occurredAt ?? fallbackNow,
            reason: reason,
          );
          final atts = refundAttachments[i];
          if (atts != null && atts.isNotEmpty) {
            await attachRepo.addAttachments(
              ownerType: AttachmentOwnerType.refund,
              ownerId: refundId,
              items: atts,
            );
          }
          savedRefunds++;
        }
      });
      // 勾了「记住」的店记下来；每条都留一份 AI 原始草稿给每日总结对比。
      final draftRepo = AiBillDraftRepository(db);
      final aiPrefs = AiPreferencesRepository(db);
      final owner = ref.read(ledgerIdentityProvider).ownerKey;
      for (final entry in billIds.entries) {
        final d = _drafts[entry.key];
        if (d.type == 'refund') continue;
        try {
          await draftRepo.record(billId: entry.value, draft: d.original);
          if (!d.remember || !_memoryOn) continue;
          await aiPrefs.learnFromSavedBill(
            ledgerId: ledger.id,
            owner: owner,
            merchant: d.merchant,
            title: d.title,
            note: d.note,
            categoryPath: d.categoryPath ?? '',
            accountName: d.accountName ?? '',
            tagNames: d.tagNames,
          );
        } catch (_) {}
      }
      if (!mounted) return;
      _closing = true;
      final skipped = _drafts.where((d) => d.skip).length;
      final originals = _trashOriginals
          ? _originalsOf({...billAttachments.keys, ...refundAttachments.keys})
          : const <int>{};
      final gallery = ref.read(galleryServiceProvider);
      final navigator = Navigator.of(context);
      if (held.isEmpty) {
        _jobs.remove(widget.jobId);
      } else {
        _keepOnly(held, savedBillIds);
      }
      navigator.pop(
        AiImportSaveResult(
          count: billIds.length + savedRefunds,
          billDates: billDates,
          billIds: savedBillIds,
          skippedDuplicates: skipped,
          held: held.length,
        ),
      );
      unawaited(trashOriginals(gallery, navigator, originals));
    } catch (e) {
      if (!mounted) return;
      setState(() => _saving = false);
      showAppSnack(context, '保存失败：$e');
    }
  }

  // ---------------------------------------------------------------------------
  // 界面
  // ---------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    ref.watch(aiJobsProvider);
    _job = _jobs.byId(widget.jobId);
    if (_job == null && !_closing) {
      // 任务在别处被丢弃了。
      _closing = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) Navigator.of(context).maybePop();
      });
    }
    _syncFromJob();
    return Scaffold(
      backgroundColor: c.bg,
      body: SafeArea(
        bottom: false,
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14),
              child: SizedBox(
                height: 46,
                child: Row(
                  children: [
                    CandyIconButton(
                      key: const ValueKey('ai-close-button'),
                      icon: Icons.chevron_left_rounded,
                      tooltip: '返回',
                      onTap: () {
                        if (_phase == _AiPhase.result ||
                            _phase == _AiPhase.error) {
                          Navigator.of(context).pop();
                        } else {
                          _runInBackground();
                        }
                      },
                    ),
                    Expanded(
                      child: Center(
                        child: Text(
                          '图记',
                          style: TextStyle(
                            fontSize: 17,
                            fontWeight: FontWeight.w800,
                            color: c.text,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 36),
                  ],
                ),
              ),
            ),
            Expanded(
              child: switch (_phase) {
                _AiPhase.preparing ||
                _AiPhase.uploading ||
                _AiPhase.recognizing => _buildProgress(c),
                _AiPhase.error => _buildError(c),
                _AiPhase.result when _useAddBill && (_handingOff || !_closing) => _buildHandOff(c),
                _AiPhase.result => _buildResult(c),
              },
            ),
          ],
        ),
      ),
    );
  }

  /// 单笔识别好了、正在转到「记一笔」页面。
  Widget _buildHandOff(AppColors c) {
    if (_dupReady && !_handingOff) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _handOffToAddBill());
    }
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          SizedBox(
            width: 26,
            height: 26,
            child: CircularProgressIndicator(strokeWidth: 3, color: c.primary),
          ),
          const SizedBox(height: 12),
          Text('识别好了，正在打开记一笔…', style: TextStyle(fontSize: 13, color: c.text2)),
        ],
      ),
    );
  }

  Widget _buildProgress(AppColors c) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox(
              width: 42,
              height: 42,
              child: CircularProgressIndicator(
                strokeWidth: 3.2,
                color: c.primary,
              ),
            ),
            const SizedBox(height: 16),
            Text(
              _progressText,
              key: const ValueKey('ai-progress-text'),
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w800,
                color: c.text,
              ),
            ),
            const SizedBox(height: 12),
            if (_progressValue != null)
              ClipRRect(
                borderRadius: BorderRadius.circular(999),
                child: LinearProgressIndicator(
                  value: _progressValue,
                  minHeight: 6,
                  backgroundColor: c.surface2,
                  color: c.primary,
                ),
              ),
            const SizedBox(height: 14),
            Text(
              '先在手机上认出文字，遮住手机号、卡号这些再交给 AI。',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 10.5,
                fontWeight: FontWeight.w600,
                color: c.text2,
                height: 1.5,
              ),
            ),
            const SizedBox(height: 18),
            FilledButton.icon(
              key: const ValueKey('ai-background-button'),
              onPressed: _runInBackground,
              icon: const Icon(Icons.timer_outlined, size: 18),
              label: const Text('后台识别，先去做别的'),
            ),
            const SizedBox(height: 6),
            Text(
              '识别好了会提醒你，在主页顶部点开确认',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 10.5, color: c.text2),
            ),
            const SizedBox(height: 10),
            OutlinedButton(
              key: const ValueKey('ai-cancel-button'),
              onPressed: _cancel,
              child: const Text('取消识别'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildError(AppColors c) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              _errorCode == 'not_logged_in'
                  ? Icons.cloud_off_rounded
                  : Icons.error_outline_rounded,
              size: 44,
              color: c.text2,
            ),
            const SizedBox(height: 12),
            Text(
              _errorMessage,
              key: const ValueKey('ai-error-message'),
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w700,
                color: c.text,
                height: 1.5,
              ),
            ),
            if (_ocrImages.isNotEmpty) ...[
              const SizedBox(height: 8),
              Text(
                '模型没能给出可用结果；图片的 OCR 文本已经拿到，可以查看原文排查。',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 10.5,
                  fontWeight: FontWeight.w600,
                  color: c.text2,
                  height: 1.5,
                ),
              ),
              const SizedBox(height: 12),
              OutlinedButton(
                key: const ValueKey('ai-view-ocr'),
                onPressed: _showOcrDialog,
                child: const Text('查看 OCR 原文'),
              ),
            ],
            const SizedBox(height: 16),
            if (const {'not_logged_in', 'unauthorized', 'needs_consent'}.contains(_errorCode))
              FilledButton(
                key: const ValueKey('ai-server-setup'),
                onPressed: _saving
                    ? null
                    : () async {
                        final ready = await openAiServer(context, ref);
                        if (ready != null && mounted) _runRecognize();
                      },
                child: Text(_errorCode == 'needs_consent' ? '同意并继续' : '去登录账号'),
              )
            else if (isTrialEnded(_errorCode)) ...[
              FilledButton(
                key: const ValueKey('ai-trial-login'),
                onPressed: _saving
                    ? null
                    : () async {
                        await context.push(AppRoutes.account);
                        if (mounted && ref.read(aiServerProvider).signedIn) _runRecognize();
                      },
                child: const Text('登录账号'),
              ),
              const SizedBox(height: 6),
              OutlinedButton(
                key: const ValueKey('ai-trial-own'),
                onPressed: _saving
                    ? null
                    : () async {
                        await context.push(AppRoutes.settingsAiChannel);
                        if (mounted && ref.read(aiChannelSettingsProvider).customConfigured) _runRecognize();
                      },
                child: const Text('填自己的 AI'),
              ),
            ] else
              FilledButton(
                key: const ValueKey('ai-retry-button'),
                onPressed: _saving ? null : _runRecognize,
                child: const Text('重试'),
              ),
            const SizedBox(height: 6),
            TextButton(
              key: const ValueKey('ai-error-back'),
              onPressed: () => Navigator.of(context).pop(),
              child: Text(
                '返回',
                style: TextStyle(color: c.text2, fontWeight: FontWeight.w700),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _showOcrDialog() async {
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (ctx) {
        final c = ctx.colors;
        return AlertDialog(
          backgroundColor: c.surface,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(20),
          ),
          title: Text(
            'OCR 原文',
            style: TextStyle(
              fontSize: 15,
              fontWeight: FontWeight.w800,
              color: c.text,
            ),
          ),
          content: SizedBox(
            width: double.maxFinite,
            height: 320,
            child: ListView(
              children: [
                for (final info in _ocrImages)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 10),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '图 ${info.index + 1} · ${_imageKindLabel(info.kind)} · ${info.ocrChars} 字',
                          style: TextStyle(
                            fontSize: 10.5,
                            fontWeight: FontWeight.w800,
                            color: c.text2,
                          ),
                        ),
                        const SizedBox(height: 3),
                        Container(
                          width: double.infinity,
                          padding: const EdgeInsets.all(8),
                          decoration: BoxDecoration(
                            color: c.surface2,
                            borderRadius: BorderRadius.circular(10),
                          ),
                          child: SelectableText(
                            (info.ocrText ?? '').trim().isEmpty
                                ? '（没有识别到文字）'
                                : info.ocrText!.trim(),
                            key: ValueKey('ai-ocr-text-${info.index}'),
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w600,
                              color: c.text,
                              height: 1.45,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: Text(
                '关闭',
                style: TextStyle(color: c.pInk, fontWeight: FontWeight.w800),
              ),
            ),
          ],
        );
      },
    );
  }

  static String _imageKindLabel(String kind) => switch (kind) {
    'payment' => '支付截图',
    'order' => '订单详情',
    'refund' => '退款截图',
    'product_photo' => '晒图/实物',
    'receipt' => '小票',
    _ => '其他',
  };

  Widget _buildResult(AppColors c) {
    final single = _singleUi;
    final index = _drafts.isEmpty
        ? 0
        : _draftIndex.clamp(0, _drafts.length - 1);
    final unread = _job?.zeroAmountDrafts ?? 0;
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  single
                      ? '核对账单'
                      : '识别出 ${_drafts.length} 笔${_unassigned.isNotEmpty ? ' · ${_unassigned.length} 张未归类' : ''}',
                  key: const ValueKey('ai-result-heading'),
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w800,
                    color: c.text),
                  ),
                ),
              if (_job?.sent.isNotEmpty ?? false)
                GestureDetector(
                  key: const ValueKey('ai-view-sent'),
                  behavior: HitTestBehavior.opaque,
                  onTap: () => showAiSentSheet(context, _job!.sent),
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(8, 4, 8, 4),
                    child: Text(
                      '识别文字',
                      style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700, color: c.text2),
                    ),
                  ),
                ),
              if (_drafts.length > 1 && (_job?.savedBillIds.isEmpty ?? true))
                GestureDetector(
                  key: const ValueKey('ai-merge-all'),
                  behavior: HitTestBehavior.opaque,
                  onTap: _saving ? null : () => _runRecognize(AiImportMode.single),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    child: Text(
                      '合成一笔',
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w800,
                        color: c.pInk,
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
        if (!single && _drafts.length > 1) _buildDraftTabs(c, index),
        Expanded(
          child: ListView(
            controller: _resultScroll,
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
            children: [
              if (_drafts.isEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 30),
                  child: Column(
                    children: [
                      Text(
                        unread > 0 ? '有 $unread 笔没认出金额' : '没认出账单',
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: c.text2,
                        ),
                      ),
                      const SizedBox(height: 12),
                      OutlinedButton.icon(
                        key: const ValueKey('ai-empty-retry'),
                        onPressed: _saving ? null : _runRecognize,
                        icon: const Icon(Icons.refresh_rounded, size: 18),
                        label: const Text('重新识别'),
                      ),
                    ],
                  ),
                ),
              if (_drafts.isNotEmpty && unread > 0)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: NoticeBox(
                    _unreadText(unread),
                    key: const ValueKey('ai-unread-amounts'),
                    tone: NoticeTone.warning,
                  ),
                ),
              if (_drafts.isNotEmpty) _buildDraftCard(c, index),
              if (_unassigned.isNotEmpty) _buildUnassigned(c),
            ],
          ),
        ),
        _buildSaveBar(c),
      ],
    );
  }

  /// 批量草稿的顶部切换条：点哪一条就切到哪一条（一次只看一条，界面和「记一笔」一致）。
  Widget _buildDraftTabs(AppColors c, int selected) {
    return SizedBox(
      height: 42,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
        itemCount: _drafts.length,
        separatorBuilder: (_, _) => const SizedBox(width: 6),
        itemBuilder: (context, i) {
          final d = _drafts[i];
          final active = i == selected;
          final check = d.needsAmountConfirm && !d.skip;
          final color = check
              ? c.dangerInk
              : d.type == 'refund'
              ? c.warningInk
              : (d.type == 'income' ? c.successInk : c.pInk);
          return GestureDetector(
            key: ValueKey('ai-draft-tab-$i'),
            behavior: HitTestBehavior.opaque,
            onTap: () => _selectDraft(i),
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 140),
              alignment: Alignment.center,
              padding: const EdgeInsets.symmetric(horizontal: 11),
              decoration: BoxDecoration(
                color: active ? c.primary : (check ? c.dangerTint : c.surface),
                borderRadius: BorderRadius.circular(999),
                border: Border.all(color: active ? c.primary : (check ? c.dangerTint : c.border)),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (check) ...[
                    Icon(
                      Icons.error_rounded,
                      size: 14,
                      color: active ? c.onPrimary : c.dangerInk,
                      semanticLabel: '待核对',
                    ),
                    const SizedBox(width: 4),
                  ],
                  Text(
                    formatCents(d.amountCents, withSymbol: true),
                    style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w800,
                  color: active ? c.onPrimary : (d.skip ? c.text2 : color),
                  decoration: d.skip ? TextDecoration.lineThrough : null,
                ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  /// 点草稿里的图看大图。
  void _viewImages(List<int> indexes, int initial) {
    final valid = [for (final i in indexes) if (i >= 0 && i < _paths.length) i];
    if (valid.isEmpty) return;
    openViewerImages(
      context,
      images: [for (final i in valid) ViewerImage.file(_paths[i])],
      mediaStore: ref.read(mediaStoreProvider),
      initialIndex: initial,
    );
  }

  Widget _buildDraftCard(AppColors c, int i) {
    final d = _drafts[i];
    final single = _singleUi;
    final isRefund = d.type == 'refund';
    final totalImages = _paths.length;
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final typeColor = d.type == 'refund'
        ? c.warningInk
        : (d.type == 'income' ? c.successInk : c.pInk);
    final typeBg = d.type == 'refund'
        ? c.c3Tint
        : (d.type == 'income' ? c.successTint : c.primarySoft);
    final typeLabel = d.type == 'refund'
        ? '退款'
        : (d.type == 'income' ? '收入' : '支出');
    final heading = _draftHeading(d);
    final review = _reviewOf(d);

    return Container(
      key: ValueKey('ai-draft-$i'),
      margin: EdgeInsets.only(bottom: single ? 0 : 2),
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
      decoration: BoxDecoration(
        color: c.surface,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: c.border),
        boxShadow: c.shadow1,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              if (!single)
                Padding(
                  padding: const EdgeInsets.only(left: 2),
                  child: Text(
                    '第 ${i + 1} 条',
                    style: TextStyle(
                      fontSize: 10.5,
                      fontWeight: FontWeight.w800,
                      color: c.text2,
                    ),
                  ),
                ),
              const Spacer(),
              if (!single)
                GestureDetector(
                  key: ValueKey('ai-draft-delete-$i'),
                  behavior: HitTestBehavior.opaque,
                  onTap: () => _deleteDraft(i),
                  child: SizedBox(
                    width: 34,
                    height: 28,
                    child: Align(
                      alignment: Alignment.centerRight,
                      child: Icon(
                        Icons.delete_outline_rounded,
                        size: 18,
                        color: c.dangerInk,
                      ),
                    ),
                  ),
                )
              else
                const SizedBox(height: 28),
            ],
          ),
          const SizedBox(height: 2),
          Center(
            child: GestureDetector(
              key: ValueKey('ai-draft-type-$i'),
              behavior: HitTestBehavior.opaque,
              onTap: () => _editType(i),
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
                decoration: BoxDecoration(
                  color: typeBg,
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      typeLabel,
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w800,
                        color: typeColor,
                      ),
                    ),
                    const SizedBox(width: 2),
                    Icon(Icons.expand_more_rounded, size: 14, color: typeColor),
                  ],
                ),
              ),
            ),
          ),
          GestureDetector(
            key: ValueKey('ai-draft-amount-$i'),
            behavior: HitTestBehavior.opaque,
            onTap: () => _editAmount(i),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 2),
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(
                  formatCents(d.amountCents, withSymbol: true),
                  style: TextStyle(
                    fontSize: 32,
                    fontWeight: FontWeight.w800,
                    color: d.needsAmountConfirm ? c.dangerInk : c.text,
                    height: 1.2,
                    letterSpacing: -0.5,
                  ),
                ),
              ),
            ),
          ),
          if (d.discountCents > 0 && d.originalAmountCents > d.amountCents)
            Center(
              child: Padding(
                padding: const EdgeInsets.only(bottom: 4),
                child: Row(
                  key: ValueKey('ai-draft-discount-$i'),
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.local_offer_outlined, size: 12, color: c.pInk),
                    const SizedBox(width: 3),
                    Text(
                      '原价 ${formatCents(d.originalAmountCents, withSymbol: true)}',
                      style: TextStyle(
                        fontSize: 10,
                        fontWeight: FontWeight.w600,
                        color: c.text2,
                        decoration: TextDecoration.lineThrough,
                        decorationColor: c.text2,
                      ),
                    ),
                    const SizedBox(width: 5),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 5,
                        vertical: 1.5,
                      ),
                      decoration: BoxDecoration(
                        color: review?.discountDoubt ?? false ? c.warningTint : c.c4Tint,
                        borderRadius: BorderRadius.circular(999),
                      ),
                      child: Text(
                        '惠 ${formatCents(d.discountCents, withSymbol: true)}',
                        style: TextStyle(
                          fontSize: 9.5,
                          fontWeight: FontWeight.w800,
                          color: c.pInk,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          if (d.type == 'expense' && d.refundedCents > 0)
            RefundedChip(
              amountCents: d.amountCents,
              refundedCents: d.refundedCents,
              onChanged: (v) => setState(() => d.refundedCents = v),
            ),
          if (review != null)
            AmountReviewCard(
              key: ValueKey('ai-draft-review-$i'),
              review: review,
              confirmed: d.amountConfirmed,
              onConfirm: () => setState(() => d.amountConfirmed = true),
              onEdit: () => _editAmount(i),
              onOpenImage: (image) => _viewImages([image], 0),
            ),
          if (d.duplicate != null) _buildDuplicateBox(c, i, d),
          const SizedBox(height: 8),
          Container(
            decoration: BoxDecoration(
              color: c.surface2,
              borderRadius: BorderRadius.circular(14),
            ),
            child: Column(
              children: [
                if (!isRefund) ...[
                  _AiDraftFieldRow(
                    key: ValueKey('ai-draft-category-$i'),
                    icon: Icons.category_outlined,
                    label: '分类',
                    value: d.categoryPath ?? '选分类',
                    emphasize: d.categoryPath == null,
                    onTap: () => _editCategory(i),
                  ),
                  Divider(height: 1, indent: 33, endIndent: 10, color: c.border),
                  _AiDraftFieldRow(
                    key: ValueKey('ai-draft-account-$i'),
                    icon: Icons.account_balance_wallet_outlined,
                    label: '账户',
                    value: (d.accountName ?? '').trim().isEmpty
                        ? '选账户'
                        : d.accountName!,
                    emphasize: (d.accountName ?? '').trim().isEmpty,
                    onTap: () => _editAccount(i),
                  ),
                  Divider(height: 1, indent: 33, endIndent: 10, color: c.border),
                  _AiDraftFieldRow(
                    key: ValueKey('ai-draft-member-$i'),
                    icon: Icons.person_outline_rounded,
                    label: '成员',
                    value: (d.memberName ?? '').trim().isEmpty
                        ? '成员'
                        : d.memberName!,
                    emphasize: (d.memberName ?? '').trim().isEmpty,
                    onTap: () => _editMember(i),
                  ),
                  Divider(height: 1, indent: 33, endIndent: 10, color: c.border),
                ],
                _AiDraftFieldRow(
                  key: ValueKey('ai-draft-time-$i'),
                  icon: Icons.calendar_today_outlined,
                  label: '时间',
                  value: d.occurredAt == null ? '现在' : _shortTime(d.occurredAt!),
                  onTap: () => _editTime(i),
                ),
                if (!isRefund) ...[
                  Divider(height: 1, indent: 33, endIndent: 10, color: c.border),
                  GestureDetector(
                    key: ValueKey('ai-draft-tags-$i'),
                    behavior: HitTestBehavior.opaque,
                    onTap: () => _editTags(i),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 9,
                      ),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Padding(
                            padding: const EdgeInsets.only(top: 1),
                            child: Icon(
                              Icons.sell_outlined,
                              size: 16,
                              color: c.text2,
                            ),
                          ),
                          const SizedBox(width: 7),
                          Padding(
                            padding: const EdgeInsets.only(top: 1),
                            child: SizedBox(
                              width: 30,
                              child: Text(
                                '标签',
                                style: TextStyle(
                                  fontSize: 10.5,
                                  fontWeight: FontWeight.w700,
                                  color: c.text2,
                                ),
                              ),
                            ),
                          ),
                          Expanded(
                            child: Text(
                              d.tagNames.isEmpty
                                  ? '加标签'
                                  : d.tagNames.map(tagLabel).join(' '),
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w800,
                                color: d.tagNames.isEmpty ? c.text2 : c.pInk,
                                height: 1.35,
                              ),
                            ),
                          ),
                          const SizedBox(width: 4),
                          Padding(
                            padding: const EdgeInsets.only(top: 1),
                            child: Icon(
                              Icons.chevron_right_rounded,
                              size: 16,
                              color: c.text2,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
          if (!isRefund && _memoryOn && _rememberName(d).isNotEmpty)
            AiRememberRow(
              key: ValueKey('ai-draft-remember-$i'),
              name: _rememberName(d),
              as: [
                if (d.categoryPath != null) d.categoryPath!,
                if ((d.accountName ?? '').trim().isNotEmpty) d.accountName!,
              ].join(' · '),
              value: d.remember,
              onChanged: (v) => setState(() => d.remember = v),
            ),
          if (isRefund) ...[
            const SizedBox(height: 8),
            GestureDetector(
              key: ValueKey('ai-draft-refund-of-$i'),
              behavior: HitTestBehavior.opaque,
              onTap: () => _editRefundTarget(i),
              child: Container(
                width: double.infinity,
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 8,
                ),
                decoration: BoxDecoration(
                  color: c.surface2,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Row(
                  children: [
                    Icon(Icons.receipt_long_outlined, size: 15, color: c.text2),
                    const SizedBox(width: 7),
                    Expanded(
                      child: Text(
                        _refundTargetLabel(d),
                        style: TextStyle(
                          fontSize: 10.5,
                          fontWeight: FontWeight.w700,
                          color: c.pInk,
                        ),
                      ),
                    ),
                    Icon(
                      Icons.chevron_right_rounded,
                      size: 16,
                      color: c.text2,
                    ),
                  ],
                ),
              ),
            ),
          ],
          const SizedBox(height: 8),
          GestureDetector(
            key: ValueKey('ai-draft-note-$i'),
            behavior: HitTestBehavior.opaque,
            onTap: () => _editNote(i),
            child: Container(
              width: double.infinity,
              padding: const EdgeInsets.fromLTRB(10, 8, 10, 10),
              decoration: BoxDecoration(
                color: c.surface2,
                borderRadius: BorderRadius.circular(12),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(Icons.edit_outlined, size: 14, color: c.text2),
                      const SizedBox(width: 5),
                      Text(
                        '标题 / 备注',
                        style: TextStyle(
                          fontSize: 10.5,
                          fontWeight: FontWeight.w700,
                          color: c.text2,
                        ),
                      ),
                      const Spacer(),
                      Text(
                        '修改',
                        style: TextStyle(
                          fontSize: 10,
                          fontWeight: FontWeight.w800,
                          color: c.pInk,
                        ),
                      ),
                      Icon(
                        Icons.chevron_right_rounded,
                        size: 14,
                        color: c.pInk,
                      ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  Text(
                    heading,
                    style: TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w800,
                      color: c.text,
                    ),
                  ),
                  if (d.merchant.trim().isNotEmpty &&
                      d.merchant.trim() != heading) ...[
                    const SizedBox(height: 2),
                    Text(
                      d.merchant.trim(),
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                        color: c.text2,
                      ),
                    ),
                  ],
                  if (d.note.trim().isNotEmpty &&
                      d.note.trim() != heading) ...[
                    const SizedBox(height: 3),
                    Text(
                      d.note.trim(),
                      maxLines: 8,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                        color: c.text2,
                        height: 1.4,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
          const SizedBox(height: 8),
          if (d.imageIndexes.isEmpty)
            Text(
              '未分配图片（可在下方「未归类」里选进来）',
              style: TextStyle(fontSize: 10, color: c.text2),
            )
          else
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: Wrap(
                    spacing: 5,
                    runSpacing: 5,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      for (var pos = 0; pos < d.imageIndexes.length; pos++)
                        GestureDetector(
                          key: ValueKey('ai-draft-$i-img-$pos'),
                          onTap: () => _viewImages(d.imageIndexes, pos),
                          child: ClipRRect(
                          borderRadius: BorderRadius.circular(8),
                          child:
                              (d.imageIndexes[pos] >= 0 &&
                                  d.imageIndexes[pos] < totalImages)
                              ? Image.file(
                                  File(_paths[d.imageIndexes[pos]]),
                                  width: 48,
                                  height: 48,
                                  fit: BoxFit.cover,
                                  cacheWidth: (48 * dpr).ceil(),
                                  errorBuilder: (_, _, _) => Container(
                                    width: 48,
                                    height: 48,
                                    color: c.surface2,
                                  ),
                                )
                              : Container(
                                  width: 48,
                                  height: 48,
                                  color: c.surface2,
                                ),
                          ),
                        ),
                    ],
                  ),
                ),
                if (d.imageIndexes.length > 1) ...[
                  const SizedBox(width: 6),
                  GestureDetector(
                    key: ValueKey('ai-draft-order-$i'),
                    behavior: HitTestBehavior.opaque,
                    onTap: () => _orderImages(i),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 6,
                      ),
                      decoration: BoxDecoration(
                        color: c.primarySoft,
                        borderRadius: BorderRadius.circular(999),
                      ),
                      child: Text(
                        '⇅ 调整顺序',
                        style: TextStyle(
                          fontSize: 10,
                          fontWeight: FontWeight.w800,
                          color: c.pInk,
                        ),
                      ),
                    ),
                  ),
                ],
              ],
            ),
          if (!single) ...[
            const SizedBox(height: 2),
            Align(
              alignment: Alignment.centerLeft,
              child: GestureDetector(
                key: ValueKey('ai-draft-merge-$i'),
                behavior: HitTestBehavior.opaque,
                onTap: () => _mergeDraft(i),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 2,
                    vertical: 10,
                  ),
                  child: Text(
                    '合并到其他草稿…',
                    style: TextStyle(
                      fontSize: 10.5,
                      fontWeight: FontWeight.w800,
                      color: c.pInk,
                    ),
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildDuplicateBox(AppColors c, int i, AiDraftState d) => Padding(
      key: ValueKey('ai-dup-$i'),
    padding: const EdgeInsets.only(top: 6),
    child: DuplicateBills(
      matches: d.duplicates,
      onClosed: _refreshDuplicates,
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
                Text(
            '不保存',
                  style: TextStyle(
                    fontSize: 11.5, fontWeight: FontWeight.w700,
                    color: c.text2),
          ),
              Switch(
                key: ValueKey('ai-dup-skip-$i'),
                value: d.skip,
                materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                onChanged: (v) {
                  setState(() => d.skip = v);
                  _jobs.notifyChanged(widget.jobId);
                },
              ),
            ],
          ),
      ),
    );

  Widget _buildUnassigned(AppColors c) {
    final dpr = MediaQuery.devicePixelRatioOf(context);
    return Container(
      key: const ValueKey('ai-unassigned-section'),
      margin: const EdgeInsets.only(top: 2, bottom: 10),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: c.surface2,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: c.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '未归类图片（${_unassigned.length}）· 点图片放到某条草稿里',
            style: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w800,
              color: c.text,
            ),
          ),
          const SizedBox(height: 6),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final idx in _unassigned)
                GestureDetector(
                  key: ValueKey('ai-unassigned-$idx'),
                  behavior: HitTestBehavior.opaque,
                  onTap: () => _assignUnassigned(idx),
                  child: Stack(
                    children: [
                      ClipRRect(
                        borderRadius: BorderRadius.circular(9),
                        child: (idx >= 0 && idx < _paths.length)
                            ? Image.file(
                                File(_paths[idx]),
                                width: 54,
                                height: 54,
                                fit: BoxFit.cover,
                                cacheWidth: (54 * dpr).ceil(),
                                errorBuilder: (_, _, _) => Container(
                                  width: 54,
                                  height: 54,
                                  color: c.surface,
                                ),
                              )
                            : Container(
                                width: 54,
                                height: 54,
                                color: c.surface,
                              ),
                      ),
                      Positioned(
                        right: 2,
                        top: 2,
                        child: Container(
                          width: 16,
                          height: 16,
                          alignment: Alignment.center,
                          decoration: BoxDecoration(
                            color: c.glass,
                            shape: BoxShape.circle,
                            border: Border.all(color: c.border),
                          ),
                          child: Text(
                            '${idx + 1}',
                            style: TextStyle(
                              fontSize: 8,
                              fontWeight: FontWeight.w800,
                              color: c.text,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildSaveBar(AppColors c) {
    final readOnly = ref.watch(ledgerReadOnlyReasonProvider);
    final total = _paths.length;
    final allSkipped = _drafts.isNotEmpty && _drafts.every((d) => d.skip);
    final heldDrafts = _heldDrafts();
    final held = heldDrafts.length;
    final rest = _drafts.length - held;
    final originals = _originalsOf([
      for (final (i, d) in _drafts.indexed)
        if (!d.skip && !heldDrafts.contains(i)) i,
    ]).length;
    final assigned = _drafts.fold<int>(
      0,
      (sum, d) => sum + d.imageIndexes.length,
    );
    return SafeArea(
      top: false,
      child: Container(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
        decoration: BoxDecoration(
          color: c.surface,
          border: Border(top: BorderSide(color: c.border)),
          boxShadow: c.shadow1,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (originals > 0)
              CheckRow(
                '保存后把这 $originals 张截图移到相册回收站',
                key: const ValueKey('trash-originals'),
                value: _trashOriginals,
                onChanged: _saving ? null : (v) => setState(() => _trashOriginals = v),
              ),
            Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        _singleUi
                            ? '1 笔 · $assigned 张图' : '${_drafts.length} 笔 · $assigned/$total 张图',
                        key: const ValueKey('ai-save-summary'),
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w800,
                          color: c.text,
                        ),
                      ),
                      if (readOnly != null) ...[
                        const SizedBox(height: 2),
                        Text(
                          readOnly,
                          style: TextStyle(fontSize: 9.5, fontWeight: FontWeight.w700, color: c.warningInk),
                        ),
                      ],
                      if (allSkipped ||
                          held > 0 ||
                          _drafts.any((d) => d.skip) || _unassigned.isNotEmpty) ...[
                        const SizedBox(height: 2),
                        Text(
                          allSkipped
                              ? '都记过了'
                              : held > 0
                              ? (rest > 0 ? '$held 笔留在首页待核对' : '金额还没核对')
                              : _drafts.any((d) => d.skip)
                              ? '${_drafts.where((d) => d.skip).length} 笔重复，不保存'
                              : '${_unassigned.length} 张图未归类，不保存',
                          key: const ValueKey('ai-save-hint'),
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w600,
                            color: c.text2,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                const SizedBox(width: 10),
                FilledButton(
                  key: const ValueKey('ai-save-button'),
                  onPressed: _saving || rest == 0 || (readOnly != null && !allSkipped) ? null : _save,
                  child: Text(
                    _saving ? '保存中…' : allSkipped ? '完成'
                        : held == 0
                        ? '保存'
                        : rest > 0
                        ? '先存 $rest 笔'
                        : '先核对金额',
                    style: const TextStyle(fontWeight: FontWeight.w800),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _AiDraftFieldRow extends StatelessWidget {
  const _AiDraftFieldRow({
    super.key,
    required this.icon,
    required this.label,
    required this.value,
    required this.onTap,
    this.emphasize = false,
  });

  final IconData icon;
  final String label;
  final String value;
  final VoidCallback onTap;
  final bool emphasize;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
        child: Row(
          children: [
            Icon(icon, size: 16, color: c.text2),
            const SizedBox(width: 7),
            SizedBox(
              width: 30,
              child: Text(
                label,
                style: TextStyle(
                  fontSize: 10.5,
                  fontWeight: FontWeight.w700,
                  color: c.text2,
                ),
              ),
            ),
            Expanded(
              child: Text(
                value,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w800,
                  color: emphasize ? c.text2 : c.text,
                ),
              ),
            ),
            Icon(Icons.chevron_right_rounded, size: 16, color: c.text2),
          ],
        ),
      ),
    );
  }
}

class _NoteEditDialog extends StatefulWidget {
  const _NoteEditDialog({
    required this.title,
    required this.merchant,
    required this.note,
  });

  final String title;
  final String merchant;
  final String note;

  @override
  State<_NoteEditDialog> createState() => _NoteEditDialogState();
}

class _NoteEditDialogState extends State<_NoteEditDialog> {
  late final TextEditingController _titleCtrl = TextEditingController(
    text: widget.title,
  );
  late final TextEditingController _merchantCtrl = TextEditingController(
    text: widget.merchant,
  );
  late final TextEditingController _noteCtrl = TextEditingController(
    text: widget.note,
  );

  @override
  void dispose() {
    _titleCtrl.dispose();
    _merchantCtrl.dispose();
    _noteCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return AlertDialog(
      backgroundColor: c.surface,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
      title: Text(
        '编辑标题、商户与备注',
        style: TextStyle(
          fontSize: 15,
          fontWeight: FontWeight.w800,
          color: c.text,
        ),
      ),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              key: const ValueKey('ai-edit-title-field'),
              controller: _titleCtrl,
              maxLength: 20,
              style: TextStyle(fontSize: 13, color: c.text),
              decoration: const InputDecoration(
                labelText: '标题（简短，如：生椰拿铁）',
                counterText: '',
              ),
            ),
            const SizedBox(height: 8),
            TextField(
              key: const ValueKey('ai-edit-merchant-field'),
              controller: _merchantCtrl,
              style: TextStyle(fontSize: 13, color: c.text),
              decoration: const InputDecoration(labelText: '商户'),
            ),
            const SizedBox(height: 8),
            TextField(
              key: const ValueKey('ai-edit-note-field'),
              controller: _noteCtrl,
              minLines: 3,
              maxLines: 8,
              keyboardType: TextInputType.multiline,
              style: TextStyle(fontSize: 13, color: c.text, height: 1.4),
              decoration: const InputDecoration(labelText: '备注'),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text('取消', style: TextStyle(color: c.text2)),
        ),
        TextButton(
          key: const ValueKey('ai-edit-note-save'),
          onPressed: () => Navigator.of(context).pop((
            title: _titleCtrl.text,
            merchant: _merchantCtrl.text,
            note: _noteCtrl.text,
          )),
          child: Text(
            '保存',
            style: TextStyle(color: c.pInk, fontWeight: FontWeight.w800),
          ),
        ),
      ],
    );
  }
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
