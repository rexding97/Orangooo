import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../ai/ai_import_job.dart';
import '../../ai/bill_review.dart';
import '../../ai/brain/amount_check.dart';
import '../../core/icons/category_icon.dart';
import '../../core/services/gallery_service.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_tints.dart';
import '../../core/theme/theme_controller.dart';
import '../../core/utils/format.dart';
import '../../core/utils/money.dart';
import '../../core/widgets/account_picker_sheet.dart';
import '../../core/widgets/candy_widgets.dart';
import '../../core/widgets/option_sheet.dart';
import '../../core/widgets/tag_picker_sheet.dart';
import '../../data/database/app_database.dart';
import '../../data/database/tables.dart';
import '../../data/providers.dart';
import '../../data/repositories/models.dart';
import '../../data/repositories/moment_repository.dart';
import '../add_bill/add_bill_page.dart';
import '../add_bill/widgets/ai_remember_row.dart';
import '../add_bill/widgets/amount_review_card.dart';
import '../bill_detail/bill_peek_sheet.dart';
import '../categories/category_grid_picker.dart';
import '../home/widgets/bill_card.dart' show CategoryIconBox;
import '../image_viewer/fullscreen_image_viewer.dart';
import '../ledgers/ledger_widgets.dart';
import '../ledgers/ledger_writable.dart';
import '../time/moment_editor.dart';
import 'ai_sent_sheet.dart';
import 'refund_target_picker_page.dart';

/// 多笔核对：有疑问的放前面当场解决，没问题的默认勾好，一次记下。
class BillReviewPage extends ConsumerStatefulWidget {
  const BillReviewPage({super.key, required this.jobs, required this.onSaved, this.onRecognizeAsOne});

  final List<AiJob> jobs;

  /// 记下以后调用；页面由外面关。
  final ValueChanged<ReviewSaved> onSaved;

  /// 重新识别成一笔；只有一次识别、还没记过时才给。
  final VoidCallback? onRecognizeAsOne;

  @override
  ConsumerState<BillReviewPage> createState() => _BillReviewPageState();
}

class _BillReviewPageState extends ConsumerState<BillReviewPage> {
  late final BillReview _review = ref.read(billReviewProvider)(widget.jobs);

  /// 放在前面的几条。解决了也留在原处，免得在手指底下跳走。
  final Set<AiDraftState> _first = {};
  final Set<AiDraftState> _selected = {};
  bool _selecting = false;
  bool _ready = false;
  bool _saving = false;
  bool _closing = false;
  Map<int, Category> _categories = {};

  /// 用户点过「移到回收站」才有值，没点过按设置里的默认。
  bool? _trashOriginals;

  @override
  void initState() {
    super.initState();
    unawaited(_refresh());
  }

  Future<void> _refresh() async {
    final done = await _review.refresh();
    if (!mounted || !done) return;
    setState(() => _ready = true);
  }

  /// 有疑问的在前，顺序和页面上看到的一样。
  List<ReviewEntry> _ordered(List<ReviewEntry> all) {
    for (final e in all) {
      if (_review.needsLook(e)) _first.add(e.draft);
    }
    return [
      for (final e in all)
        if (_first.contains(e.draft)) e,
      for (final e in all)
        if (!_first.contains(e.draft)) e,
    ];
  }

  // ---------------------------------------------------------------------------
  // 改
  // ---------------------------------------------------------------------------

  /// 这一条其实不是账单：带着它的图去写一条时光。存好了这笔就不记账，其他几笔照常核对。
  Future<void> _keepAsMoment(ReviewEntry e) async {
    final saved = await Navigator.of(context).push<MomentSaved>(
      MaterialPageRoute(
        builder: (_) => MomentEditor(day: DateUtils.dateOnly(DateTime.now()), initialImages: e.imagePaths),
      ),
    );
    if (saved == null || !mounted) return;
    _setSkip([e], true);
    showAppSnack(context, saved.kind == MomentRepository.collect ? '已放进收藏，这笔不记账' : '已收进时光，这笔不记账');
  }

  void _setSkip(Iterable<ReviewEntry> list, bool skip) {
    _review.setSkip(list, skip);
    // 前面那条不记了，后面像它的那条就该记了。
    unawaited(_refresh());
  }

  Future<void> _pickAmount(ReviewEntry e, int cents) async {
    _review.edit(() => e.draft.setAmount(cents));
    await _refresh();
  }

  Future<void> _pickCategory(List<ReviewEntry> list) async {
    final all = await ref.read(categoryRepositoryProvider).getCategories();
    if (!mounted) return;
    final bills = [
      for (final e in list)
        if (!e.isRefund) e,
    ];
    if (bills.isEmpty) return showAppSnack(context, '退款跟着原来那笔，不用选分类');
    final income = bills.every((e) => e.draft.type == 'income');
    final picked = await showCategoryPickSheet(
      context,
      title: bills.length == 1 ? '「${bills.single.title}」算哪一类' : '把 ${bills.length} 笔改到分类',
      categories: all,
      kind: income ? CategoryKind.income : CategoryKind.expense,
      allowKindSwitch: bills.any((e) => e.draft.type == 'income') && !income,
      keyPrefix: 'review-category',
    );
    if (picked == null || !mounted) return;
    final undo = _review.snapshot();
    final n = _review.setCategory(bills, picked, categoryPathName(picked, all).replaceAll(' / ', '/'));
    if (_selecting) _doneSelecting('已把 $n 笔改成「${picked.name}」', undo);
  }

  Future<void> _pickAccount() async {
    final list = _picked;
    final accounts = await ref.read(accountRepositoryProvider).getAccounts(includeArchived: false);
    if (!mounted) return;
    if (accounts.isEmpty) return showAppSnack(context, '还没有账户');
    final id = await showAccountPicker(
      context,
      title: '把 ${list.length} 笔改到账户',
      accounts: accounts,
      keyPrefix: 'review-account-',
    );
    if (id == null || !mounted) return;
    final account = accounts.firstWhere((a) => a.id == id);
    final undo = _review.snapshot();
    _review.setAccount(list, account);
    _doneSelecting('已把 ${list.length} 笔改到「${account.name}」', undo);
  }

  Future<void> _pickTags() async {
    final list = _picked;
    final tags = ref.read(tagsProvider).value ?? const <Tag>[];
    if (tags.isEmpty) return showAppSnack(context, '还没有标签');
    final ids = await showTagPickerSheet(
      context,
      initialSelected: const {},
      keyPrefix: 'review-tag',
      confirmKey: 'review-tag-confirm',
      title: '给 ${list.length} 笔加标签',
      confirmLabel: '加上',
      allowEmptyConfirm: false,
    );
    if (ids == null || ids.isEmpty || !mounted) return;
    final undo = _review.snapshot();
    _review.addTags(list, tags.where((t) => ids.contains(t.id)));
    _doneSelecting('已给 ${list.length} 笔加上标签', undo);
  }

  Future<void> _merge() async {
    final list = _picked;
    if (list.length < 2) return showAppSnack(context, '至少选两笔');
    if (!BillReview.canMerge(list)) return showAppSnack(context, '收入和支出不能合成一笔');
    final amounts = BillReview.mergeAmounts(list);
    final amount = amounts.length == 1
        ? amounts.single
        : await showOptionSheet<({int cents, bool sum})>(
            context,
            title: '合成一笔，金额用哪个？',
            options: amounts.reversed.toList(),
            keyOf: (a) => 'review-merge-${a.sum ? 'sum' : a.cents}',
            labelOf: (a) => formatCents(a.cents, withSymbol: true),
            subtitleOf: (a) => a.sum
                ? '加起来'
                : {
                    for (final e in list)
                      if (e.draft.amountCents == a.cents) e.title,
                  }.join('、'),
          );
    if (amount == null || !mounted) return;
    final undo = _review.snapshot();
    try {
      final merged = await _review.merge(list, amount);
      if (mounted) _doneSelecting('已合成一笔「${merged.title}」', undo);
    } catch (e) {
      undo();
      if (mounted) showAppSnack(context, '没合成：$e');
    }
  }

  void _dropSelected() {
    final list = _picked;
    final undo = _review.snapshot();
    _setSkip(list, true);
    _doneSelecting('这 ${list.length} 笔不记了', undo);
  }

  List<ReviewEntry> get _picked => [
    for (final e in _review.entries)
      if (_selected.contains(e.draft)) e,
  ];

  void _doneSelecting(String text, void Function() undo) {
    setState(() {
      _selecting = false;
      _selected.clear();
      _ready = true;
    });
    showAppSnack(
      context,
      text,
      actionLabel: '撤销',
      onAction: () {
        if (!mounted) return;
        ScaffoldMessenger.of(context).hideCurrentSnackBar();
        undo();
        unawaited(_refresh());
      },
    );
  }

  Future<RefundPick?> _askRefundTarget(ReviewEntry e, {required bool canSkip}) => Navigator.of(context).push(
    MaterialPageRoute<RefundPick>(
      builder: (_) => RefundTargetPickerPage(
        amountCents: e.draft.amountCents,
        title: e.title,
        merchant: e.draft.merchant,
        occurredAt: e.draft.occurredAt,
        canSkip: canSkip,
        pending: [
          for (final o in _review.entries)
            if (o.draft.type == 'expense' &&
                o.draft != e.draft &&
                !o.draft.skip &&
                o.draft.amountCents - o.draft.refundedCents >= e.draft.amountCents)
              o,
        ],
      ),
    ),
  );

  void _setRefundTarget(ReviewEntry e, {AiDraftState? draft, int? billId}) {
    _review.edit(() {
      e.draft
        ..refundTo = draft
        ..refundBillId = billId;
    });
    unawaited(_refresh());
  }

  Future<void> _pickRefundTarget(ReviewEntry e) async {
    final picked = await _askRefundTarget(e, canSkip: true);
    if (picked == null || !mounted) return;
    if (picked.draft == null && picked.billId == null) return _setSkip([e], true);
    _setRefundTarget(e, draft: picked.draft, billId: picked.billId);
  }

  Future<void> _assign(AiJob job, int image) async {
    final picked = await showOptionSheet<AiDraftState>(
      context,
      title: '这张图放到哪一笔？',
      options: job.drafts!,
      keyOf: (d) => 'review-assign-${job.drafts!.indexOf(d)}',
      labelOf: (d) => ReviewEntry(job, d).title,
      subtitleOf: (d) => formatCents(d.amountCents, withSymbol: true),
    );
    if (picked == null || !mounted) return;
    _review.edit(() {
      job.unassigned!.remove(image);
      picked.imageIndexes = [...picked.imageIndexes, image];
    });
    await _refresh();
  }

  Future<void> _open(List<ReviewEntry> order, int index) async {
    ScaffoldMessenger.of(context).hideCurrentSnackBar();
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => _DraftEditor(
          review: _review,
          order: order,
          index: index,
          onPickRefund: (e) => _askRefundTarget(e, canSkip: false),
        ),
      ),
    );
    if (mounted) await _refresh();
  }

  void _viewImages(List<String> paths, [int initial = 0]) {
    if (paths.isEmpty) return;
    openViewerImages(
      context,
      images: [for (final path in paths) ViewerImage.file(path)],
      mediaStore: ref.read(mediaStoreProvider),
      initialIndex: initial,
    );
  }

  Future<void> _peek(AiDraftState d) async {
    await showBillPeek(context, [for (final m in d.duplicates) m.billId]);
    // 可能在里面把账单改了或删了。
    if (mounted) await _refresh();
  }

  // ---------------------------------------------------------------------------
  // 记
  // ---------------------------------------------------------------------------

  Future<void> _save() async {
    if (_saving) return;
    setState(() => _saving = true);
    try {
      final saved = await _review.save();
      if (!mounted) return;
      _closing = true;
      final gallery = ref.read(galleryServiceProvider);
      final navigator = Navigator.of(context);
      final prefs = ref.read(sharedPreferencesProvider);
      final trash = TrashOriginals.pick(prefs, saved.originals, _trashOriginals);
      widget.onSaved(saved);
      unawaited(trashOriginals(gallery, navigator, prefs, trash));
    } catch (e) {
      if (!mounted) return;
      setState(() => _saving = false);
      showAppSnack(context, BillReview.errorText(e));
    }
  }

  Future<void> _showMenu() async {
    final sent = [for (final job in widget.jobs) ...job.sent];
    final options = [
      ('select', '选几笔一起改', Icons.checklist_rounded),
      if (widget.onRecognizeAsOne != null) ('one', '重新识别成一笔', Icons.merge_rounded),
      if (sent.isNotEmpty) ('sent', '识别文字', Icons.notes_rounded),
      ('drop', '全都不要', Icons.delete_outline_rounded),
    ];
    final picked = await showOptionSheet<(String, String, IconData)>(
      context,
      title: '核对 ${_review.entries.length} 笔',
      options: options,
      keyOf: (o) => 'review-menu-${o.$1}',
      labelOf: (o) => o.$2,
      leadingOf: (o, c) => Icon(o.$3, size: 20, color: o.$1 == 'drop' ? c.dangerInk : c.text2),
    );
    if (picked == null || !mounted) return;
    switch (picked.$1) {
      case 'select':
        setState(() => _selecting = true);
      case 'one':
        widget.onRecognizeAsOne!();
      case 'sent':
        await showAiSentSheet(context, sent);
      case 'drop':
        await _dropAll();
    }
  }

  Future<void> _dropAll() async {
    final c = context.colors;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: c.surface,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: Text(
          '这 ${_review.entries.length} 笔都不要了？',
          style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800, color: c.text),
        ),
        content: Text('还没记到账本里。丢掉后在回收站里留三天，可以找回来；过后就要重新截图识别。', style: TextStyle(fontSize: 13, color: c.text2)),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text('留着', style: TextStyle(color: c.text2)),
          ),
          TextButton(
            key: const ValueKey('review-drop-confirm'),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text('都不要', style: TextStyle(color: c.dangerInk, fontWeight: FontWeight.w800)),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    _closing = true;
    final jobs = ref.read(aiJobsProvider.notifier);
    final navigator = Navigator.of(context);
    for (final job in widget.jobs) {
      jobs.discard(job.id);
    }
    navigator.pop();
  }

  // ---------------------------------------------------------------------------
  // 界面
  // ---------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    ref.watch(aiJobsProvider);
    _categories = {for (final x in ref.watch(categoriesProvider).value ?? const <Category>[]) x.id: x};
    final all = _review.entries;
    if (all.isEmpty && !_closing) {
      // 在别处处理完了。
      _closing = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) Navigator.of(context).maybePop();
      });
    }
    final order = _ready ? _ordered(all) : all;
    final first = order.where((e) => _first.contains(e.draft)).toList();
    final rest = order.skip(first.length).toList();
    final page = Scaffold(
      backgroundColor: c.bg,
      body: SafeArea(
        bottom: false,
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14),
              child: SizedBox(height: 46, child: _selecting ? _selectionHeader(c, all) : _header(c, all.length)),
            ),
            Expanded(
              child: !_ready
                  ? Center(child: CircularProgressIndicator(strokeWidth: 3, color: c.primary))
                  : ListView(
                      key: const ValueKey('review-list'),
                      padding: const EdgeInsets.fromLTRB(16, 0, 16, 20),
                      children: _selecting
                          ? [
                              const SizedBox(height: 4),
                              _group(c, [for (final e in order) _row(c, e, order)]),
                            ]
                          : [
                              if (widget.jobs.any((job) => job.draftUnsaved))
                                const Padding(
                                  padding: EdgeInsets.only(bottom: 8),
                                  child: NoticeBox(aiDraftUnsavedNotice, tone: NoticeTone.warning),
                                ),
                              _summary(c, all),
                              if (_unread case final n when n > 0)
                                Padding(
                                  padding: const EdgeInsets.only(top: 8),
                                  child: NoticeBox(
                                    '还有 $n 笔没认出金额',
                                    key: const ValueKey('ai-unread-amounts'),
                                    tone: NoticeTone.warning,
                                  ),
                                ),
                              for (final job in widget.jobs)
                                if (job.unreadNotice case final n when n.isNotEmpty)
                                  Padding(
                                    padding: const EdgeInsets.only(top: 8),
                                    child: NoticeBox(n, key: ValueKey('ai-unread-images-${job.id}'), tone: NoticeTone.warning),
                                  ),
                              if (first.isNotEmpty) _sectionTitle(c, '先看这 ${first.length} 笔'),
                              for (final e in first)
                                Padding(
                                  padding: const EdgeInsets.only(bottom: 10),
                                  child: _problemCard(c, e, order),
                                ),
                              if (rest.isNotEmpty) ...[
                                _sectionTitle(
                                  c,
                                  first.isEmpty ? '都没问题' : '这 ${rest.length} 笔没问题',
                                  '点一笔可以改',
                                ),
                                _group(c, [for (final e in rest) _row(c, e, order)]),
                              ],
                              for (final job in widget.jobs)
                                if (all.any((e) => e.job == job) && (job.unassigned?.isNotEmpty ?? false))
                                  _unassigned(c, job),
                            ],
                    ),
            ),
          ],
        ),
      ),
      bottomNavigationBar: !_ready ? null : (_selecting ? _selectionBar(c) : _saveBar(c, all)),
    );
    return PopScope<Object?>(
      canPop: !_selecting && !_saving,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _selecting) _stopSelecting();
      },
      child: page,
    );
  }

  int get _unread => widget.jobs.fold(0, (sum, job) => sum + job.zeroAmountDrafts);

  void _stopSelecting() => setState(() {
    _selecting = false;
    _selected.clear();
  });

  Widget _header(AppColors c, int count) => Row(
    children: [
      CandyIconButton(
        key: const ValueKey('ai-close-button'),
        icon: Icons.chevron_left_rounded,
        tooltip: '返回',
        onTap: _saving ? null : () => Navigator.of(context).pop(),
      ),
      Expanded(
        child: Center(
          child: Text(
            '核对 $count 笔',
            key: const ValueKey('ai-result-heading'),
            style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800, color: c.text),
          ),
        ),
      ),
      CandyIconButton(
        key: const ValueKey('review-menu'),
        icon: Icons.more_horiz_rounded,
        tooltip: '更多',
        onTap: _saving ? null : _showMenu,
      ),
    ],
  );

  Widget _selectionHeader(AppColors c, List<ReviewEntry> all) {
    final everything = all.every((e) => _selected.contains(e.draft));
    Widget link(String key, String text, Color color, VoidCallback onTap) => TextButton(
      key: ValueKey(key),
      onPressed: onTap,
      child: Text(text, style: TextStyle(fontSize: 14, fontWeight: FontWeight.w800, color: color)),
    );
    return Row(
      children: [
        link('review-select-cancel', '取消', c.text2, _stopSelecting),
        Expanded(
          child: Center(
            child: Text(
              '已选 ${_selected.length} 笔',
              style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800, color: c.text),
            ),
          ),
        ),
        link('review-select-all', everything ? '全不选' : '全选', c.pInk, () {
          setState(() => everything ? _selected.clear() : _selected.addAll([for (final e in all) e.draft]));
        }),
      ],
    );
  }

  Widget _summary(AppColors c, List<ReviewEntry> all) {
    int total(String type) =>
        all.where((e) => e.draft.type == type && !e.draft.skip).fold(0, (sum, e) => sum + e.draft.amountCents);
    final images = [for (final job in widget.jobs) if (all.any((e) => e.job == job)) ...job.imagePaths];
    final shown = images.length > 3 ? 2 : images.length;
    const width = 28.0, height = 36.0;
    return Row(
      children: [
        Expanded(
          child: Wrap(
            spacing: 12,
            runSpacing: 2,
            children: [
              for (final (type, label) in const [('expense', '支出'), ('income', '收入'), ('refund', '退款')])
                if (total(type) case final cents when cents > 0)
                  Text.rich(
                    key: ValueKey('review-total-$type'),
                    TextSpan(
                      text: '$label ',
                      children: [
                        TextSpan(
                          text: formatCents(cents, withSymbol: true),
                          style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: c.text),
                        ),
                      ],
                    ),
                    style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: c.text2),
                  ),
            ],
          ),
        ),
        if (images.isNotEmpty)
          Semantics(
            button: true,
            label: '看这 ${images.length} 张截图',
            child: GestureDetector(
              key: const ValueKey('review-shots'),
              behavior: HitTestBehavior.opaque,
              onTap: () => _viewImages(images),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(12, 6, 0, 6),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (final path in images.take(shown))
                      Padding(
                        padding: const EdgeInsets.only(left: 4),
                        child: _thumb(c, path, width, height),
                      ),
                    if (images.length > shown)
                      Container(
                        width: width,
                        height: height,
                        margin: const EdgeInsets.only(left: 4),
                        alignment: Alignment.center,
                        decoration: BoxDecoration(color: c.surface2, borderRadius: BorderRadius.circular(8)),
                        child: Text(
                          '+${images.length - shown}',
                          style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w800, color: c.text2),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
      ],
    );
  }

  Widget _thumb(AppColors c, String path, double width, double height) => Container(
    width: width,
    height: height,
    foregroundDecoration: BoxDecoration(
      borderRadius: BorderRadius.circular(8),
      border: Border.all(color: c.border),
    ),
    child: ClipRRect(
      borderRadius: BorderRadius.circular(8),
      child: Image.file(
        File(path),
        cacheWidth: (width * MediaQuery.devicePixelRatioOf(context)).ceil(),
        fit: BoxFit.cover,
        alignment: Alignment.topCenter,
        errorBuilder: (_, _, _) => ColoredBox(color: c.surface2),
      ),
    ),
  );

  Widget _sectionTitle(AppColors c, String title, [String hint = '']) => Padding(
    padding: const EdgeInsets.fromLTRB(2, 14, 2, 8),
    child: Text.rich(
      TextSpan(
        text: title,
        children: [
          if (hint.isNotEmpty)
            TextSpan(
              text: '  $hint',
              style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: c.text2),
            ),
        ],
      ),
      style: TextStyle(fontSize: 14, fontWeight: FontWeight.w800, color: c.text),
    ),
  );

  /// 几行放在一张卡里，中间细线隔开。
  Widget _group(AppColors c, List<Widget> rows) => Container(
    decoration: BoxDecoration(borderRadius: BorderRadius.circular(18), boxShadow: c.shadow1),
    child: Material(
      color: c.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(18),
        side: BorderSide(color: c.border),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        children: [
          for (final (i, row) in rows.indexed) ...[
            if (i > 0) Divider(height: 1, thickness: 1, indent: _selecting ? 0 : 48, color: c.border),
            row,
          ],
        ],
      ),
    ),
  );

  String _id(ReviewEntry e) => '${e.job.id}-${e.job.drafts!.indexOf(e.draft)}';

  static String _day(DateTime? at) => at == null ? '没认出时间' : '${at.month}月${at.day}日';

  String _subtitle(ReviewEntry e) {
    final d = e.draft;
    if (e.isRefund) {
      final target = _review.refundTargetOf(e);
      return [target == null ? '退款' : '退到「${target.title}」', _day(d.occurredAt)].join(' · ');
    }
    return [
      if (d.occurredAt case final at?) '${_day(at)} ${timeLabel(at)}' else _day(null),
      ?_categories[d.categoryId]?.name ?? d.categoryPath?.split('/').last,
      if (d.refundedCents > 0) '已退 ${formatCents(d.refundedCents, withSymbol: true)}',
      if (d.accountName?.isNotEmpty ?? false) d.accountName!,
    ].join(' · ');
  }

  Widget _content(AppColors c, ReviewEntry e, {String? note}) {
    final d = e.draft;
    final skip = d.skip && !_selecting;
    final plus = d.type != 'expense';
    return Row(
      children: [
        Opacity(
          opacity: skip ? 0.55 : 1,
          child: e.isRefund
              ? const CategoryIcon(iconRef: 'refund', size: 36)
              : CategoryIconBox(category: _categories[d.categoryId], size: 36),
        ),
        const SizedBox(width: 11),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                e.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: skip ? c.text2 : c.text),
              ),
              const SizedBox(height: 2),
              Text(
                _subtitle(e),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: c.text2),
              ),
              if (note != null)
                Padding(
                  padding: const EdgeInsets.only(top: 2),
                  child: Text(
                    note,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: c.warningInk),
                  ),
                ),
            ],
          ),
        ),
        const SizedBox(width: 8),
        ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 118),
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(
              '${plus ? '+' : '-'}${formatCents(d.amountCents, withSymbol: true)}',
              style: TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.w800,
                letterSpacing: -0.2,
                color: skip ? c.text2 : (plus ? c.successInk : c.text),
                decoration: skip ? TextDecoration.lineThrough : null,
                decorationColor: c.text2,
              ),
            ),
          ),
        ),
      ],
    );
  }

  /// 不拦着保存、但值得看一眼的。
  String? _note(ReviewEntry e) {
    final d = e.draft;
    if (d.skip) return null;
    final to = e.isRefund ? _review.refundTargetOf(e)?.draft : null;
    if (to != null) {
      final target = _review.entries.firstWhere((o) => o.draft == to);
      if (_review.isHeld(target)) return '等「${target.title}」弄好再一起记';
    }
    if (!d.amountConfirmed) {
      if (d.amountCheck?.issues.firstOrNull case final issue?) return issue.message;
    }
    return switch (d.duplicate) {
      final m? when !m.strong => '${m.reason}：${m.title}',
      _ => null,
    };
  }

  Widget _row(AppColors c, ReviewEntry e, List<ReviewEntry> order) {
    final on = _selecting ? _selected.contains(e.draft) : !e.draft.skip;
    void toggle() => _selecting
        ? setState(() => _selected.remove(e.draft) || _selected.add(e.draft))
        : _setSkip([e], on);
    return Material(
      color: _selecting && on ? c.primarySoft : Colors.transparent,
      child: InkWell(
        key: ValueKey('review-row-${_id(e)}'),
        onTap: _saving ? null : (_selecting ? toggle : () => _open(order, order.indexOf(e))),
        onLongPress: _selecting || _saving ? null : () => _startSelecting(e),
        child: Row(
          children: [
            Semantics(
              checked: on,
              label: _selecting ? '选中${e.title}' : '记下${e.title}',
              child: InkResponse(
                key: ValueKey('review-check-${_id(e)}'),
                radius: 24,
                onTap: _saving ? null : toggle,
                child: SizedBox(
                  width: 48,
                  height: 60,
                  child: Icon(
                    on ? Icons.check_circle_rounded : Icons.radio_button_unchecked_rounded,
                    size: 23,
                    color: on ? c.primary : c.text2.withValues(alpha: 0.6),
                  ),
                ),
              ),
            ),
            Expanded(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(0, 10, 13, 10),
                child: _content(c, e, note: _selecting ? null : _note(e)),
              ),
            ),
          ],
        ),
      ),
    );
  }

  void _startSelecting(ReviewEntry e) => setState(() {
    _selecting = true;
    _selected
      ..clear()
      ..add(e.draft);
  });

  /// 有疑问的一笔：上面还是账单，下面直接把疑问解决掉。
  Widget _problemCard(AppColors c, ReviewEntry e, List<ReviewEntry> order) {
    final d = e.draft;
    final issue = _review.issueOf(e);
    final recorded = (d.duplicate?.strong ?? false) || d.twin != null;
    final blocks = [
      if (recorded) _recorded(c, e),
      if (d.skip && !recorded)
        _line(c, Icons.block_rounded, '这笔不记', c.text2, _link(c, 'review-keep-${_id(e)}', '还是记', () => _setSkip([e], false))),
      if (!d.skip) ...[
        if (issue == null && d.amountConfirmed && d.amountCheck?.level == AmountCheckLevel.block)
          _line(c, Icons.check_circle_rounded, '金额核对过了', c.successInk),
        if (issue == null && !d.amountConfirmed)
          if (d.amountCheck?.notBill case final doubt?)
            _line(c, Icons.info_outline_rounded, doubt.message, c.warningInk, Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                // 有图才谈得上收进时光；只有文字的草稿没东西可收。
                if (e.imagePaths.isNotEmpty)
                  _link(c, 'review-keep-moment-${_id(e)}', '收进时光', () => _keepAsMoment(e)),
                _skipLink(c, e),
              ],
            )),
        ?switch (issue) {
          ReviewIssue.amount => _amountIssue(c, e, order),
          ReviewIssue.category => _categoryIssue(c, e),
          ReviewIssue.refundTarget => _refundIssue(c, e),
          ReviewIssue.refundTooMuch => _refundTooMuch(c, e, order),
          null => null,
        },
      ],
    ];
    final open = issue != null && !d.skip;
    return Container(
      decoration: BoxDecoration(borderRadius: BorderRadius.circular(20), boxShadow: c.shadow1),
      child: Material(
        color: c.surface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(20),
          side: BorderSide(color: open ? c.danger.withValues(alpha: 0.4) : c.border),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: ValueKey('review-row-${_id(e)}'),
          onTap: _saving ? null : () => _open(order, order.indexOf(e)),
          onLongPress: _saving ? null : () => _startSelecting(e),
          child: Padding(
            padding: const EdgeInsets.all(13),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _content(c, e, note: open || (!d.skip && d.amountCheck?.notBill != null) ? null : _note(e)),
                for (final b in blocks) Padding(padding: const EdgeInsets.only(top: 10), child: b),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _line(AppColors c, IconData icon, String text, Color ink, [Widget? trailing]) => Row(
    children: [
      const SizedBox(width: 2),
      Icon(icon, size: 17, color: ink),
      const SizedBox(width: 6),
      Expanded(
        child: Text(text, style: TextStyle(fontSize: 13, fontWeight: FontWeight.w800, color: ink)),
      ),
      ?trailing,
    ],
  );

  Widget _link(AppColors c, String key, String text, VoidCallback onTap) => InkWell(
    key: ValueKey(key),
    borderRadius: BorderRadius.circular(8),
    onTap: _saving ? null : onTap,
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
      child: Text(text, style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w800, color: c.pInk)),
    ),
  );

  Widget _skipLink(AppColors c, ReviewEntry e) => _link(c, 'review-skip-${_id(e)}', '不记这笔', () => _setSkip([e], true));

  Widget _button(AppColors c, String key, String text, VoidCallback onTap) => OutlinedButton(
    key: ValueKey(key),
    style: OutlinedButton.styleFrom(backgroundColor: c.surface, foregroundColor: c.text),
    onPressed: _saving ? null : onTap,
    child: Text(text, style: const TextStyle(fontWeight: FontWeight.w800)),
  );

  Widget _amountIssue(AppColors c, ReviewEntry e, List<ReviewEntry> order) {
    final d = e.draft;
    final check = d.amountCheck;
    if (d.amountCents <= 0 || check == null) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _line(c, Icons.error_outline_rounded, '没认出金额', c.dangerInk, _skipLink(c, e)),
          const SizedBox(height: 8),
          _button(c, 'review-amount-${_id(e)}', '填金额', () => _open(order, order.indexOf(e))),
        ],
      );
    }
    return AmountReviewBody(
      review: AmountReview(check: check, shots: d.amountShots, imagePaths: e.job.imagePaths),
      amountCents: d.amountCents,
      onPick: (cents) => _pickAmount(e, cents),
      onEdit: () => _open(order, order.indexOf(e)),
      onOpenImage: (i) => _viewImages([e.job.imagePaths[i]]),
      trailing: _skipLink(c, e),
    );
  }

  Widget _categoryIssue(AppColors c, ReviewEntry e) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      _line(c, Icons.category_outlined, '没认出是哪一类', c.dangerInk, _skipLink(c, e)),
      const SizedBox(height: 8),
      _button(c, 'review-category-${_id(e)}', '选分类', () => _pickCategory([e])),
    ],
  );

  Widget _refundIssue(AppColors c, ReviewEntry e) {
    final likely = _review.likelyTargets(e);
    final pending = likely.pending.take(3).toList();
    final bills = likely.bills.take(3 - pending.length).toList();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _line(c, Icons.keyboard_return_rounded, '退的是哪一笔？', c.dangerInk, _skipLink(c, e)),
        const SizedBox(height: 8),
        for (final o in pending)
          _billRow(
            c,
            'review-refund-to-${_id(o)}',
            '${o.title} · ${_day(o.draft.occurredAt)}',
            o.draft.amountCents,
            () => _setRefundTarget(e, draft: o.draft),
          ),
        for (final b in bills)
          _billRow(
            c,
            'review-refund-bill-${b.bill.id}',
            '${billDisplayTitle(b.bill, b.category)} · ${_day(b.bill.occurredAt)}',
            b.bill.amount,
            () => _setRefundTarget(e, billId: b.bill.id),
          ),
        _button(
          c,
          'review-refund-other-${_id(e)}',
          pending.isEmpty && bills.isEmpty ? '找原来那笔' : '都不是，找别的',
          () => _pickRefundTarget(e),
        ),
      ],
    );
  }

  Widget _refundTooMuch(AppColors c, ReviewEntry e, List<ReviewEntry> order) {
    final target = _review.refundTargetOf(e)!;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _line(
          c,
          Icons.error_outline_rounded,
          target.leftCents <= 0
              ? '「${target.title}」已经退完了'
              : '「${target.title}」最多还能退 ${formatCents(target.leftCents, withSymbol: true)}',
          c.dangerInk,
          _skipLink(c, e),
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            Expanded(child: _button(c, 'review-refund-other-${_id(e)}', '换一笔', () => _pickRefundTarget(e))),
            const SizedBox(width: 8),
            Expanded(child: _button(c, 'review-amount-${_id(e)}', '改金额', () => _open(order, order.indexOf(e)))),
          ],
        ),
      ],
    );
  }

  Widget _billRow(AppColors c, String key, String text, int cents, VoidCallback onTap) => Padding(
    padding: const EdgeInsets.only(bottom: 8),
    child: Material(
      color: c.surface2,
      borderRadius: BorderRadius.circular(12),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        key: ValueKey(key),
        onTap: _saving ? null : onTap,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 11, 8, 11),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  text,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: c.text),
                ),
              ),
              const SizedBox(width: 6),
              Text(
                formatCents(cents, withSymbol: true),
                style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: c.text),
              ),
              Icon(Icons.chevron_right_rounded, size: 17, color: c.text2),
            ],
          ),
        ),
      ),
    ),
  );

  Widget _recorded(AppColors c, ReviewEntry e) {
    final d = e.draft;
    final twin = _review.entries.where((o) => o.draft == d.twin).firstOrNull;
    final known = d.duplicates.where((m) => m.strong).toList();
    Widget option(String key, String text, bool skip) {
      final on = d.skip == skip;
      return Expanded(
        child: Semantics(
          selected: on,
          button: true,
          child: Material(
            color: on ? c.surface : Colors.transparent,
            borderRadius: BorderRadius.circular(11),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              key: ValueKey('review-$key-${_id(e)}'),
              onTap: _saving ? null : () => _setSkip([e], skip),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 11),
                child: Text(
                  text,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: on ? FontWeight.w800 : FontWeight.w700,
                    color: on ? c.text : c.text2,
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _line(
          c,
          Icons.copy_rounded,
          known.isNotEmpty ? '像是已经记过了' : '和另一张截图里的像是同一笔',
          c.warningInk,
        ),
        const SizedBox(height: 8),
        if (known.isNotEmpty)
          for (final m in known.take(2))
            _billRow(
              c,
              'duplicate-bill-${m.billId}',
              '${m.title} · ${_day(m.occurredAt)} ${timeLabel(m.occurredAt)}',
              m.amountCents,
              () => _peek(d),
            )
        else if (twin != null)
          _billRow(
            c,
            'review-twin-${_id(e)}',
            '${twin.title} · ${_day(twin.draft.occurredAt)}',
            twin.draft.amountCents,
            () => _viewImages(twin.imagePaths),
          ),
        Container(
          padding: const EdgeInsets.all(3),
          decoration: BoxDecoration(color: c.surface2, borderRadius: BorderRadius.circular(14)),
          child: Row(children: [option('skip', '不记', true), option('keep', '照样记', false)]),
        ),
      ],
    );
  }

  Widget _unassigned(AppColors c, AiJob job) => Column(
    key: const ValueKey('ai-unassigned-section'),
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      _sectionTitle(c, '没用上的图', '点一张放到某一笔'),
      Wrap(
        spacing: 8,
        runSpacing: 8,
        children: [
          for (final i in job.unassigned!)
            if (i < job.imagePaths.length)
              GestureDetector(
                key: ValueKey('ai-unassigned-$i'),
                onTap: _saving ? null : () => _assign(job, i),
                child: _thumb(c, job.imagePaths[i], 54, 54),
              ),
        ],
      ),
    ],
  );

  Widget _bar(AppColors c, List<Widget> children) => SafeArea(
    top: false,
    child: Container(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 10),
      decoration: BoxDecoration(
        color: c.surface,
        border: Border(top: BorderSide(color: c.border)),
      ),
      child: Column(mainAxisSize: MainAxisSize.min, children: children),
    ),
  );

  Widget _saveBar(AppColors c, List<ReviewEntry> all) {
    final readOnly = ref.watch(ledgerReadOnlyReasonProvider);
    final go = _review.ready;
    final held = all.where(_review.isHeld).toList();
    final trash = TrashOriginals.row(ref.read(sharedPreferencesProvider), _review.originalsOf(go), _trashOriginals);
    final skipped = all.length - go.length - held.length;
    final hint =
        readOnly ??
        switch (held.length) {
          0 => skipped > 0 && go.isNotEmpty ? '$skipped 笔不记' : null,
          1 when go.isNotEmpty => '${held.single.title}${_reason(held.single)}，先留在首页',
          final n when go.isNotEmpty => '$n 笔还没弄好，先留在首页',
          _ => null,
        };
    return _bar(c, [
      if (trash.count > 0)
        CheckRow(
          '记下后把这 ${trash.count} 张截图移到相册回收站',
          key: const ValueKey('trash-originals'),
          value: trash.on,
          onChanged: _saving ? null : (v) => setState(() => _trashOriginals = v),
        ),
      if (hint != null)
        Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Text(
            hint,
            key: const ValueKey('ai-save-hint'),
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w600,
              color: readOnly == null ? c.text2 : c.warningInk,
            ),
          ),
        ),
      SizedBox(
        width: double.infinity,
        height: 48,
        child: FilledButton(
          key: const ValueKey('ai-save-button'),
          onPressed: _saving || (go.isEmpty && held.isNotEmpty) || (readOnly != null && go.isNotEmpty) ? null : _save,
          child: Text(
            _saving
                ? '记账中…'
                : go.isNotEmpty
                ? '记下 ${go.length} 笔'
                : held.isEmpty
                ? '都不记，完成'
                : '先看上面的',
            style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w800),
          ),
        ),
      ),
    ]);
  }

  String _reason(ReviewEntry e) => switch (_review.issueOf(e)) {
    ReviewIssue.amount => '还没定金额',
    ReviewIssue.category => '还没选分类',
    ReviewIssue.refundTarget => '还没选退的是哪笔',
    ReviewIssue.refundTooMuch => '退得太多',
    null => '还没弄好',
  };

  Widget _selectionBar(AppColors c) {
    final any = _selected.isNotEmpty;
    Widget action(String key, IconData icon, String label, VoidCallback onTap, {bool danger = false}) {
      final ink = danger ? c.dangerInk : c.text;
      return Expanded(
        child: Opacity(
          opacity: any ? 1 : 0.45,
          child: Material(
            color: danger ? c.dangerTint : c.surface2,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(14),
              side: BorderSide(color: danger ? c.danger.withValues(alpha: 0.3) : c.border),
            ),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              key: ValueKey('review-batch-$key'),
              onTap: any ? onTap : null,
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 9),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(icon, size: 20, color: ink),
                    const SizedBox(height: 4),
                    FittedBox(
                      child: Text(
                        label,
                        style: TextStyle(fontSize: 12, fontWeight: FontWeight.w800, color: ink),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
    }

    return _bar(c, [
      Row(
        spacing: 7,
        children: [
          action('category', Icons.category_outlined, '分类', () => _pickCategory(_picked)),
          action('account', Icons.account_balance_wallet_outlined, '账户', _pickAccount),
          action('tag', Icons.sell_outlined, '标签', _pickTags),
          action('merge', Icons.merge_rounded, '合成一笔', _merge),
          action('skip', Icons.block_rounded, '不记', _dropSelected, danger: true),
        ],
      ),
    ]);
  }
}

/// 点开清单里的一笔，用「记一笔」同一个页面改；可以接着看上一笔、下一笔。
class _DraftEditor extends StatefulWidget {
  const _DraftEditor({
    required this.review,
    required this.order,
    required this.index,
    required this.onPickRefund,
  });

  final BillReview review;
  final List<ReviewEntry> order;
  final int index;
  final Future<RefundPick?> Function(ReviewEntry e) onPickRefund;

  @override
  State<_DraftEditor> createState() => _DraftEditorState();
}

class _DraftEditorState extends State<_DraftEditor> {
  late int _index = widget.index;
  RefundPick? _refund;

  Future<void> _done(DraftValues v, int step) async {
    final e = widget.order[_index];
    final d = e.draft;
    await widget.review.setImages(e, v.imagePaths);
    if (!mounted) return;
    widget.review.edit(() {
      d
        ..type = v.type
        ..amountCents = v.amountCents
        ..amountConfirmed = v.amountConfirmed
        ..originalAmountCents = v.originalCents
        ..discountCents = v.discountCents
        ..refundedCents = v.refundedCents
        ..refundedAt = v.refundedAt
        ..accountId = v.accountId
        ..accountName = v.accountName
        ..memberId = v.member?.id ?? d.memberId
        ..memberName = v.member?.name ?? d.memberName
        ..occurredAt = v.occurredAt
        ..note = v.note
        ..tagIds = [for (final t in v.tags) t.id]
        ..tagNames = [for (final t in v.tags) t.name]
        ..reimbursement = v.reimbursement
        ..remember = v.remember;
      if (v.type == 'refund') {
        if (_refund case final to?) {
          d
            ..refundTo = to.draft
            ..refundBillId = to.billId;
        }
        return;
      }
      d
        ..title = v.title
        ..refundTo = null
        ..refundBillId = null
        ..categoryId = v.category?.id
        ..categoryPath = v.categoryPath;
    });
    if (!mounted) return;
    if (step == 0) return Navigator.of(context).pop();
    setState(() {
      _index += step;
      _refund = null;
    });
  }

  @override
  Widget build(BuildContext context) {
    final e = widget.order[_index];
    final d = e.draft;
    return AddBillPage(
      key: ObjectKey(d),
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
        imagePaths: e.imagePaths,
        duplicates: d.duplicates,
        amountReview: d.amountCheck == null
            ? null
            : AmountReview(check: d.amountCheck!, shots: d.amountShots, imagePaths: e.job.imagePaths),
        amountConfirmed: d.amountConfirmed,
      ),
      draft: DraftSlot(
        title: '第 ${_index + 1} 笔 · 共 ${widget.order.length} 笔',
        isRefund: e.isRefund,
        remember: d.remember,
        reimbursement: d.reimbursement,
        refundTitle: e.isRefund ? widget.review.refundTargetOf(e)?.title : null,
        onPickRefund: () async => (_refund = await widget.onPickRefund(e) ?? _refund)?.title,
        onDone: _done,
        hasPrevious: _index > 0,
        hasNext: _index < widget.order.length - 1,
      ),
    );
  }
}
