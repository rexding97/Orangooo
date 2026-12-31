import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../ai/ai_channel.dart';
import '../../ai/ai_import_job.dart';
import '../../ai/ai_import_models.dart';
import '../../ai/ai_reflection.dart';
import '../../ai/ai_server.dart';
import '../../ai/bill_review.dart';
import '../../core/router/app_router.dart';
import '../../core/services/gallery_service.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_tints.dart';
import '../../core/theme/theme_controller.dart';
import '../../core/widgets/candy_widgets.dart';
import '../../data/providers.dart';
import '../add_bill/add_bill_page.dart';
import '../add_bill/widgets/amount_review_card.dart';
import '../ledgers/ledger_writable.dart';
import '../settings/ai_server_gate.dart';
import '../time/moment_editor.dart';
import 'ai_sent_sheet.dart';
import 'bill_review_page.dart';

enum _AiPhase { preparing, uploading, recognizing, result, error }

/// 记下以后的结果：条数 + 新建账单的发生时间（主页据此跳到对应月份）。
class AiImportSaveResult {
  const AiImportSaveResult({
    required this.count,
    required this.billDates,
    this.billIds = const [],
    this.skippedDuplicates = 0,
    this.held = 0,
    this.undo,
    this.canRetryUndo,
  });

  final int count;
  final List<DateTime> billDates;

  /// 本次新保存的账单 id（用于点通知直接跳到刚记的账单）。
  final List<int> billIds;

  /// 因疑似重复而没有保存的草稿条数。
  final int skippedDuplicates;

  /// 还没弄好、留在「待核对」里的条数。
  final int held;

  /// 多笔一起记的可以整批撤销，回到待核对。
  final Future<void> Function()? undo;
  final bool Function()? canRetryUndo;

  Future<void> undoWithFeedback(BuildContext context, {Future<void> Function()? onSuccess}) async {
    final action = undo;
    if (action == null || !context.mounted) return;
    ScaffoldMessenger.of(context).hideCurrentSnackBar();
    try {
      await action();
    } on ReviewUndoConflict catch (e) {
      if (context.mounted) showAppSnack(context, e.toString());
      return;
    } catch (_) {
      if (!context.mounted) return;
      final retry = canRetryUndo?.call() == true;
      showAppSnack(
        context,
        '没能撤销，请核对账单',
        actionLabel: '重试撤销',
        onAction: retry ? () => undoWithFeedback(context, onSuccess: onSuccess) : null,
      );
      return;
    }
    if (context.mounted) await onSuccess?.call();
  }
}

/// 识别本身在 [aiJobsProvider] 里后台进行，这个页面显示进度，识别好了转到核对：
/// 只有一笔的打开「记一笔」，其余的放进一张清单。
///
/// 识别中可以点「后台识别」先离开，识别好后从主页的任务条回来确认。
class AiImportPage extends ConsumerStatefulWidget {
  const AiImportPage({super.key, required int this.jobId});

  /// 把所有待核对的放在一起。
  const AiImportPage.pending({super.key}) : jobId = null;

  /// 打开这次识别；连着截的、还没打开看过的几次也一起放进来。
  final int? jobId;

  @override
  ConsumerState<AiImportPage> createState() => _AiImportPageState();
}

class _AiImportPageState extends ConsumerState<AiImportPage> {
  late final AiJobsController _jobs = ref.read(aiJobsProvider.notifier);

  /// 正在识别、或者只有一笔的那次。
  late int? _id = widget.jobId;
  AiJob? _job;
  bool _closing = false;

  /// 一起核对的几次识别；识别好了才定下来。
  List<AiJob> _group = const [];

  /// 单笔记账识别好后，直接打开预填好的「记一笔」页面确认保存。
  bool _handingOff = false;

  List<String> get _paths => _job?.imagePaths ?? const <String>[];
  String get _progressText => _job?.progressText ?? '';

  /// 一共只有一条非退款草稿时，用和单笔一样的「记一笔」页面确认。
  AiJob? get _single {
    final all = [for (final job in _group) for (final d in job.drafts ?? const <AiDraftState>[]) (job, d)];
    return all.length == 1 && all.single.$2.type != 'refund' ? all.single.$1 : null;
  }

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
    if (_id case final id?) {
      _job = _jobs.byId(id);
      _jobs.setViewing(id, true);
    } else {
      _setGroup([for (final job in ref.read(aiJobsProvider)) if (job.reviewable) job]);
    }
    // 上次没存下的再试一次；这会改任务状态，不能在建页面的途中做。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _jobs.retryUnsaved();
    });
  }

  void _setGroup(List<AiJob> group) {
    _group = group;
    for (final job in group) {
      _jobs.setViewing(job.id, true);
    }
    if (_single case final job?) {
      _job = job;
      _id = job.id;
    }
  }

  @override
  void dispose() {
    _jobs.leave({?_job, ..._group});
    super.dispose();
  }

  // ---------------------------------------------------------------------------
  // 识别流程（真正的识别在 AiJobsController 里后台进行）
  // ---------------------------------------------------------------------------

  /// 识别好了（或重新识别好了）就定下这次一起核对哪些。
  void _syncFromJob() {
    final job = _job;
    if (_group.isNotEmpty || job == null || !job.reviewable) return;
    _setGroup([
      for (final o in ref.read(aiJobsProvider))
        if (o == job || (o.reviewable && !o.parked && !o.viewing)) o,
    ]);
  }

  /// 重新识别；传 [mode] 表示用户改判了「是一笔还是多笔」。
  void _runRecognize([AiImportMode? mode]) {
    _group = const [];
    _jobs.retry(_job!.id, mode: mode);
  }

  void _cancel() {
    if (_closing) return;
    _closing = true;
    _jobs.discard(_job!.id);
    if (mounted) Navigator.of(context).pop();
  }

  /// 识别中先离开，识别继续在后台进行。
  void _runInBackground() {
    if (_closing) return;
    _closing = true;
    Navigator.of(context).pop();
  }

  /// 单笔：打开「记一笔」页面，内容和截图都填好，用户核对后点保存。
  Future<void> _handOffToAddBill() async {
    if (_handingOff || _closing || !mounted) return;
    _handingOff = true;
    final job = _single!;
    await ref.read(billReviewProvider)([job]).refresh();
    if (!mounted) return;
    final entry = ReviewEntry(job, job.drafts!.single);
    final d = entry.draft;
    int? savedId;
    Iterable<int> trash = const [];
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
            imagePaths: entry.imagePaths,
            originals: {
              for (final i in d.imageIndexes)
                if (i < _paths.length) _paths[i]: ?job.originals.elementAtOrNull(i),
            },
            duplicates: d.duplicates,
            unreadDrafts: job.zeroAmountDrafts,
            unreadImages: job.unreadNotice,
            // 有几笔已经先存下了就不能整批重来，会记重。
            canSplit: job.mode == AiImportMode.auto && _paths.length > 1 && job.savedBillIds.isEmpty,
            canKeep: true,
            amountReview: d.amountCheck == null
                ? null
                : AmountReview(check: d.amountCheck!, shots: d.amountShots, imagePaths: _paths),
            amountConfirmed: d.amountConfirmed,
            sentToAi: job.sent,
            draftId: d.id,
          ),
          onCreated: (id) => savedId = id,
          onTrash: (ids) => trash = ids,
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
      _jobs.park(job.id);
      Navigator.of(context).pop();
      return;
    }
    final id = savedId;
    if (id == null) {
      // 在记一笔页面选了「放弃」：这次识别结果不要了，在回收站里留三天。
      _jobs.discard(job.id);
      Navigator.of(context).pop();
      return;
    }
    _jobs.remove(job.id);
    final bill = await ref.read(billRepositoryProvider).getBill(id);
    // 留一份 AI 原始草稿：用户当场或以后改了哪里，每日总结能对比出来。
    try {
      await AiBillDraftRepository(
        ref.read(appDatabaseProvider),
      ).record(billId: id, draft: d.original);
    } catch (_) {}
    if (!mounted) return;
    final navigator = Navigator.of(context);
    final gallery = ref.read(galleryServiceProvider);
    final prefs = ref.read(sharedPreferencesProvider);
    navigator.pop(
      AiImportSaveResult(
        count: 1,
        billDates: [bill?.occurredAt ?? DateTime.now()],
        billIds: [id],
      ),
    );
    // 等这一页也关了再问：早了的话，关这一页时会把刚弹出来的说明关掉。
    unawaited(trashOriginals(gallery, navigator, prefs, trash));
  }

  void _onReviewSaved(ReviewSaved saved) {
    _closing = true;
    Navigator.of(context).pop(
      AiImportSaveResult(
        count: saved.count,
        billDates: saved.billDates,
        billIds: saved.billIds,
        skippedDuplicates: saved.skippedDuplicates,
        held: saved.held,
        undo: saved.count == 0 || !saved.canUndo ? null : saved.undo,
        canRetryUndo: () => saved.canUndo,
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // 界面
  // ---------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    ref.watch(aiJobsProvider);
    if (_id case final id?) _job = _jobs.byId(id);
    if (_job == null && _group.isEmpty && !_closing) {
      // 任务在别处被丢弃了。
      _closing = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) Navigator.of(context).maybePop();
      });
    }
    _syncFromJob();
    if (_group.isNotEmpty && _single == null && !_handingOff) {
      final only = _group.length == 1 ? _group.single : null;
      return BillReviewPage(
        jobs: _group,
        onSaved: _onReviewSaved,
        onRecognizeAsOne: only != null && only.savedBillIds.isEmpty && (only.drafts?.length ?? 0) > 1
            ? () {
                _job = only;
                _id = only.id;
                _runRecognize(AiImportMode.single);
              }
            : null,
      );
    }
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
                _AiPhase.result when _group.isNotEmpty => _buildHandOff(c),
                _AiPhase.result => _buildEmpty(c),
              },
            ),
          ],
        ),
      ),
    );
  }

  /// 单笔识别好了、正在转到「记一笔」页面。
  Widget _buildHandOff(AppColors c) {
    if (!_handingOff && !_closing) {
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

  /// 这几张图不是账单：带着它们去写一条时光。存好了这次识别就不留了，回到时光页。
  Future<void> _keepAsMoment() async {
    final job = _job;
    if (job == null) return;
    final saved = await Navigator.of(context).push<MomentSaved>(
      MaterialPageRoute(
        builder: (_) => MomentEditor(day: DateUtils.dateOnly(DateTime.now()), initialImages: job.imagePaths),
      ),
    );
    if (saved == null || !mounted) return;
    _jobs.remove(job.id);
    context.go('${AppRoutes.home}?tab=time');
  }

  /// 「收进时光」：只读的账本里不给。
  Widget? _keepButton(AppColors c, {required bool primary}) {
    if (_job == null || ref.watch(ledgerReadOnlyReasonProvider) != null) return null;
    const icon = Icon(Icons.auto_stories_rounded, size: 18);
    const label = Text('收进时光');
    return primary
        ? FilledButton.icon(key: const ValueKey('ai-keep-moment'), onPressed: _keepAsMoment, icon: icon, label: label)
        : OutlinedButton.icon(key: const ValueKey('ai-keep-moment'), onPressed: _keepAsMoment, icon: icon, label: label);
  }

  Widget _buildError(AppColors c) {
    // 图里一个字都没有，多半是生活照而不是截图。
    final photo = _errorCode == 'no_text' ? _keepButton(c, primary: true) : null;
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
            if (photo != null) ...[
              Text('如果这是生活照，可以直接收进时光。', textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 12, color: c.text2, height: 1.5)),
              const SizedBox(height: 8),
              photo,
              const SizedBox(height: 6),
              OutlinedButton(
                key: const ValueKey('ai-retry-button'),
                onPressed: _runRecognize,
                child: const Text('重试'),
              ),
            ] else if (const {'not_logged_in', 'unauthorized', 'needs_consent'}.contains(_errorCode))
              FilledButton(
                key: const ValueKey('ai-server-setup'),
                onPressed: () async {
                        final ready = await openAiServer(context, ref);
                        if (ready != null && mounted) _runRecognize();
                      },
                child: Text(_errorCode == 'needs_consent' ? '同意并继续' : '去登录账号'),
              )
            else if (isTrialEnded(_errorCode)) ...[
              FilledButton(
                key: const ValueKey('ai-trial-login'),
                onPressed: () async {
                        await context.push(AppRoutes.account);
                        if (mounted && ref.read(aiServerProvider).signedIn) _runRecognize();
                      },
                child: const Text('登录账号'),
              ),
              const SizedBox(height: 6),
              OutlinedButton(
                key: const ValueKey('ai-trial-own'),
                onPressed: () async {
                        await context.push(AppRoutes.settingsAiChannel);
                        if (mounted && ref.read(aiChannelSettingsProvider).customConfigured) _runRecognize();
                      },
                child: const Text('填自己的 AI'),
              ),
            ] else
              FilledButton(
                key: const ValueKey('ai-retry-button'),
                onPressed: _runRecognize,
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

  Widget _buildEmpty(AppColors c) {
    final unread = _job?.zeroAmountDrafts ?? 0;
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            unread > 0 ? '有 $unread 笔没认出金额' : '没认出账单',
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700, color: c.text2),
          ),
          if (_job?.unreadNotice case final n? when n.isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(32, 8, 32, 0),
              child: Text(
                n,
                key: const ValueKey('ai-unread-images'),
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 12, color: c.text2),
              ),
            ),
          const SizedBox(height: 14),
          if (unread == 0)
            if (_keepButton(c, primary: true) case final keep?) ...[
              Text('不是账单的话，可以收进时光。', style: TextStyle(fontSize: 12, color: c.text2)),
              const SizedBox(height: 8),
              keep,
              const SizedBox(height: 6),
            ],
          OutlinedButton.icon(
            key: const ValueKey('ai-empty-retry'),
            onPressed: _runRecognize,
            icon: const Icon(Icons.refresh_rounded, size: 18),
            label: const Text('重新识别'),
          ),
          if (_job?.sent case final sent? when sent.isNotEmpty)
            TextButton(
              key: const ValueKey('ai-view-sent'),
              onPressed: () => showAiSentSheet(context, sent),
              child: Text('识别文字', style: TextStyle(color: c.text2, fontWeight: FontWeight.w700)),
            ),
        ],
      ),
    );
  }
}
