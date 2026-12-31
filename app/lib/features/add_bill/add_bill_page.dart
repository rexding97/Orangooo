import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/router/app_router.dart';
import '../../core/services/gallery_service.dart';
import '../../core/services/image_picker_service.dart';
import '../../core/icons/category_icon.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_tints.dart';
import '../../core/theme/theme_controller.dart';
import '../../core/utils/format.dart';
import '../../core/utils/money.dart';
import '../../core/utils/tag_style.dart';
import '../../core/widgets/tag_picker_sheet.dart';
import '../../core/widgets/tag_pill.dart';
import '../../core/utils/account_kind_ui.dart';
import '../../core/widgets/account_picker_sheet.dart';
import '../../core/widgets/candy_widgets.dart';
import '../../ai/agent_actions.dart';
import '../../ai/ai_import_job.dart';
import '../../ai/ai_import_models.dart' show normalizeAiDiscount;
import '../../ai/ai_preferences.dart';
import '../../ai/assistant_messages.dart' show DraftRecurring;
import '../../core/widgets/load_failure.dart';
import '../../data/database/app_database.dart';
import '../../data/repositories/edit_conflict.dart';
import '../../data/database/tables.dart';
import '../../data/ledgers/ledger_providers.dart';
import '../../data/providers.dart';
import '../../data/repositories/bill_repository.dart';
import '../../data/recurring/recurring_schedule.dart';
import '../../data/repositories/models.dart';
import '../../sync/member_label.dart';
import '../bill_detail/duplicate_bills.dart';
import '../categories/category_grid_picker.dart';
import '../ai_import/ai_sent_sheet.dart';
import '../home/widgets/bill_card.dart' show CategoryIconBox;
import '../image_viewer/fullscreen_image_viewer.dart';
import '../ledgers/ledger_widgets.dart';
import '../ledgers/ledger_writable.dart';
import '../reimburse/reimburse_editor.dart';
import 'draft_images.dart';
import 'widgets/ai_remember_row.dart';
import 'widgets/amount_review_card.dart';
import 'widgets/image_order_grid.dart';
import 'widgets/refunded_chip.dart';

class _DiscountResult {
  const _DiscountResult(this.originalCents, this.discountCents, this.cleared);

  final int? originalCents;
  final int? discountCents;
  final bool cleared;
}

class _ValidationError implements Exception {
  _ValidationError(this.message);
  final String message;
}

/// 记一笔页面的三种录入模式：支出 / 收入 / 退款（退款不是 BillType，会生成 Refund）。
enum _EntryMode { expense, income, refund, transfer }

_EntryMode _modeForBill(BillType type) => switch (type) {
  BillType.expense => _EntryMode.expense,
  BillType.income => _EntryMode.income,
  BillType.transfer => _EntryMode.transfer,
};

/// 预先填好的新账单内容（例如 AI 助手的草稿），用户在记一笔页面确认后才保存。
class BillPrefill {
  const BillPrefill({
    required this.isIncome,
    required this.amountCents,
    this.originalAmountCents = 0,
    this.discountAmountCents = 0,
    this.refundedCents = 0,
    this.refundedAt,
    this.reimburse = ReimburseStatus.none,
    this.recurring,
    this.categoryId,
    this.accountId,
    this.accountName = '',
    this.memberId,
    this.occurredAt,
    this.title = '',
    this.note = '',
    this.merchant = '',
    this.tagIds = const [],
    this.imagePaths = const [],
    this.originals = const {},
    this.duplicates = const [],
    this.unreadDrafts = 0,
    this.unreadImages = '',
    this.canSplit = false,
    this.canKeep = false,
    this.amountReview,
    this.amountConfirmed = false,
    this.sentToAi = const [],
    this.draftId,
  });

  /// 识别草稿的编号，保证这份草稿只记一次。
  final String? draftId;

  /// 用户点了「拆成多笔」时页面关闭并返回这个值，由 AI 确认流程重新识别。
  static const splitResult = 'ai-split';

  /// 用户点了「先留着」时返回这个值，识别结果留在主页「待核对」。
  static const keepResult = 'ai-keep';

  final bool isIncome;
  final int amountCents;

  /// AI 识别出的原价 / 优惠金额（分，可空 0）。
  final int originalAmountCents;
  final int discountAmountCents;

  /// AI 从截图认出的已退款金额；保存账单后自动记一笔退款。
  final int refundedCents;
  final DateTime? refundedAt;

  /// 助手草稿带来的报销状态和「以后定期记」。
  final ReimburseStatus reimburse;
  final DraftRecurring? recurring;
  final int? categoryId;
  final int? accountId;
  final String accountName;
  final int? memberId;
  final DateTime? occurredAt;
  final String title;
  final String note;
  final String merchant;
  final List<int> tagIds;

  /// 预先放进来的图片（AI 识别用的截图），保存时作为账单图片。
  final List<String> imagePaths;

  /// [imagePaths] 里哪些知道是手机相册的哪一张（按路径查），保存后可以移到回收站。
  final Map<String, OriginalImage> originals;

  /// 疑似记重的已有账单。
  final List<AiDuplicateMatch> duplicates;

  /// 同一批里认出了账单、但没认出金额的笔数。
  final int unreadDrafts;

  /// 同一批里有图没认成字、跳过了：哪几张、为什么。
  final String unreadImages;

  /// 多张截图被 AI 合成了一笔：提示里给一个「拆成多笔」的改判入口。
  final bool canSplit;

  /// 不保存就离开时，可以选「先留着」。
  final bool canKeep;

  /// 金额核对结果；要核对的，点过「金额没错」或改过金额才能保存。
  final AmountReview? amountReview;
  final bool amountConfirmed;

  /// 实际发给 AI 的截图文字；为空就不给查看入口。
  final List<String> sentToAi;
}

/// 多笔核对时打开其中一笔：改完交回清单，不在这里保存。
class DraftSlot {
  const DraftSlot({
    required this.title,
    required this.isRefund,
    required this.remember,
    required this.reimbursement,
    required this.refundTitle,
    required this.onPickRefund,
    required this.onDone,
    this.hasPrevious = false,
    this.hasNext = false,
  });

  final String title;
  final bool isRefund;
  final bool remember;
  final DraftReimbursement? reimbursement;

  /// 退款现在退到哪笔。
  final String? refundTitle;

  /// 另选一笔，返回选中的名字；没选返回 null。
  final Future<String?> Function() onPickRefund;

  /// [step] 是接着看上一笔（-1）、下一笔（1），还是回清单（0）。
  final Future<void> Function(DraftValues values, int step) onDone;
  final bool hasPrevious;
  final bool hasNext;
}

/// 在 [DraftSlot] 里改好的内容。
class DraftValues {
  const DraftValues({
    required this.type,
    required this.amountCents,
    required this.amountConfirmed,
    required this.originalCents,
    required this.discountCents,
    required this.refundedCents,
    required this.refundedAt,
    required this.category,
    required this.categoryPath,
    required this.accountId,
    required this.accountName,
    required this.member,
    required this.occurredAt,
    required this.title,
    required this.note,
    required this.tags,
    required this.imagePaths,
    required this.reimbursement,
    required this.remember,
  });

  final String type;
  final int amountCents;
  final bool amountConfirmed;
  final int originalCents;
  final int discountCents;
  final int refundedCents;
  final DateTime? refundedAt;
  final Category? category;

  /// 「餐饮/奶茶」这样的全名。
  final String? categoryPath;
  final int? accountId;
  final String accountName;
  final Member? member;

  /// 没改过时间就是 null：截图上没认出时间的，仍然按没认出处理。
  final DateTime? occurredAt;
  final String title;
  final String note;
  final List<Tag> tags;
  final List<String> imagePaths;
  final DraftReimbursement? reimbursement;
  final bool remember;
}

/// 记一笔 / 编辑账单。也承担「记一笔 · 退款」：选择一个原账单后新增一条退款。
class AddBillPage extends ConsumerStatefulWidget {
  const AddBillPage({
    super.key,
    this.editBillId,
    this.copyBillId,
    this.prefill,
    this.onCreated,
    this.onTrash,
    this.draft,
  });

  final int? editBillId;

  /// 照着这笔账单新记一笔：内容和图片都带过来，时间是现在。
  final int? copyBillId;

  /// 新建时预填的内容；为空就是普通的记一笔。
  final BillPrefill? prefill;

  /// 正在核对多笔里的一笔；和 [prefill] 一起给。
  final DraftSlot? draft;

  /// 新建账单保存成功后回调账单 id（AI 助手据此把草稿标成「已保存」）。
  final void Function(int billId)? onCreated;

  /// 要移到回收站的原图；给了就由打开这一页的地方去做，它自己也要跟着关掉时用。
  final void Function(Iterable<int> ids)? onTrash;

  @override
  ConsumerState<AddBillPage> createState() => _AddBillPageState();
}

class _AddBillPageState extends ConsumerState<AddBillPage> {
  static const int _maxBillImages = 30;
  static const int _maxRefundImages = 10;

  _EntryMode _type = _EntryMode.expense;
  String _amount = '';
  int? _level1Id;
  int? _level2Id;
  bool _catInit = false;

  /// 支出、收入各自选到哪个分类：点错类型再点回来，选好的（或 AI 认出来的）还在。
  final Map<CategoryKind, ({int? level1, int? level2, bool missing, bool open})> _picked = {};
  int? _memberId;
  int? _accountId;
  String _account = '';
  DateTime _occurredAt = DateTime.now();
  late final DateTime _openedAt;
  final TextEditingController _noteCtrl = TextEditingController();
  final TextEditingController _titleCtrl = TextEditingController();
  final FocusNode _noteFocus = FocusNode();
  final FocusNode _titleFocus = FocusNode();
  final Set<int> _tagIds = <int>{};
  final List<DraftImage> _images = <DraftImage>[];
  List<Attachment> _originalAttachments = const [];
  BillDetail? _editingDetail;

  /// 复制账单时带过来的店名；页面上没有这一栏，存的时候用。
  String _copiedMerchant = '';
  BillListItem? _refundBill;
  bool _saving = false;

  /// AI 填好的账单只展示结果：分类网格、金额键盘、「更多」默认收起，点了才展开。
  bool get _compact => widget.prefill != null;
  bool _categoryOpen = false;

  /// 金额键盘可以收起来，点金额再弹出。
  bool _keypadOpen = true;
  bool _moreOpen = false;

  /// 「记住这家店」：默认不勾，用户想记才点；「AI 记忆」关掉时不显示。
  bool _memoryOn = false;
  late bool _remember = widget.draft?.remember ?? false;
  late String? _refundTitle = widget.draft?.refundTitle;

  /// 用户点过「移到回收站」才有值，没点过按设置里的默认。
  bool? _trashOriginals;

  /// 还留在这笔账里的图片，对应手机相册里的哪几张。
  List<OriginalImage> get _originals => [
    for (final d in _images) ?widget.prefill?.originals[d.pickedPath],
  ];

  /// 存好后关掉页面；勾了的话再请系统把相册原图移到回收站。
  void _closeSaved() {
    final navigator = Navigator.of(context);
    final gallery = ref.read(galleryServiceProvider);
    final prefs = ref.read(sharedPreferencesProvider);
    final ids = TrashOriginals.pick(prefs, _originals, _trashOriginals);
    final later = widget.onTrash;
    navigator.pop(true);
    // 相册操作发生在入账之后，失败时只提示检查原图。
    void reportFailure() {
      if (navigator.mounted) showAppSnack(navigator.context, '账单已保存，原图处理失败，请检查相册');
    }

    if (later != null) {
      try {
        later(ids);
      } catch (_) {
        reportFailure();
      }
    } else {
      unawaited(trashOriginals(gallery, navigator, prefs, ids).catchError((_) => reportFailure()));
    }
  }

  /// 用户点过「金额没错」。
  late bool _amountConfirmed = widget.prefill?.amountConfirmed ?? false;

  /// 金额核对过了：点过确认，或已经改成别的数。
  bool get _amountSettled =>
      _amountConfirmed || parseYuanToCents(_amount) != widget.prefill?.amountCents;

  bool get _needsAmountCheck => (widget.prefill?.amountReview?.blocks ?? false) && !_amountSettled;

  /// AI 没认出分类，需要用户自己选。
  bool _categoryMissing = false;

  /// 编辑模式下刚加载完时的状态指纹，用来判断有没有未保存的修改。
  String? _initialSnapshot;
  bool _sourceFailed = false;

  bool get _waitingForSource => (_isEdit || _isCopy) && _initialSnapshot == null;

  // 周期记账
  bool _recurringEnabled = false;
  RecurringFrequency _recurringFrequency = RecurringFrequency.monthly;
  int _recurringEveryN = 1;
  DateTime _recurringStartDate = DateTime.now();
  DateTime? _recurringEndDate;

  // 优惠（v7）：amount 是实付，originalAmount = 实付 + 优惠
  int _originalCents = 0;
  int _discountCents = 0;

  /// 新账单已经退掉的金额；保存时另记一笔退款。
  int _refundedCents = 0;
  DateTime? _refundedAt;

  /// 不计入收支：照常记下来，不算进支出、收入、预算和统计。
  bool _excluded = false;

  // 报销
  ReimburseStatus _reimburseStatus = ReimburseStatus.none;
  int _reimburseCents = 0;
  DateTime? _reimburseAt;
  String _reimburseNote = '';

  bool get _isEdit => widget.editBillId != null;
  bool get _isCopy => widget.copyBillId != null;
  bool get _isRefund => _type == _EntryMode.refund;
  bool get _isTransfer => _type == _EntryMode.transfer;
  int? _transferCategoryId;

  CategoryKind get _categoryKind =>
      _type == _EntryMode.income ? CategoryKind.income : CategoryKind.expense;

  @override
  void initState() {
    super.initState();
    _openedAt = _occurredAt;
    _recurringStartDate = dateOnly(_occurredAt);
    _noteFocus.addListener(_onFocusChanged);
    _titleFocus.addListener(_onFocusChanged);
    if (_isEdit) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _loadForEdit();
      });
    } else if (_isCopy) {
      // 要换的多半是图片，先不让金额键盘挡着。
      _keypadOpen = false;
      _catInit = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _loadForCopy();
      });
    } else if (widget.prefill != null) {
      _applyPrefill(widget.prefill!);
      _loadMemorySwitch();
    }
  }

  Future<void> _loadMemorySwitch() async {
    try {
      final ledger = await ref.read(ledgerRepositoryProvider).getDefaultLedger();
      if (!mounted) return;
      final profile = await AiPreferencesRepository(
        ref.read(appDatabaseProvider),
      ).readProfile(ledgerId: ledger.id, owner: _aiOwner);
      if (mounted) setState(() => _memoryOn = profile.memoryOn);
    } catch (_) {
      // 读取偏好失败时保持记忆关闭，仍可核对草稿。
    }
  }

  String get _aiOwner => ref.read(ledgerIdentityProvider).ownerKey;

  /// 要记住的店名；没有店名时用标题。
  String get _rememberName {
    final merchant = widget.prefill?.merchant.trim() ?? '';
    return merchant.isNotEmpty ? merchant : _titleCtrl.text.trim();
  }

  void _applyPrefill(BillPrefill p) {
    _type = widget.draft?.isRefund ?? false
        ? _EntryMode.refund
        : p.isIncome
        ? _EntryMode.income
        : _EntryMode.expense;
    if (widget.draft?.reimbursement case final r?) {
      _reimburseStatus = r.status;
      _reimburseCents = r.cents;
      _reimburseAt = r.at;
      _reimburseNote = r.note;
    }
    _amount = p.amountCents > 0 ? formatCents(p.amountCents) : '';
    if (p.discountAmountCents > 0 && p.originalAmountCents > p.amountCents) {
      _discountCents = p.discountAmountCents;
      _originalCents = p.originalAmountCents;
    }
    if (!p.isIncome) _refundedCents = p.refundedCents;
    _refundedAt = p.refundedAt;
    _accountId = p.accountId;
    _account = p.accountName;
    _memberId = p.memberId;
    if (p.occurredAt != null) {
      _occurredAt = p.occurredAt!;
      _recurringStartDate = dateOnly(_occurredAt);
    }
    if (!p.isIncome && p.reimburse != ReimburseStatus.none) _reimburseStatus = p.reimburse;
    if (p.recurring case final r?) {
      _recurringEnabled = true;
      _recurringFrequency = r.frequency;
      _recurringEveryN = r.everyN;
      _recurringEndDate = r.endDate;
    }
    _titleCtrl.text = p.title;
    _noteCtrl.text = p.note;
    _tagIds.addAll(p.tagIds);
    _images.addAll(p.imagePaths.take(_maxBillImages).map(DraftImage.picked));
    // 没认出来的部分直接展开，让用户补上。
    _keypadOpen = p.amountCents <= 0;
    final categoryId = p.categoryId;
    _categoryMissing = categoryId == null;
    _categoryOpen = categoryId == null;
    _initialSnapshot = _snapshot();
    if (categoryId == null) return;
    // 有分类时先挡住「默认选第一个分类」，再异步解析成一级/二级。
    _catInit = true;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      final categories = await ref
          .read(categoryRepositoryProvider)
          .getCategories(includeHidden: true);
      Category? cat;
      for (final x in categories) {
        if (x.id == categoryId) cat = x;
      }
      if (!mounted) return;
      setState(() {
        if (cat == null) {
          _catInit = false;
          _categoryMissing = true;
          _categoryOpen = true;
        } else if (cat.parentId != null) {
          _level1Id = cat.parentId;
          _level2Id = cat.id;
        } else {
          _level1Id = cat.id;
          _level2Id = null;
        }
      });
      _initialSnapshot = _snapshot();
    });
  }

  void _onFocusChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _noteFocus.removeListener(_onFocusChanged);
    _noteFocus.dispose();
    _titleFocus.removeListener(_onFocusChanged);
    _titleFocus.dispose();
    _noteCtrl.dispose();
    _titleCtrl.dispose();
    super.dispose();
  }

  Future<void> _loadForEdit() async {
    try {
      final detail = await ref.read(billRepositoryProvider).getBillDetail(widget.editBillId!);
      if (detail == null) {
        if (mounted) {
          showAppSnack(context, '账单不存在或已删除');
          Navigator.of(context).pop();
        }
        return;
      }
      final categories = await ref.read(categoryRepositoryProvider).getCategories(includeHidden: true);
      Category? cat;
      for (final x in categories) {
        if (x.id == detail.bill.categoryId) cat = x;
      }
      int? l1;
      int? l2;
      if (cat != null) {
        if (cat.parentId != null) {
          l1 = cat.parentId;
          l2 = cat.id;
        } else {
          l1 = cat.id;
          l2 = null;
        }
      }
      if (!mounted) return;
      setState(() {
        _editingDetail = detail;
        _type = _modeForBill(detail.bill.type);
        if (_isTransfer) _transferCategoryId = detail.bill.categoryId;
        _amount = formatCents(detail.bill.amount);
        _level1Id = l1;
        _level2Id = l2;
        _catInit = true;
        _memberId = detail.bill.memberId;
        _accountId = detail.bill.accountId;
        _account = detail.bill.account;
        _occurredAt = detail.bill.occurredAt;
        _noteCtrl.text = detail.bill.note;
        _titleCtrl.text = detail.bill.title;
        _tagIds
          ..clear()
          ..addAll(detail.tags.map((t) => t.id));
        _originalAttachments = detail.attachments;
        _images
          ..clear()
          ..addAll(detail.attachments.map(DraftImage.existing));
        _reimburseStatus = detail.bill.reimburseStatus;
        _reimburseCents = detail.bill.reimbursedAmount;
        _reimburseAt = detail.bill.reimbursedAt;
        _reimburseNote = detail.bill.reimburseNote;
        _excluded = detail.bill.excluded;
        _discountCents = detail.bill.discountAmount > 0 ? detail.bill.discountAmount : 0;
        _originalCents = _discountCents > 0
            ? (detail.bill.originalAmount > detail.bill.amount
                ? detail.bill.originalAmount
                : detail.bill.amount + _discountCents)
            : 0;
      });
      _initialSnapshot = _snapshot();
    } catch (_) {
      if (mounted) setState(() => _sourceFailed = true);
    }
  }

  /// 退款、报销和周期是原来那笔自己的事，不带过来；记账人默认是自己。
  Future<void> _loadForCopy() async {
    try {
      final detail = await ref.read(billRepositoryProvider).getBillDetail(widget.copyBillId!);
      if (detail == null) {
        if (mounted) {
          showAppSnack(context, '账单不存在或已删除');
          Navigator.of(context).pop();
        }
        return;
      }
      final categories = await ref.read(categoryRepositoryProvider).getCategories();
      final cat = categories.where((x) => x.id == detail.bill.categoryId).firstOrNull;
      // 原来的分类停用了就让用户重选，不替他挑一个。
      final usable =
          cat != null && (cat.parentId == null || categories.any((x) => x.id == cat.parentId));
      if (!mounted) return;
      setState(() {
        final bill = detail.bill;
        _type = _modeForBill(bill.type);
        if (_isTransfer) {
          _transferCategoryId = bill.categoryId;
          _memberId = bill.memberId;
        }
        _amount = formatCents(bill.amount);
        _categoryMissing = !usable;
        _level1Id = usable ? cat.parentId ?? cat.id : null;
        _level2Id = usable && cat.parentId != null ? cat.id : null;
        _accountId = bill.accountId;
        _account = bill.account;
        _titleCtrl.text = bill.title;
        _noteCtrl.text = bill.note;
        _copiedMerchant = bill.merchant;
        _tagIds.addAll(detail.tags.map((t) => t.id));
        _images.addAll(detail.attachments.map(DraftImage.existing));
        if (bill.discountAmount > 0) {
          _discountCents = bill.discountAmount;
          _originalCents = bill.amount + bill.discountAmount;
        }
      });
      _initialSnapshot = _snapshot();
    } catch (_) {
      if (mounted) setState(() => _sourceFailed = true);
    }
  }

  /// 标题 / 备注在用系统键盘输入时，收起自带的金额键盘，避免两个键盘叠在一起把输入框挤没。
  /// 标题框看系统键盘是否真的弹着：安卓用返回键收起键盘时焦点还在，这时要把金额键盘还回来。
  bool get _typingText =>
      _noteFocus.hasFocus ||
      (_titleFocus.hasFocus && MediaQuery.viewInsetsOf(context).bottom > 0);

  String _snapshot() {
    final tags = _tagIds.toList()..sort();
    return [
      _type.name,
      parseYuanToCents(_amount) ?? _amount,
      if (!_categoryMissing) ...[_level1Id, _level2Id],
      _memberId,
      _accountId,
      _account,
      _occurredAt.millisecondsSinceEpoch,
      _noteCtrl.text.trim(),
      _titleCtrl.text.trim(),
      tags.join(','),
      for (final d in _images) d.existing?.id ?? d.pickedPath,
      _reimburseStatus.name,
      _reimburseCents,
      _reimburseAt?.millisecondsSinceEpoch,
      _reimburseNote,
      _excluded,
      _originalCents,
      _discountCents,
      _refundedCents,
      _amountConfirmed,
      _remember,
      _refundTitle,
    ].join('|');
  }

  /// 有没有值得提醒的未保存内容：新建时看是否填过东西，编辑时和加载时的状态比较。
  bool get _hasUnsavedChanges {
    if (_isEdit || _isCopy || widget.draft != null) {
      final initial = _initialSnapshot;
      return initial != null && _snapshot() != initial;
    }
    return _amount.isNotEmpty ||
        _noteCtrl.text.trim().isNotEmpty ||
        _titleCtrl.text.trim().isNotEmpty ||
        _images.isNotEmpty ||
        _tagIds.isNotEmpty ||
        _refundBill != null;
  }

  /// 返回要不要离开；选「先留着」时直接带着结果关掉页面。
  Future<bool> _confirmDiscard() async {
    final canKeep = widget.prefill?.canKeep ?? false;
    final discard = await showDialog<Object>(
      context: context,
      builder: (ctx) {
        final c = ctx.colors;
        return AlertDialog(
          backgroundColor: c.surface,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
          title: Text(
            _isEdit || widget.draft != null ? '放弃这次修改？' : (canKeep ? '先不记？' : '放弃这笔记账？'),
            style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: c.text),
          ),
          content: Text(
            canKeep ? '留着就放到首页「待核对」，这一页的改动不保留。' : '还没有保存，退出后刚才填的内容不会保留。',
            style: TextStyle(fontSize: 12, color: c.text2),
          ),
          actions: [
            TextButton(
              key: const ValueKey('add-bill-keep-editing'),
              onPressed: () => Navigator.of(ctx).pop(false),
              child: Text('继续编辑', style: TextStyle(color: c.text2)),
            ),
            TextButton(
              key: const ValueKey('add-bill-discard'),
              onPressed: () => Navigator.of(ctx).pop(true),
              child: Text('放弃', style: TextStyle(color: c.dangerInk, fontWeight: FontWeight.w800),
              ),
            ),
            if (canKeep)
              TextButton(
                key: const ValueKey('add-bill-keep'),
                onPressed: () => Navigator.of(ctx).pop(BillPrefill.keepResult),
                child: Text(
                  '先留着',
                  style: TextStyle(color: c.pInk, fontWeight: FontWeight.w800)),
            ),
          ],
        );
      },
    );
    if (discard == BillPrefill.keepResult) {
      if (mounted) Navigator.of(context).pop(BillPrefill.keepResult);
      return false;
    }
    return discard == true;
  }

  // ---------------------------------------------------------------------------
  // 输入处理
  // ---------------------------------------------------------------------------

  void _onKey(String key) {
    setState(() {
      if (key == '⌫') {
        if (_amount.isNotEmpty) {
          _amount = _amount.substring(0, _amount.length - 1);
        }
        return;
      }
      if (key == '.') {
        if (_amount.contains('.')) return;
        _amount = _amount.isEmpty ? '0.' : '$_amount.';
        return;
      }
      if (_amount.contains('.')) {
        final decimals = _amount.split('.')[1];
        if (decimals.length >= 2) return;
        _amount = '$_amount$key';
      } else {
        if (_amount == '0') {
          _amount = key;
          return;
        }
        if (_amount.length >= 7) return;
        _amount = '$_amount$key';
      }
    });
  }

  void _onTypeChanged(_EntryMode next) {
    if (_isEdit && next == _EntryMode.refund) return;
    final prevKind = _type == _EntryMode.income
        ? CategoryKind.income
        : (_type == _EntryMode.expense ? CategoryKind.expense : null);
    setState(() {
      _type = next;
      if (prevKind != null) {
        _picked[prevKind] = (level1: _level1Id, level2: _level2Id, missing: _categoryMissing, open: _categoryOpen);
      }
      if (next == _EntryMode.refund) {
        _refundBill = null;
        return;
      }
      final nextKind =
          next == _EntryMode.income ? CategoryKind.income : CategoryKind.expense;
      if (_picked[nextKind] case final before?) {
        _level1Id = before.level1;
        _level2Id = before.level2;
        _categoryMissing = before.missing;
        _categoryOpen = before.open;
      } else {
        // 支出 / 收入各有一套分类树，切换后回到对应类型的默认选择。
        _catInit = false;
        _level1Id = null;
        _level2Id = null;
        if (_compact) {
          _categoryMissing = true;
          _categoryOpen = true;
        }
      }
    });
  }

  /// AI 没认出分类又还没选：不替用户猜，保存前必须选一个。
  bool get _needsCategory =>
      !_isTransfer &&
      (_compact || _isCopy) &&
      _categoryMissing &&
      !_isRefund &&
      (ref.read(categoriesProvider).value ?? const <Category>[])
          .any((x) => x.kind == _categoryKind && !x.hidden);

  @visibleForTesting
  List<DraftImage> get debugImages => List.unmodifiable(_images);

  void _reorderImages(int oldIndex, int targetIndex) {
    setState(() {
      if (oldIndex < 0 || oldIndex >= _images.length) return;
      final item = _images.removeAt(oldIndex);
      final clamped = targetIndex.clamp(0, _images.length);
      _images.insert(clamped, item);
    });
  }

  int get _maxImages => _isRefund ? _maxRefundImages : _maxBillImages;

  Future<void> _showAddImageSheet() async {
    final remaining = _maxImages - _images.length;
    if (remaining <= 0) {
      showAppSnack(context, '最多添加 $_maxImages 张图片');
      return;
    }
    final action = await showCandySheet<String>(
      context,
      builder: (ctx) => Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Text(
              '添加图片（还可添加 $remaining 张）',
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w800,
                color: ctx.colors.text,
              ),
            ),
          ),
          _SheetAction(
            icon: Icons.photo_library_outlined,
            label: '从相册多选',
            onTap: () => Navigator.of(ctx).pop('gallery'),
          ),
          _SheetAction(
            icon: Icons.photo_camera_outlined,
            label: '拍照',
            onTap: () => Navigator.of(ctx).pop('camera'),
          ),
          const SizedBox(height: 6),
          _SheetAction(
            icon: Icons.close_rounded,
            label: '取消',
            onTap: () => Navigator.of(ctx).pop(),
          ),
        ],
      ),
    );
    if (!mounted || action == null) return;
    if (action == 'gallery') {
      await _pickFromGallery();
    } else if (action == 'camera') {
      await _pickFromCamera();
    }
  }

  Future<void> _pickFromGallery() async {
    final remaining = _maxImages - _images.length;
    if (remaining <= 0) return;
    try {
      final files = await ref
          .read(imagePickerServiceProvider)
          .pickMultiple(limit: remaining);
      if (!mounted || files.isEmpty) return;
      setState(() {
        _images.addAll(files.take(remaining).map((f) => DraftImage.picked(f.path)));
      });
    } catch (e) {
      if (mounted) showAppSnack(context, '打开相册失败：$e');
    }
  }

  Future<void> _pickFromCamera() async {
    if (_images.length >= _maxImages) return;
    try {
      final file = await ref.read(imagePickerServiceProvider).pickFromCamera();
      if (!mounted || file == null) return;
      setState(() => _images.add(DraftImage.picked(file.path)));
    } catch (e) {
      if (mounted) showAppSnack(context, '打开相机失败：$e');
    }
  }

  Future<int?> _addTag({int? initialParentId, bool select = true}) async {
    final controller = TextEditingController();
    final emojiCtrl = TextEditingController();
    final allTags = ref.read(tagsProvider).value ?? const <Tag>[];
    final idSet = {for (final t in allTags) t.id};
    final topTags =
        allTags.where((t) => t.parentId == null || !idSet.contains(t.parentId)).toList();
    int? parentId =
        initialParentId != null && topTags.any((t) => t.id == initialParentId)
            ? initialParentId
            : null;
    final result = await showDialog<({String name, String emoji, int? parentId})>(
      context: context,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (ctx, setDialogState) {
            final c = ctx.colors;
            void submit() => Navigator.of(ctx).pop((
                  name: controller.text.trim(),
                  emoji: emojiCtrl.text.trim(),
                  parentId: parentId,
                ));
            return AlertDialog(
              backgroundColor: c.surface,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
              title: Text('新建标签', style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: c.text)),
              content: SingleChildScrollView(
                child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  TextField(
                    key: const ValueKey('new-tag-name-field'),
                    controller: controller,
                    autofocus: true,
                    maxLength: 12,
                    style: TextStyle(fontSize: 13, color: c.text),
                    decoration: InputDecoration(
                      hintText: '例如：下午茶',
                      hintStyle: TextStyle(fontSize: 12, color: c.text2),
                      counterText: '',
                    ),
                    onChanged: (_) => setDialogState(() {}),
                    onSubmitted: (_) => submit(),
                  ),
                  const SizedBox(height: 6),
                  Row(
                    children: [
                      Text(
                        '表情',
                        style: TextStyle(fontSize: 11, fontWeight: FontWeight.w800, color: c.text2),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: TextField(
                          key: const ValueKey('new-tag-emoji-field'),
                          controller: emojiCtrl,
                          maxLength: 8,
                          textAlign: TextAlign.center,
                          style: TextStyle(fontSize: 18, color: c.text),
                          decoration: InputDecoration(
                            hintText: '可选，默认自动配',
                            hintStyle: TextStyle(fontSize: 11, color: c.text2),
                            counterText: '',
                            isDense: true,
                            contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                            border: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(10),
                              borderSide: BorderSide(color: c.border),
                            ),
                          ),
                          onChanged: (_) => setDialogState(() {}),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Center(
                    child: TagPill(
                      name: controller.text.trim().isEmpty ? '标签预览' : controller.text.trim(),
                      emoji: emojiCtrl.text,
                      parentName: parentId == null
                          ? null
                          : topTags.where((t) => t.id == parentId).map((t) => t.name).firstOrNull,
                      selected: true,
                      compact: true,
                    ),
                  ),
                  if (topTags.isNotEmpty) ...[
                    const SizedBox(height: 8),
                    Text(
                      '挂在哪个一级标签下？（不选就是一级标签）',
                      style: TextStyle(fontSize: 10, fontWeight: FontWeight.w700, color: c.text2),
                    ),
                    const SizedBox(height: 6),
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        _TagToggle(
                          key: const ValueKey('new-tag-parent-none'),
                          label: '不选（一级）',
                          selected: parentId == null,
                          onTap: () => setDialogState(() => parentId = null),
                        ),
                        for (final top in topTags)
                          _TagToggle(
                            key: ValueKey('new-tag-parent-${top.id}'),
                            label: tagLabel(top.name, emoji: top.emoji),
                            colorKey: top.name,
                            color: top.color,
                            selected: parentId == top.id,
                            compact: true,
                            onTap: () => setDialogState(() => parentId = top.id),
                          ),
                      ],
                    ),
                  ],
                ],
                ),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.of(ctx).pop(),
                  child: Text('取消', style: TextStyle(color: ctx.colors.text2)),
                ),
                TextButton(
                  key: const ValueKey('new-tag-confirm'),
                  onPressed: submit,
                  child: Text('添加', style: TextStyle(color: ctx.colors.pInk, fontWeight: FontWeight.w800)),
                ),
              ],
            );
          },
        );
      },
    );
    if (!mounted || result == null || result.name.isEmpty) return null;
    try {
      final existing = ref.read(tagsProvider).value ?? const <Tag>[];
      int? id;
      for (final t in existing) {
        if (t.name == result.name && t.parentId == result.parentId) id = t.id;
      }
      if (id == null) {
        final ledger = await ref.read(ledgerRepositoryProvider).getDefaultLedger();
        id = await ref.read(tagRepositoryProvider).createTag(
              ledgerId: ledger.id,
              name: result.name,
              parentId: result.parentId,
              emoji: result.emoji,
              colorSlot: existing.length % 4,
            );
      }
      if (!mounted) return id;
      if (select) {
        setState(() {
          _tagIds.add(id!);
        });
      }
      return id;
    } catch (e) {
      if (mounted) showAppSnack(context, '新建标签失败：$e');
      return null;
    }
  }

  Future<void> _openTagPicker() async {
    final picked = await showTagPickerSheet(
      context,
      initialSelected: _tagIds,
      keyPrefix: 'tag-toggle',
      confirmKey: 'add-bill-tags-confirm',
      title: '选择标签',
      confirmLabel: '完成',
      onCreateTag: (suggestedParentId) =>
          _addTag(initialParentId: suggestedParentId, select: false),
    );
    if (picked == null || !mounted) return;
    setState(() {
      _tagIds
        ..clear()
        ..addAll(picked);
    });
  }

  void _toggleTag(int id) {
    setState(() {
      if (!_tagIds.remove(id)) _tagIds.add(id);
    });
  }

  Account? _resolveSelectedAccount(List<Account> allAccounts) {
    if (_accountId != null) {
      for (final a in allAccounts) {
        if (a.id == _accountId) return a;
      }
    }
    if (_isTransfer) return null;
    final name = _account.trim();
    if (name.isNotEmpty) {
      for (final a in allAccounts) {
        if (!a.archived && a.name == name) return a;
      }
    }
    // 没有显式选择时，用「AI 助手 / 设置」里配置的默认账户。
    return AgentActionExecutor.defaultAccountOf(ref.read(sharedPreferencesProvider), allAccounts);
  }

  Future<void> _pickAccount() async {
    final all = ref.read(accountsProvider).value ?? const <Account>[];
    final active = all.where((a) => !a.archived).toList();
    if (active.isEmpty) {
      showAppSnack(context, '还没有可用账户，请先到「我的 › 资产账户」里新建');
      return;
    }
    final selected = _resolveSelectedAccount(all);
    final selectedId = selected != null && !selected.archived ? selected.id : null;
    final picked = await showAccountPicker(
      context,
      title: '选择账户',
      accounts: active,
      keyPrefix: 'add-bill-account-',
      selectedId: selectedId,
    );
    if (picked != null && mounted) {
      final a = active.firstWhere((x) => x.id == picked);
      setState(() {
        _accountId = a.id;
        _account = a.name;
      });
    }
  }

  Future<void> _pickMember(List<Member> members) async {
    if (members.isEmpty) return;
    final myMemberUuid = ref.read(ledgerIdentityProvider).memberUuid;
    final picked = await showCandySheet<int>(
      context,
      builder: (ctx) => _OptionSheet<int>(
        title: '谁记的这笔账',
        options: members.map((m) => m.id).toList(),
        selected: _memberId,
        labelOf: (id) {
          final m = members.firstWhere((e) => e.id == id);
          return memberRecorderLabel(m, myMemberUuid);
        },
        leadingOf: (id) {
          final m = members.firstWhere((e) => e.id == id);
          return MiniAvatar(
            name: memberAvatarName(m, myMemberUuid),
            slot: m.colorSlot,
            size: 22,
          );
        },
      ),
    );
    if (picked != null && mounted) setState(() => _memberId = picked);
  }

  Future<void> _pickDateTime() async {
    final date = await showDatePicker(
      context: context,
      initialDate: _occurredAt,
      firstDate: DateTime(2020, 1, 1),
      lastDate: DateTime(2100, 12, 31),
      helpText: '选择日期',
    );
    if (!mounted || date == null) return;
    final time = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(_occurredAt),
      helpText: '选择时间',
    );
    if (!mounted) return;
    setState(() {
      _occurredAt = DateTime(
        date.year,
        date.month,
        date.day,
        time?.hour ?? _occurredAt.hour,
        time?.minute ?? _occurredAt.minute,
      );
    });
  }

  Future<void> _pickRefundBill() async {
    final now = DateTime.now();
    final items = await ref.read(billRepositoryProvider).getBillList(
          start: now.subtract(const Duration(days: 180)),
          end: now.add(const Duration(days: 1)),
        );
    final candidates = items
        .where((it) =>
            it.bill.type == BillType.expense &&
            it.bill.amount - it.refundedCents - it.reimbursedCents > 0)
        .toList();
    if (!mounted) return;
    if (candidates.isEmpty) {
      showAppSnack(context, '还没有可退款的支出账单');
      return;
    }
    final picked = await showCandySheet<BillListItem>(
      context,
      builder: (ctx) {
        final c = ctx.colors;
        return ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 440),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Text('选择要退款的原账单', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w800, color: c.text)),
              ),
              Flexible(
                child: ListView.separated(
                  shrinkWrap: true,
                  itemCount: candidates.length,
                  separatorBuilder: (_, _) => Divider(height: 1, color: c.border),
                  itemBuilder: (context, i) {
                    final it = candidates[i];
                    final bill = it.bill;
                    final title = billDisplayTitle(bill, it.category);
                    final remaining = bill.amount - it.refundedCents - it.reimbursedCents;
                    return InkWell(
                      onTap: () => Navigator.of(ctx).pop(it),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(vertical: 9, horizontal: 2),
                        child: Row(
                          children: [
                            CategoryIconBox(category: it.category, size: 34),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(title, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w800, color: c.text)),
                                  const SizedBox(height: 2),
                                  Text('${shortDateTime(bill.occurredAt)} · 原价 ${formatCents(bill.amount, withSymbol: true)} · 已退 ${formatCents(it.refundedCents, withSymbol: true)}', maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 9.5, fontWeight: FontWeight.w600, color: c.text2)),
                                ],
                              ),
                            ),
                            const SizedBox(width: 6),
                            Text('可退 ${formatCents(remaining, withSymbol: true)}', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w800, color: c.pInk)),
                          ],
                        ),
                      ),
                    );
                  },
                ),
              ),
            ],
          ),
        );
      },
    );
    if (picked != null && mounted) setState(() => _refundBill = picked);
  }

  // ---------------------------------------------------------------------------
  // 保存
  // ---------------------------------------------------------------------------

  int? _effectiveCategoryId(List<Category> categories) {
    final kind = _type == _EntryMode.income
        ? CategoryKind.income
        : CategoryKind.expense;
    final pool = _isEdit ? categories : categories.where((c) => !c.hidden).toList();
    final kindCats = pool.where((x) => x.kind == kind).toList();
    final tops = kindCats.where((x) => x.parentId == null).toList();
    final l1 = tops.any((x) => x.id == _level1Id)
        ? _level1Id
        : (tops.isNotEmpty ? tops.first.id : null);
    if (l1 == null) return null;
    final children = kindCats.where((x) => x.parentId == l1).toList();
    final l2 = children.any((x) => x.id == _level2Id) ? _level2Id : null;
    return l2 ?? l1;
  }

  Future<void> _editReimburse() async {
    if (_amount.trim().isNotEmpty && parseYuanToCents(_amount) == null) {
      showAppSnack(context, '请输入正确的金额');
      return;
    }
    final typedAmount = parseYuanToCents(_amount) ?? 0;
    final fallbackBillAmount = _editingDetail?.bill.amount ?? 0;
    final billCents = typedAmount > 0 ? typedAmount : fallbackBillAmount;
    final draft = await showReimburseEditor(
      context,
      billAmountCents: billCents,
      refundedCents: _isEdit ? (_editingDetail?.refundedCents ?? 0) : _refundedCents,
      initialStatus: _reimburseStatus,
      initialAmountCents: _reimburseCents,
      initialDate: _reimburseAt,
      initialNote: _reimburseNote,
    );
    if (draft == null || !mounted) return;
    setState(() {
      _reimburseStatus = draft.status;
      _reimburseCents = draft.amountCents;
      _reimburseAt = draft.reimbursedAt;
      _reimburseNote = draft.note;
    });
  }

  Future<void> _pickRecurringDate({required bool end}) async {
    final initial = end ? (_recurringEndDate ?? _recurringStartDate) : _recurringStartDate;
    final picked = await showDatePicker(
      context: context,
      initialDate: initial,
      firstDate: DateTime(2000),
      lastDate: DateTime(2100),
    );
    if (picked == null || !mounted) return;
    setState(() {
      final d = dateOnly(picked);
      if (end) {
        _recurringEndDate = d;
      } else {
        _recurringStartDate = d;
        if (_recurringEndDate != null && _recurringEndDate!.isBefore(d)) {
          _recurringEndDate = null;
        }
      }
    });
  }

  Future<void> _openDiscountDialog() async {
    final c = context.colors;
    final paidNow = parseYuanToCents(_amount);
    final hasDiscount = _discountCents > 0 && _originalCents > 0;
    final origCtrl = TextEditingController(
      text: hasDiscount ? formatCents(_originalCents) : '',
    );
    final discCtrl = TextEditingController(
      text: hasDiscount ? formatCents(_discountCents) : '',
    );
    final paidCtrl = TextEditingController(
      text: hasDiscount
          ? formatCents(_originalCents - _discountCents)
          : (paidNow != null && paidNow > 0 ? formatCents(paidNow) : ''),
    );
    String? error;
    final result = await showDialog<_DiscountResult>(
      context: context,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (ctx, setDialogState) {
            void recalc(String edited) {
              final orig = parseYuanToCents(origCtrl.text);
              final disc = parseYuanToCents(discCtrl.text);
              final paid = parseYuanToCents(paidCtrl.text);
              if (edited == 'orig' && orig != null) {
                if (disc != null) {
                  final p = orig - disc;
                  paidCtrl.text = p >= 0 ? formatCents(p) : '';
                } else if (paid != null) {
                  final d = orig - paid;
                  discCtrl.text = d >= 0 ? formatCents(d) : '';
                }
              } else if (edited == 'disc' && disc != null) {
                if (orig != null) {
                  final p = orig - disc;
                  paidCtrl.text = p >= 0 ? formatCents(p) : '';
                } else if (paid != null) {
                  origCtrl.text = formatCents(paid + disc);
                }
              } else if (edited == 'paid' && paid != null) {
                if (orig != null) {
                  final d = orig - paid;
                  discCtrl.text = d >= 0 ? formatCents(d) : '';
                } else if (disc != null) {
                  origCtrl.text = formatCents(paid + disc);
                }
              }
              setDialogState(() => error = null);
            }

            Widget field(
              String label,
              String key,
              TextEditingController ctrl,
              String edited,
            ) {
              return Padding(
                padding: const EdgeInsets.only(bottom: 10),
                child: TextField(
                  key: ValueKey(key),
                  controller: ctrl,
                  keyboardType: const TextInputType.numberWithOptions(decimal: true),
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800, color: c.text),
                  decoration: InputDecoration(
                    labelText: label,
                    labelStyle: TextStyle(fontSize: 12, color: c.text2),
                    prefixText: '¥ ',
                    prefixStyle: TextStyle(fontSize: 15, color: c.text2),
                    filled: true,
                    fillColor: c.surface2,
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(12),
                      borderSide: BorderSide.none,
                    ),
                  ),
                  onChanged: (_) => recalc(edited),
                ),
              );
            }

            return AlertDialog(
              key: const ValueKey('discount-dialog'),
              backgroundColor: c.surface,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
              title: Text(
                '优惠设置',
                style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: c.text),
              ),
              content: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    field('优惠前的金额', 'discount-original-field', origCtrl, 'orig'),
                    field('优惠金额', 'discount-amount-field', discCtrl, 'disc'),
                    field('优惠后的金额', 'discount-paid-field', paidCtrl, 'paid'),
                    Text(
                      '只需填写其中任意两个金额，优惠统计可在月/年统计中，展开顶部收支数据查看',
                      style: TextStyle(fontSize: 10, color: c.text2, height: 1.45),
                    ),
                    if (error != null)
                      Padding(
                        padding: const EdgeInsets.only(top: 6),
                        child: Text(
                          error!,
                          style: TextStyle(fontSize: 11, color: c.dangerInk, fontWeight: FontWeight.w700),
                        ),
                      ),
                  ],
                ),
              ),
              actions: [
                if (hasDiscount)
                  TextButton(
                    key: const ValueKey('discount-clear'),
                    onPressed: () => Navigator.of(ctx).pop(const _DiscountResult(null, null, true)),
                    child: Text('不用优惠', style: TextStyle(color: c.text2)),
                  ),
                TextButton(
                  key: const ValueKey('discount-cancel'),
                  onPressed: () => Navigator.of(ctx).pop(),
                  child: Text('取消', style: TextStyle(color: c.text2)),
                ),
                TextButton(
                  key: const ValueKey('discount-confirm'),
                  onPressed: () {
                    final orig = parseYuanToCents(origCtrl.text);
                    final disc = parseYuanToCents(discCtrl.text);
                    final paid = parseYuanToCents(paidCtrl.text);
                    final bad = (origCtrl.text.trim().isNotEmpty && orig == null) ||
                        (discCtrl.text.trim().isNotEmpty && disc == null) ||
                        (paidCtrl.text.trim().isNotEmpty && paid == null);
                    if (bad) {
                      setDialogState(() => error = '请输入正确的金额');
                      return;
                    }
                    if (orig == null && disc == null && paid == null) {
                      Navigator.of(ctx).pop(const _DiscountResult(0, 0, true));
                      return;
                    }
                    if (paid == null || paid <= 0) {
                      setDialogState(() => error = '优惠后金额需要大于 0');
                      return;
                    }
                    if (orig != null && orig < paid) {
                      setDialogState(() => error = '优惠前金额不能小于优惠后金额');
                      return;
                    }
                    if (disc != null && disc < 0) {
                      setDialogState(() => error = '优惠金额不能为负数');
                      return;
                    }
                    final effDisc = disc ?? (orig != null ? orig - paid : 0);
                    final effOrig = orig ?? paid + effDisc;
                    if (effDisc > effOrig) {
                      setDialogState(() => error = '优惠金额不能超过优惠前金额');
                      return;
                    }
                    Navigator.of(ctx).pop(
                      _DiscountResult(effOrig, effDisc, false),
                    );
                  },
                  child: Text('确定', style: TextStyle(color: c.pInk, fontWeight: FontWeight.w800)),
                ),
              ],
            );
          },
        );
      },
    );
    if (!mounted || result == null) return;
    setState(() {
      if (result.cleared || result.discountCents == null || result.discountCents! <= 0) {
        _originalCents = 0;
        _discountCents = 0;
      } else {
        _discountCents = result.discountCents!;
        _originalCents = result.originalCents ?? 0;
        final paid = _originalCents - _discountCents;
        if (paid > 0) _amount = formatCents(paid);
      }
    });
  }

  // 缺失的选项不能当作用户清空了关联。异步保存取回账本后也要复核。
  static final _options = [
    membersProvider,
    accountsProvider,
    categoriesProvider,
    tagsProvider,
  ];

  bool get _optionsReady => _options.every((provider) {
    final data = ref.read(provider);
    return data.hasValue && !data.hasError;
  });

  /// 改好了，交回清单；[step] 是接着看上一笔、下一笔还是回清单。没核对完的照样能回去。
  Future<void> _finishDraft(int step) async {
    if (_saving) return;
    if (!_optionsReady) {
      showAppSnack(context, '记账选项还没读完，请稍后再试');
      return;
    }
    final cents = parseYuanToCents(_amount);
    if (cents == null || cents <= 0) {
      showAppSnack(context, _amount.isEmpty ? '先输入金额' : '请输入正确的金额');
      return;
    }
    final refunded = _type == _EntryMode.expense ? _refundedCents : 0;
    if (cents < refunded) {
      showAppSnack(context, '这笔已经退款 ${formatCents(refunded, withSymbol: true)}，金额不能比它少');
      return;
    }
    if (_type == _EntryMode.expense && _reimburseStatus == ReimburseStatus.done && _reimburseCents > cents - refunded) {
      showAppSnack(context, '报销金额不能超过账单金额');
      return;
    }
    FocusScope.of(context).unfocus();
    final categories = ref.read(categoriesProvider).value ?? const <Category>[];
    final categoryId = _isRefund || _categoryMissing ? null : _effectiveCategoryId(categories);
    final category = categories.where((x) => x.id == categoryId).firstOrNull;
    final prefill = widget.prefill!;
    final account = _resolveSelectedAccount(ref.read(accountsProvider).value ?? const []);
    final values = DraftValues(
      type: _type.name,
      amountCents: cents,
      amountConfirmed: _amountSettled,
      originalCents: _discountCents > 0 ? _originalCents : 0,
      discountCents: _discountCents,
      refundedCents: refunded,
      refundedAt: _refundedAt,
      category: category,
      categoryPath: category == null ? null : categoryPathName(category, categories).replaceAll(' / ', '/'),
      accountId: account?.id,
      accountName: account?.name ?? _account.trim(),
      member: _findMember(ref.read(membersProvider).value ?? const [], _memberId),
      occurredAt: prefill.occurredAt == null && _occurredAt == _openedAt ? null : _occurredAt,
      title: _titleCtrl.text.trim(),
      note: _noteCtrl.text.trim(),
      tags: [
        for (final t in ref.read(tagsProvider).value ?? const <Tag>[])
          if (_tagIds.contains(t.id)) t,
      ],
      imagePaths: [for (final d in _images) ?d.pickedPath],
      reimbursement: _type != _EntryMode.expense || _reimburseStatus == ReimburseStatus.none
          ? null
          : DraftReimbursement(
              status: _reimburseStatus,
              cents: _reimburseCents,
              at: _reimburseAt,
              note: _reimburseNote,
            ),
      remember: _remember,
    );
    setState(() => _saving = true);
    try {
      await widget.draft!.onDone(values, step);
    } catch (_) {
      if (mounted) showAppSnack(context, '草稿图片保存失败，请检查图片和存储空间后重试');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _save() async {
    if (_waitingForSource) return;
    if (!_optionsReady) {
      showAppSnack(context, '记账选项还没读完，请稍后再试');
      return;
    }
    if (widget.draft != null) return _finishDraft(0);
    if (_saving) return;
    final cents = parseYuanToCents(_amount);
    if (cents == null || cents <= 0) {
      showAppSnack(context, _amount.isEmpty ? '先输入金额' : '请输入正确的金额');
      return;
    }
    if (_needsAmountCheck) {
      showAppSnack(context, '先核对一下金额');
      return;
    }
    if (_needsCategory) {
      showAppSnack(context, '先选一个分类');
      return;
    }
    FocusScope.of(context).unfocus();
    setState(() => _saving = true);
    try {
      final refundedSoFar = _isEdit
          ? (_editingDetail?.refundedCents ?? 0)
          : (_type == _EntryMode.expense ? _refundedCents : 0);
      // 编辑时只拦这次弄出来的超额：同步留下的超额账单照样能改备注、调高金额。
      final saved = _isEdit ? _editingDetail?.bill : null;
      final lowered = saved == null || cents < saved.amount;
      final reimbursementTouched = saved == null ||
          saved.reimburseStatus != _reimburseStatus ||
          saved.reimbursedAmount != _reimburseCents;
      if (lowered && cents < refundedSoFar) {
        throw _ValidationError(
          '这笔已经退款 ${formatCents(refundedSoFar, withSymbol: true)}，金额不能比它少',
        );
      }
      final oldReimbursed = saved?.reimburseStatus == ReimburseStatus.done ? saved!.reimbursedAmount : 0;
      if (_reimburseStatus == ReimburseStatus.done && (lowered || reimbursementTouched)) {
        final eff = _reimburseCents > 0 ? _reimburseCents : cents - refundedSoFar;
        if (eff <= 0) throw _ValidationError('请填写报销金额');
        // 已经超额的账单，报销改低、只改备注照样能存。
        if (eff > cents - refundedSoFar && (lowered || eff > oldReimbursed)) {
          throw _ValidationError(
            refundedSoFar > 0
                ? '报销金额不能超过账单金额扣掉退款后的 ${formatCents(cents - refundedSoFar, withSymbol: true)}'
                : '报销金额不能超过账单金额',
          );
        }
      }
      final mediaStore = ref.read(mediaStoreProvider);
      // 图先存好再写账，账和图记录一起提交：中途出错什么都不留，再点保存不会记重。
      final db = ref.read(appDatabaseProvider);
      final billRepo = ref.read(billRepositoryProvider);
      final refundRepo = ref.read(refundRepositoryProvider);
      final attachRepo = ref.read(attachmentRepositoryProvider);
      final recurringRepo = ref.read(recurringRepositoryProvider);
      final ledger = await ref.read(ledgerRepositoryProvider).getDefaultLedger();

      if (!mounted) return;
      if (!_optionsReady) throw _ValidationError('记账选项还没读完，请稍后再试');
      final draftId = widget.prefill?.draftId;
      if (_isRefund) {
        final target = _refundBill;
        if (target == null) throw _ValidationError('先选择要退款的原账单');
        final remaining =
            target.bill.amount - target.refundedCents - target.reimbursedCents;
        final items = await importPickedImages(
          mediaStore,
          _images,
          kind: 'refund',
          reuseExisting: true,
        );
        if (!mounted) return;
        await db.transaction(() async {
          // 同一条草稿记过了（按账单或按退款），不再记一遍。
          final record = draftId == null ? null : await draftRecord(db, draftId, refund: true);
          if (record?.id != null) return;
          if (draftId != null && (await draftRecord(db, draftId)).id != null) return;
          if (cents > remaining) {
            throw _ValidationError('退款金额不能超过可退金额 ${formatCents(remaining, withSymbol: true)}');
          }
          final refundId = await refundRepo.addRefund(
                uuid: record?.uuid,
                billId: target.bill.id,
                amountCents: cents,
                occurredAt: _occurredAt,
                reason: _noteCtrl.text.trim(),
              );
          if (items.isNotEmpty) {
            await attachRepo.addAttachments(
                  ownerType: AttachmentOwnerType.refund,
                  ownerId: refundId,
                  items: items,
                );
          }
        });
        if (!mounted) return;
        _closeSaved();
        return;
      }

      final categories = ref.read(categoriesProvider).requireValue;
      final categoryId = _isTransfer ? _transferCategoryId : _effectiveCategoryId(categories);
      if (!_isTransfer && categoryId == null) throw _ValidationError('请选择分类');
      final billType = _isTransfer ? BillType.transfer : (_type == _EntryMode.income ? BillType.income : BillType.expense);
      final members = ref.read(membersProvider).value ?? const <Member>[];
      final effectiveMember = _findMember(members, _memberId) ??
          (_isTransfer ? null : _defaultMember(members));
      final note = _noteCtrl.text.trim();
      final title = _titleCtrl.text.trim();
      final tagIds = _tagIds.toList();
      final allAccounts = ref.read(accountsProvider).value ?? const <Account>[];
      final selectedAccount = _resolveSelectedAccount(allAccounts);
      if (_isTransfer && _accountId != null && selectedAccount == null) {
        throw _ValidationError('转账原账户已不可用，请重新选择账户');
      }
      final accountName = selectedAccount?.name ?? _account.trim();
      final accountId = selectedAccount?.id;

      if (!_isEdit) {
        String? billUuid;
        int? recurringRuleId;
        String? recurringOccurrence;
        var occurredAt = _occurredAt;
        final items = await importPickedImages(
          mediaStore,
          _images,
          kind: 'bill',
          reuseExisting: true,
        );
        if (!mounted) return;
        final billId = await db.transaction(() async {
          // 记完没来得及清掉草稿就被关了的，不再记一遍。
          final record = draftId == null ? null : await draftRecord(db, draftId);
          if (record?.id case final id?) return id;
          if (draftId != null) {
            if (await draftRefundedBill(db, draftId) case final id?) return id;
          }
          for (final stale in record?.staleRules ?? const <int>[]) {
            await recurringRepo.softDeleteRule(stale);
          }
          if (_recurringEnabled) {
            final end = _recurringEndDate;
            if (end != null && end.isBefore(_recurringStartDate)) {
              throw _ValidationError('周期结束日期不能早于开始日期');
            }
            final startKey = occurrenceDateKey(_recurringStartDate);
            final rule = await recurringRepo.createRule(
                  uuid: record?.ruleUuid,
                  ledgerId: ledger.id,
                  frequency: _recurringFrequency,
                  everyN: _recurringEveryN,
                  startDate: _recurringStartDate,
                  endDate: end,
                  type: billType,
                  amountCents: cents,
                  categoryId: categoryId,
                  account: accountName,
                  accountId: accountId,
                  note: note,
                  title: title,
                  memberId: effectiveMember?.id,
                  tagIds: tagIds,
                );
            recurringRuleId = rule.id;
            recurringOccurrence = startKey;
            billUuid = recurringBillUuid(rule.uuid, startKey);
            // 当前这笔账就是规则的第一期，保留原选择的时间。
            occurredAt = DateTime(
              _recurringStartDate.year,
              _recurringStartDate.month,
              _recurringStartDate.day,
              _occurredAt.hour,
              _occurredAt.minute,
              _occurredAt.second,
            );
          }
          final id = await billRepo.createBill(
                ledgerId: ledger.id,
                type: billType,
                amountCents: cents,
                categoryId: categoryId,
                account: accountName,
                accountId: accountId,
                occurredAt: occurredAt,
                note: note,
                title: title,
                merchant: widget.prefill?.merchant ?? _copiedMerchant,
                memberId: effectiveMember?.id,
                tagIds: tagIds,
                uuid: billUuid ?? record?.uuid,
                recurringRuleId: recurringRuleId,
                recurringOccurrence: recurringOccurrence,
                originalAmountCents: _discountCents > 0 ? _originalCents : 0,
                discountAmountCents: _discountCents,
                excluded: _excluded,
              );
          if (_reimburseStatus != ReimburseStatus.none) {
            final done = _reimburseStatus == ReimburseStatus.done;
            await billRepo.updateReimbursement(
                  billId: id,
                  status: _reimburseStatus,
                  reimbursedCents:
                      done ? (_reimburseCents > 0 ? _reimburseCents : cents - refundedSoFar) : null,
                  reimbursedAt: done ? _reimburseAt : null,
                  reimburseNote: done ? _reimburseNote : '',
                );
          }
          if (refundedSoFar > 0) {
            await refundRepo.addRefund(
                  billId: id,
                  amountCents: refundedSoFar,
                  occurredAt: _refundedAt ?? DateTime.now(),
                  reason: '记账时已退款',
                );
          }
          if (items.isNotEmpty) {
            await attachRepo.addAttachments(
                  ownerType: AttachmentOwnerType.bill,
                  ownerId: id,
                  items: items,
                );
          }
          return id;
        });
        if (_remember && _memoryOn) {
          try {
            await AiPreferencesRepository(db).learnFromSavedBillId(billId: billId, owner: _aiOwner);
          } catch (_) {
            // 账已经记好了，没记住这家店不影响。
          }
        }
        if (!mounted) return;
        final now = DateTime.now();
        final outside = occurredAt.year != now.year || occurredAt.month != now.month;
        final router = GoRouter.of(context);
        // 记完账弹一条可点的通知：点「查看账单」直接跳到刚记的这笔。
        showAppSnack(
          context,
          outside
              ? '已记到 ${occurredAt.year}年${occurredAt.month}月，主页切换月份可以看到'
              : '已记好一笔',
          actionLabel: '查看账单',
          onAction: () => router.push(AppRoutes.billDetailPath(billId)),
        );
        // 数据已经提交，通知来源页面失败也不能让用户再存一次。
        try {
          widget.onCreated?.call(billId);
        } catch (_) {
          if (mounted) showAppSnack(context, '账单已保存，来源页面未更新，请勿重复记账');
        }
        if (!mounted) return;
        _closeSaved();
        return;
      }

      // 编辑已有账单
      final billId = widget.editBillId!;
      final newImages = await importPickedImages(mediaStore, _images, kind: 'bill');
      if (!mounted) return;
      await db.transaction(() async {
        // 金额和报销一起改时两边都要过校验：改低金额先存报销（腾出额度），否则先存金额。
        final original = _editingDetail!;
        await billRepo.checkEditSource(original);
        final lowering = cents < original.bill.amount;
        Future<void> saveBill() => billRepo.updateBill(
          id: billId,
          type: billType,
          amountCents: cents,
          categoryId: categoryId,
          account: accountName,
          accountId: accountId,
          occurredAt: _occurredAt,
          note: note,
          merchant: _editingDetail?.bill.merchant ?? '',
          title: title,
          memberId: effectiveMember?.id,
          tagIds: tagIds,
          originalAmountCents: _discountCents > 0 ? _originalCents : 0,
          discountAmountCents: _discountCents,
          excluded: _excluded,
        );
        if (!lowering) await saveBill();
        final originalBill = _editingDetail?.bill;
        final done = _reimburseStatus == ReimburseStatus.done;
        final nextReimbCents = done ? (_reimburseCents > 0 ? _reimburseCents : cents) : 0;
        final nextNote = done ? _reimburseNote.trim() : '';
        final nextAt = done ? _reimburseAt : null;
        final reimbChanged = originalBill == null ||
            originalBill.reimburseStatus != _reimburseStatus ||
            (done &&
                (originalBill.reimbursedAmount != nextReimbCents ||
                    originalBill.reimburseNote != nextNote ||
                    originalBill.reimbursedAt != nextAt));
        if (reimbChanged) {
          await billRepo.updateReimbursement(
            billId: billId,
            status: _reimburseStatus,
            reimbursedCents: done ? nextReimbCents : null,
            reimbursedAt: nextAt,
            reimburseNote: nextNote,
          );
        }
        if (lowering) await saveBill();
        await saveEditedImages(
          attachments: attachRepo,
          mediaStore: mediaStore,
          ownerType: AttachmentOwnerType.bill,
          ownerId: billId,
          originals: _originalAttachments,
          images: _images,
          kind: 'bill',
          imported: newImages,
        );
      });
      if (!mounted) return;
      Navigator.of(context).pop(true);
    } on EditConflict catch (e) {
      if (mounted) showAppSnack(context, e.message);
    } on _ValidationError catch (e) {
      if (mounted) showAppSnack(context, e.message);
    } on ArgumentError catch (e) {
      if (mounted) showAppSnack(context, '保存失败：${e.message}');
    } on BillAmountLimitError catch (e) {
      // 打开页面之后又有了新的退款或报销。
      if (mounted) showAppSnack(context, e.message);
    } catch (_) {
      if (mounted) showAppSnack(context, '保存失败，请检查账单和图片后重试');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Member? _findMember(List<Member> members, int? id) {
    if (id == null) return null;
    for (final m in members) {
      if (m.id == id) return m;
    }
    return null;
  }

  /// 疑似记重的已有账单；看过以后删掉的就不再列。
  late List<AiDuplicateMatch> _duplicates = widget.prefill?.duplicates ?? const [];

  Future<void> _recheckDuplicates() async {
    final repo = ref.read(billRepositoryProvider);
    final left = [
      for (final m in _duplicates)
        if (await repo.getBillDetail(m.billId) != null) m,
    ];
    if (mounted) setState(() => _duplicates = left);
  }

  Widget _textLink(AppColors c, String key, String label, VoidCallback? onTap) => InkWell(
    key: ValueKey(key),
        borderRadius: BorderRadius.circular(8),
    onTap: onTap,
      child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
      child: Text(
        label,
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w800,
                color: c.pInk),
      ),
    ),
  );

  /// 有异常才提示：疑似重复、少认了几笔、可能该拆开。
  Widget _buildPrefillTop(AppColors c, BillPrefill p) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 16),
    child: Column(
      children: [
        // 识别结果没存到手机上：只认出一笔时直接到这一页，也要说一声。
        if (p.draftId != null &&
            ref.watch(aiJobsProvider).any(
              (j) => j.draftUnsaved && (j.drafts?.any((d) => d.id == p.draftId) ?? false),
            ))
          const Padding(
            padding: EdgeInsets.only(top: 8),
            child: NoticeBox(aiDraftUnsavedNotice, tone: NoticeTone.warning),
          ),
        if (_duplicates.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: DuplicateBills(matches: _duplicates, onClosed: _recheckDuplicates),
          ),
          if (p.unreadDrafts > 0)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: NoticeBox('还有 ${p.unreadDrafts} 笔没认出金额', tone: NoticeTone.warning),
          ),
        if (p.unreadImages.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: NoticeBox(p.unreadImages, key: const ValueKey('add-bill-unread-images'), tone: NoticeTone.warning),
          ),
        if (p.canSplit)
          _textLink(
            c,
            'add-bill-split',
            '拆成多笔',
            _saving
                  ? null
                  : () => Navigator.of(context).pop(BillPrefill.splitResult),
          ),
        ],
      ),
    );

  Member? _defaultMember(List<Member> members) {
    for (final m in members) {
      if (m.isDefault) return m;
    }
    return members.isEmpty ? null : members.first;
  }

  Future<void> _close() async {
    if (_saving) return;
    if (_hasUnsavedChanges) {
      FocusScope.of(context).unfocus();
      if (!await _confirmDiscard() || !mounted) return;
    }
    if (Navigator.of(context).canPop()) {
      Navigator.of(context).pop();
    } else {
      context.go('/');
    }
  }

  // ---------------------------------------------------------------------------
  // Build
  // ---------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final failedOptions = [
      for (final provider in _options)
        if (ref.watch(provider).hasError) provider,
    ];
    if (_waitingForSource || failedOptions.isNotEmpty) {
      return _withDiscardGuard(Scaffold(
        backgroundColor: c.bg,
        appBar: AppBar(
          leading: IconButton(icon: const Icon(Icons.close_rounded), onPressed: _close, tooltip: '关闭'),
          title: Text(_isEdit ? '编辑账单' : (_isCopy ? '复制账单' : '记一笔')),
        ),
        body: failedOptions.isNotEmpty
            ? LoadFailure(
                message: '记账选项加载失败',
                onRetry: () {
                  for (final provider in failedOptions) {
                    ref.invalidate(provider);
                  }
                },
              )
            : _sourceFailed
            ? LoadFailure(
                message: '原账单加载失败',
                onRetry: () {
                  if (!_sourceFailed) return;
                  setState(() => _sourceFailed = false);
                  if (_isEdit) {
                    _loadForEdit();
                  } else {
                    _loadForCopy();
                  }
                },
              )
            : const Center(child: CircularProgressIndicator()),
      ));
    }
    final members = ref.watch(membersProvider).value ?? const <Member>[];
    final allCategories = ref.watch(categoriesProvider).value ?? const <Category>[];
    final categories = _isEdit
        ? allCategories
        : allCategories.where((c) => !c.hidden).toList();
    final tags = ref.watch(tagsProvider).value ?? const <Tag>[];
    final allAccounts = ref.watch(accountsProvider).value ?? const <Account>[];
    final selectedAccount = _resolveSelectedAccount(allAccounts);
    final accountLabel = selectedAccount?.name ??
        (_account.trim().isNotEmpty ? _account.trim() : '选择账户');

    final kindCategories =
        categories.where((x) => x.kind == _categoryKind).toList();
    final tops = kindCategories.where((x) => x.parentId == null).toList();
    if (!_catInit && !_isEdit && tops.isNotEmpty) {
      _catInit = true;
      final first = tops.first;
      final children = kindCategories.where((x) => x.parentId == first.id).toList();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        setState(() {
          _level1Id ??= first.id;
          _level2Id ??= children.isNotEmpty ? children.first.id : null;
        });
      });
    }
    final l1Id = tops.any((x) => x.id == _level1Id)
        ? _level1Id
        : (tops.isNotEmpty ? tops.first.id : null);
    final level2 = kindCategories.where((x) => x.parentId == l1Id).toList();
    final l2Selected = level2.any((x) => x.id == _level2Id) ? _level2Id : null;
    final selectedMember =
        _findMember(members, _memberId) ?? (_isTransfer ? null : _defaultMember(members));
    var currentCategoryName = '';
    if (l2Selected != null) {
      for (final cat in level2) {
        if (cat.id == l2Selected) currentCategoryName = cat.name;
      }
    } else if (l1Id != null) {
      for (final cat in tops) {
        if (cat.id == l1Id) currentCategoryName = cat.name;
      }
    }

    final typeOptions = _isTransfer
        ? const [(_EntryMode.transfer, '转账')]
        : _isEdit
        ? const [(_EntryMode.expense, '支出'), (_EntryMode.income, '收入')]
        : const [
            (_EntryMode.expense, '支出'),
            (_EntryMode.income, '收入'),
            (_EntryMode.refund, '退款'),
          ];

    final readOnly = ref.watch(ledgerReadOnlyReasonProvider);
    final page = Scaffold(
      backgroundColor: c.bg,
      resizeToAvoidBottomInset: true,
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
                      icon: Icons.close_rounded,
                      tooltip: '关闭',
                      onTap: _close,
                    ),
                    Expanded(
                      child: Center(
                        child: Text(
                          widget.draft?.title ?? (_isEdit ? '编辑账单' : (_isCopy ? '复制账单' : '记一笔')),
                          style: TextStyle(
                            fontSize: 17,
                            fontWeight: FontWeight.w800,
                            color: c.text,
                          ),
                        ),
                      ),
                    ),
                    // 底部有大的保存按钮时，这里就不重复放了。
                    if (_keypadOpen || _typingText)
                      CandyPillButton(
                      label: _saving ? '保存中…' : (widget.draft == null ? '保存' : '改好了'),
                      height: 30,
                      onTap: _saving || readOnly != null ? null : _save,
                    )
                    else
                      const SizedBox(width: 36),
                  ],
                ),
              ),
            ),
            if (readOnly != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 6),
                child: NoticeBox(readOnly, tone: NoticeTone.warning),
              ),
            Expanded(
              child: SingleChildScrollView(
                padding: const EdgeInsets.only(top: 2, bottom: 16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Center(
                      child: _TypeSeg(
                        options: typeOptions,
                        value: _type,
                        onChanged: _onTypeChanged,
                      ),
                    ),
                    if (widget.prefill case final p?) _buildPrefillTop(c, p),
                    // 复制账单主要就是换图，图片放最前面。
                    if (_isCopy && !_isRefund) ...[
                      const Padding(
                        padding: EdgeInsets.fromLTRB(16, 8, 16, 0),
                        child: NoticeBox('内容和图片已照原账单填好，时间是现在。换掉订单截图、核对金额后保存。'),
                      ),
                      _buildImagesSection(c),
                    ],
                    _buildAmountRow(c),
                    if (widget.prefill?.amountReview case final review? when !_isRefund)
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 16),
                        child: AmountReviewCard(
                          review: review,
                          amountCents: widget.prefill!.amountCents,
                          confirmed: _amountSettled,
                          onPick: _pickAmount,
                          onEdit: _editAmount,
                          onOpenImage: (i) => openViewerImages(
                            context,
                            images: [ViewerImage.file(review.imagePaths[i])],
                            mediaStore: ref.read(mediaStoreProvider),
                          ),
                        ),
                      ),
                    if (!_isRefund &&
                        _type == _EntryMode.expense &&
                        (!_compact || _discountCents > 0))
                      _buildDiscountChip(c),
                    if (_type == _EntryMode.expense && !_isEdit && _refundedCents > 0) _buildRefundedChip(),
                    if (_isRefund) ...[
                      _buildRefundSection(c),
                      _buildMetaSection(c, selectedMember, members, accountLabel, selectedAccount),
                    ] else ...[
                      if (_isTransfer)
                        const Padding(
                          padding: EdgeInsets.fromLTRB(16, 8, 16, 0),
                          child: NoticeBox('转账保留原分类，不计入收入或支出。'),
                        )
                      else if (_compact && !_categoryOpen)
                        _buildCategorySummary(c, tops, l1Id, level2, l2Selected)
                      else
                        _buildCategorySection(c, kindCategories, tops, l1Id, level2, l2Selected),
                      _buildMetaSection(c, selectedMember, members, accountLabel, selectedAccount),
                      _buildTagsSection(c, tags),
                      _buildTitleField(c, _isTransfer ? '转账' : currentCategoryName),
                    ],
                    _buildNoteField(c),
                    if (!_isCopy || _isRefund) _buildImagesSection(c),
                    if (_compact && !_isRefund && !_isTransfer) _buildMoreToggle(c),
                    if (!_isRefund && !_isTransfer && (!_compact || _moreOpen)) ...[
                      if (_compact && _type == _EntryMode.expense && _discountCents == 0)
                        _buildDiscountChip(c),
                      if (_compact && _type == _EntryMode.expense && _refundedCents == 0) _buildRefundedChip(),
                      _buildReimburseSection(c),
                      _buildExcludedSection(c),
                      if (!_isEdit && widget.draft == null) _buildRecurringSection(c),
                    ],
                  ],
                ),
              ),
            ),
            if (_keypadOpen && !_typingText)
              _CandyKeypad(
                  onKey: _onKey,
                  onCollapse: () => setState(() => _keypadOpen = false)),
          ],
        ),
                ),
      // 放在这里，弹出的提示会显示在它上面，不会挡住保存按钮。
      bottomNavigationBar: _keypadOpen || _typingText
          ? null
          : _buildConfirmBar(
                  c,
                  [
                    if (!_needsCategory && currentCategoryName.isNotEmpty) currentCategoryName,
                    if (accountLabel.isNotEmpty) accountLabel,
                  ].join(' · '),
                ),
    );
    return _withDiscardGuard(page);
  }

  Widget _withDiscardGuard(Widget page) {
    return PopScope<Object?>(
      // 系统返回键 / 返回手势也走「未保存提醒」；保存成功用 Navigator.pop 直接关闭，不受影响。
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _close();
      },
      child: AbsorbPointer(absorbing: _saving, child: page),
    );
  }

  /// 核对时选了截图上的一个金额；和认出来的不一样时，优惠不一定还对，跟着算一遍。
  void _pickAmount(int cents) => setState(() {
    if (cents != widget.prefill!.amountCents) {
      _amount = formatCents(cents);
      final norm = normalizeAiDiscount(
        type: _type.name,
        amountCents: cents,
        originalCents: _originalCents,
        discountCents: _discountCents,
      );
      _originalCents = norm.originalCents;
      _discountCents = norm.discountCents;
    }
    _amountConfirmed = true;
  });

  void _editAmount() {
    FocusScope.of(context).unfocus();
    if (!_keypadOpen) setState(() => _keypadOpen = true);
  }

  Widget _buildAmountRow(AppColors c) {
    final row = SizedBox(
      height: 56,
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Padding(
            padding: const EdgeInsets.only(bottom: 4),
            child: Text(
              '¥',
              style: TextStyle(fontSize: 20, fontWeight: FontWeight.w800, color: c.text2),
            ),
          ),
          const SizedBox(width: 3),
          Text(
            _amount.isEmpty ? '0' : _amount,
            style: TextStyle(
              fontSize: 40,
              fontWeight: FontWeight.w800,
              color: _needsAmountCheck ? c.dangerInk : c.text,
              height: 1.25,
              letterSpacing: -0.5,
            ),
          ),
          const SizedBox(width: 4),
          if (!_keypadOpen)
            Icon(Icons.edit_outlined, size: 14, color: c.text2)
          else if (!_typingText)
            Container(width: 2, height: 30, decoration: BoxDecoration(color: c.primary, borderRadius: BorderRadius.circular(2))),
        ],
      ),
    );
    // 点金额：收起系统键盘，换回金额键盘。
    return GestureDetector(
      key: const ValueKey('add-bill-amount'),
      behavior: HitTestBehavior.opaque,
      onTap: _editAmount,
      child: row,
    );
  }

  Widget _buildRefundedChip() => RefundedChip(
        amountCents: parseYuanToCents(_amount) ?? 0,
        refundedCents: _refundedCents,
        onChanged: (v) => setState(() => _refundedCents = v),
      );

  Widget _buildDiscountChip(AppColors c) {
    final has = _discountCents > 0 && _originalCents > 0;
    return Padding(
      padding: const EdgeInsets.only(top: 2, bottom: 2),
      child: Center(
        child: GestureDetector(
          key: const ValueKey('add-bill-discount-button'),
          behavior: HitTestBehavior.opaque,
          onTap: _openDiscountDialog,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
            decoration: BoxDecoration(
              color: has ? c.c4Tint : c.surface2,
              borderRadius: BorderRadius.circular(999),
              border: Border.all(color: has ? c.pLine : c.border),
            ),
            child: has
                ? Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.local_offer_outlined, size: 12, color: c.pInk),
                      const SizedBox(width: 4),
                      Text(
                        '原价 ${formatCents(_originalCents, withSymbol: true)} · 已优惠 ${formatCents(_discountCents, withSymbol: true)}',
                        key: const ValueKey('add-bill-discount-summary'),
                        style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w800, color: c.pInk),
                      ),
                      const SizedBox(width: 4),
                      Icon(Icons.edit_outlined, size: 11, color: c.pInk),
                    ],
                  )
                : Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.local_offer_outlined, size: 12, color: c.text2),
                      const SizedBox(width: 4),
                      Text(
                        '添加优惠（原价 / 优惠金额）',
                        style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w700, color: c.text2),
                      ),
                    ],
                  ),
          ),
        ),
      ),
    );
  }

  Widget _buildCategorySection(
    AppColors c,
    List<Category> allKindCats,
    List<Category> tops,
    int? l1Id,
    List<Category> level2,
    int? l2Selected,
  ) {
    Category? l1;
    for (final x in tops) {
      if (x.id == l1Id) l1 = x;
    }
    return Padding(
      key: const ValueKey('add-bill-category-section'),
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 2),
            child: Row(
              children: [
                Text(
                  _needsCategory
                      ? '选一个分类'
                      : (l1 == null ? '分类' : '分类 · ${l1.name}'),
                  style: TextStyle(fontSize: 12, fontWeight: FontWeight.w800, color: c.text),
                ),
                const Spacer(),
                GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () => context.push(
                    AppRoutes.settingsCategoriesPath(
                      kind: _categoryKind == CategoryKind.income ? 'income' : 'expense',
                    ),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        '管理图标',
                        style: TextStyle(fontSize: 9.5, fontWeight: FontWeight.w800, color: c.pInk),
                      ),
                      Icon(Icons.chevron_right_rounded, size: 12, color: c.pInk),
                    ],
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 4),
          CategoryGridPicker(
            keyPrefix: 'add-bill-cat',
            categories: orderCategoriesForGrid(
              allKindCats,
              _categoryKind,
            ),
            selectedId: _needsCategory ? null : (l2Selected ?? l1Id),
            onSelected: (cat) {
              setState(() {
                _catInit = true;
                if (cat.parentId == null) {
                  final children = level2For(cat.id);
                  if (_level1Id != cat.id) {
                    _level1Id = cat.id;
                    _level2Id = children.isNotEmpty ? children.first.id : null;
                  }
                } else {
                  _level1Id = cat.parentId;
                  _level2Id = cat.id;
                }
                _categoryMissing = false;
                // 选到最后一级就收起来，回到只看结果的样子。
                if (cat.parentId != null || level2For(cat.id).isEmpty) {
                  _categoryOpen = false;
                }
              });
            },
            onAddChild: _quickAddChild,
            onEdit: () => context.push(
              AppRoutes.settingsCategoriesPath(
                kind: _categoryKind == CategoryKind.income ? 'income' : 'expense',
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// AI 填好后只显示选中的分类，点「换」再展开整个网格。
  Widget _buildCategorySummary(
    AppColors c,
    List<Category> tops,
    int? l1Id,
    List<Category> level2,
    int? l2Selected,
  ) {
    final l1 = tops.where((x) => x.id == l1Id).firstOrNull;
    final l2 = level2.where((x) => x.id == l2Selected).firstOrNull;
    final shown = l2 ?? l1;
    return Padding(
      key: const ValueKey('add-bill-category-section'),
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
      child: Material(
        color: c.surface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(14),
          side: BorderSide(color: c.border),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: const ValueKey('add-bill-category-change'),
          onTap: () => setState(() => _categoryOpen = true),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 9, 10, 9),
            child: Row(
              children: [
                if (shown != null) ...[
                  CategoryIcon(iconRef: shown.iconRef, iconType: shown.iconType, size: 26),
                  const SizedBox(width: 9),
                ],
                Expanded(
                  child: Text(
                    l1 == null
                        ? '选分类'
                        : (l2 == null ? l1.name : '${l1.name} / ${l2.name}'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 14, fontWeight: FontWeight.w800, color: c.text),
                  ),
                ),
                Text('换', style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w800, color: c.pInk)),
                Icon(Icons.expand_more_rounded, size: 17, color: c.pInk),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 不常用的项目（优惠、报销、周期）默认收起。
  Widget _buildMoreToggle(AppColors c) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
      child: InkWell(
        key: const ValueKey('add-bill-more-toggle'),
        borderRadius: BorderRadius.circular(10),
        onTap: () => setState(() => _moreOpen = !_moreOpen),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Text(
                _moreOpen ? '收起' : widget.draft == null ? '更多：优惠、退款、报销、不计入收支、周期记账' : '更多：优惠、退款、报销、不计入收支',
                style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700, color: c.text2),
              ),
              Icon(
                _moreOpen ? Icons.expand_less_rounded : Icons.expand_more_rounded,
                size: 17,
                color: c.text2,
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildConfirmBar(AppColors c, String rememberAs) {
    return SafeArea(
      top: false,
      child: Container(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 10),
        decoration: BoxDecoration(
          color: c.surface,
          border: Border(top: BorderSide(color: c.border)),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (_compact && _memoryOn && !_isRefund && _rememberName.isNotEmpty)
              AiRememberRow(
                key: const ValueKey('add-bill-remember'),
                name: _rememberName,
                as: rememberAs,
                value: _remember,
                onChanged: (v) => setState(() => _remember = v),
              ),
            if (widget.draft case final slot?)
              _buildDraftSteps(c, slot)
            else
            SizedBox(
              width: double.infinity,
              height: 46,
              child: FilledButton(
                key: const ValueKey('add-bill-confirm'),
                onPressed: _saving ||
                        _needsAmountCheck ||
                        _needsCategory || ref.watch(ledgerReadOnlyReasonProvider) != null
                    ? null
                    : _save,
                child: Text(
                  _saving ? '保存中…' : _needsAmountCheck
                      ? '先核对金额'
                      : (_needsCategory ? '先选一个分类' : (_compact ? '记下这笔' : '保存')),
                  style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w800),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildDraftSteps(AppColors c, DraftSlot slot) {
    Widget arrow(String key, IconData icon, String label, bool on, int step) => SizedBox(
      width: 52,
      height: 46,
      child: IconButton(
        key: ValueKey(key),
        tooltip: label,
        style: IconButton.styleFrom(
          backgroundColor: c.surface2,
          shape: StadiumBorder(side: BorderSide(color: c.border)),
        ),
        icon: Icon(icon, size: 22, color: on ? c.text : c.text2.withValues(alpha: 0.35)),
        onPressed: on ? () => _finishDraft(step) : null,
      ),
    );
    return Row(
      children: [
        arrow('draft-previous', Icons.chevron_left_rounded, '上一笔', slot.hasPrevious, -1),
        const SizedBox(width: 8),
        Expanded(
          child: SizedBox(
            height: 46,
            child: FilledButton(
              key: const ValueKey('add-bill-confirm'),
              onPressed: () => _finishDraft(0),
              child: const Text('改好了', style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800)),
            ),
          ),
        ),
        const SizedBox(width: 8),
        arrow('draft-next', Icons.chevron_right_rounded, '下一笔', slot.hasNext, 1),
      ],
    );
  }

  /// 记一笔时直接在某个一级分类下新增二级分类（默认图标，之后可在分类设置里换）。
  Future<void> _quickAddChild(Category top) async {
    final ctrl = TextEditingController();
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) {
        final c = ctx.colors;
        return AlertDialog(
          backgroundColor: c.surface,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
          title: Text('在「${top.name}」下新增分类',
              style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: c.text)),
          content: TextField(
            key: const ValueKey('add-bill-new-category-field'),
            controller: ctrl,
            autofocus: true,
            maxLength: 16,
            decoration: const InputDecoration(hintText: '分类名称', counterText: ''),
            onSubmitted: (v) => Navigator.of(ctx).pop(v.trim()),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.of(ctx).pop(), child: const Text('取消')),
            TextButton(
              key: const ValueKey('add-bill-new-category-confirm'),
              onPressed: () => Navigator.of(ctx).pop(ctrl.text.trim()),
              child: const Text('新增'),
            ),
          ],
        );
      },
    );
    if (!mounted || name == null || name.isEmpty) return;
    try {
      final ledger = await ref.read(ledgerRepositoryProvider).getDefaultLedger();
      final id = await ref.read(categoryRepositoryProvider).createCategory(
            ledgerId: ledger.id,
            name: name,
            parentId: top.id,
            kind: top.kind,
          );
      if (!mounted) return;
      setState(() {
        _catInit = true;
        _level1Id = top.id;
        _level2Id = id;
      });
    } catch (e) {
      if (!mounted) return;
      var msg = e.toString();
      for (final prefix in ['Bad state: ', 'Invalid argument(s): ']) {
        if (msg.startsWith(prefix)) msg = msg.substring(prefix.length);
      }
      showAppSnack(context, '新增分类失败：$msg');
    }
  }

  List<Category> level2For(int parentId) {
    final categories = ref.read(categoriesProvider).value ?? const <Category>[];
    return categories.where((x) => x.parentId == parentId).toList();
  }

  /// 多笔核对里的退款：可以退到一起核对的另一笔，由清单那边来选。
  Widget _buildDraftRefund(AppColors c, DraftSlot slot) => Padding(
    padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
    child: Material(
      color: c.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: c.border),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        key: const ValueKey('draft-refund-target'),
        onTap: () async {
          final picked = await slot.onPickRefund();
          if (picked != null && mounted) setState(() => _refundTitle = picked);
        },
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
          child: Row(
            children: [
              Icon(Icons.receipt_long_outlined, size: 20, color: c.text2),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  _refundTitle == null ? '选一下退的是哪笔' : '退到「$_refundTitle」',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: c.text),
                ),
              ),
              Icon(Icons.chevron_right_rounded, size: 18, color: c.text2),
            ],
          ),
        ),
      ),
    ),
  );

  Widget _buildRefundSection(AppColors c) {
    if (widget.draft case final slot?) return _buildDraftRefund(c, slot);
    final target = _refundBill;
    final remaining = target == null
        ? 0
        : target.bill.amount - target.refundedCents - target.reimbursedCents;
    final title =
        target == null ? '' : billDisplayTitle(target.bill, target.category);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 2),
            child: Text('原账单', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w800, color: c.text)),
          ),
          const SizedBox(height: 6),
          Material(
            color: c.surface,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(12),
              side: BorderSide(color: c.border),
            ),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: _pickRefundBill,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
                child: target == null
                    ? Row(
                        children: [
                          Icon(Icons.receipt_long_outlined, size: 20, color: c.text2),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              '选择要退款的账单',
                              style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700, color: c.text2),
                            ),
                          ),
                          Icon(Icons.chevron_right_rounded, size: 18, color: c.text2),
                        ],
                      )
                    : Row(
                        children: [
                          CategoryIconBox(category: target.category, size: 34),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(title, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w800, color: c.text)),
                                const SizedBox(height: 2),
                                Text(
                                  '可退 ${formatCents(remaining, withSymbol: true)} · 原价 ${formatCents(target.bill.amount, withSymbol: true)} · 已退 ${formatCents(target.refundedCents, withSymbol: true)}',
                                  style: TextStyle(fontSize: 9.5, fontWeight: FontWeight.w600, color: c.text2),
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(width: 6),
                          Text('更换', style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w800, color: c.pInk)),
                        ],
                      ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildTagsSection(AppColors c, List<Tag> tags) {
    String? parentNameOf(Tag t) {
      if (t.parentId == null) return null;
      for (final p in tags) {
        if (p.id == t.parentId) return p.name;
      }
      return null;
    }

    final selectedTags = [for (final t in tags) if (_tagIds.contains(t.id)) t];
    return Padding(
      key: const ValueKey('add-bill-tags-section'),
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 2),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    '标签',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w800,
                      color: c.text,
                    ),
                  ),
                ),
                GestureDetector(
                  key: const ValueKey('add-tag-button'),
                  behavior: HitTestBehavior.opaque,
                  onTap: () {
                    _addTag();
                  },
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 4,
                    ),
                    child: Text(
                      '＋ 新标签',
                      style: TextStyle(
                        fontSize: 9.5,
                        fontWeight: FontWeight.w800,
                        color: c.pInk,
                      ),
                    ),
                  ),
                ),
                GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () => context.push(AppRoutes.settingsTags),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 4,
                      vertical: 4,
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          '管理标签',
                          style: TextStyle(
                            fontSize: 9.5,
                            fontWeight: FontWeight.w800,
                            color: c.pInk,
                          ),
                        ),
                        Icon(
                          Icons.chevron_right_rounded,
                          size: 12,
                          color: c.pInk,
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 5),
          if (selectedTags.isEmpty)
            GestureDetector(
              key: const ValueKey('add-bill-tags-open'),
              behavior: HitTestBehavior.opaque,
              onTap: _openTagPicker,
              child: Container(
                width: double.infinity,
                height: 38,
                padding: const EdgeInsets.symmetric(horizontal: 10),
                decoration: BoxDecoration(
                  color: c.surface2,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: c.border),
                ),
                child: Row(
                  children: [
                    Icon(Icons.sell_outlined, size: 15, color: c.text2),
                    const SizedBox(width: 6),
                    Text(
                      '选择标签',
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w700,
                        color: c.text2,
                      ),
                    ),
                    const Spacer(),
                    Icon(
                      Icons.chevron_right_rounded,
                      size: 16,
                      color: c.text2,
                    ),
                  ],
                ),
              ),
            )
          else
            GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: _openTagPicker,
              child: Container(
              key: const ValueKey('add-bill-selected-tags'),
              width: double.infinity,
              padding: const EdgeInsets.fromLTRB(8, 6, 8, 7),
              decoration: BoxDecoration(
                color: c.pTint,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: c.pLine.withValues(alpha: 0.6)),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(
                        Icons.check_circle_rounded,
                        size: 13,
                        color: c.pInk,
                      ),
                      const SizedBox(width: 3),
                      Expanded(
                        child: Text(
                          '已选 ${selectedTags.length} 个标签（点标签可取消）',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 9.5,
                            fontWeight: FontWeight.w800,
                            color: c.pInk,
                          ),
                        ),
                      ),
                      GestureDetector(
                        key: const ValueKey('add-bill-tags-open'),
                        behavior: HitTestBehavior.opaque,
                        onTap: _openTagPicker,
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 3,
                            vertical: 2,
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                '选择',
                                style: TextStyle(
                                  fontSize: 9.5,
                                  fontWeight: FontWeight.w800,
                                  color: c.pInk,
                                ),
                              ),
                              Icon(
                                Icons.chevron_right_rounded,
                                size: 12,
                                color: c.pInk,
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 5),
                  Wrap(
                    spacing: 5,
                    runSpacing: 4,
                    children: [
                      for (final t in selectedTags)
                        TagPill(
                          key: ValueKey('selected-tag-${t.id}'),
                          name: t.name,
                          parentName: parentNameOf(t),
                          emoji: t.emoji,
                          color: t.color,
                          selected: true,
                          compact: true,
                          onTap: () => _toggleTag(t.id),
                        ),
                    ],
                  ),
                ],
              ),
            ),
            ),
        ],
      ),
    );
  }

  Widget _buildMetaSection(
    AppColors c,
    Member? selectedMember,
    List<Member> members,
    String accountLabel,
    Account? account,
  ) {
    final myMemberUuid = ref.watch(ledgerIdentityProvider).memberUuid;
    return Padding(
      key: const ValueKey('add-bill-meta-section'),
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
      child: Wrap(
        spacing: 6,
        runSpacing: 6,
        children: [
          if (!_isRefund)
            _MetaChip(
              key: const ValueKey('add-bill-account-chip'),
              icon: account == null ? Icons.account_balance_wallet_outlined : null,
              leading: account == null ? null : AccountKindIcon(account.kind, size: 18, colorSlot: account.colorSlot),
              label: accountLabel,
              onTap: _pickAccount,
            ),
          _MetaChip(
            icon: Icons.calendar_today_outlined,
            label: '${_occurredAt.month}-${_occurredAt.day} ${weekdaysZh[_occurredAt.weekday - 1]} ${timeLabel(_occurredAt)}',
            onTap: _pickDateTime,
          ),
          if (!_isRefund)
            _MetaChip(
              leading: MiniAvatar(
                name: memberAvatarName(selectedMember, myMemberUuid),
                slot: selectedMember?.colorSlot ?? 0,
                size: 16,
              ),
              label: memberRecorderLabel(selectedMember, myMemberUuid),
              onTap: () => _pickMember(members),
            ),
        ],
      ),
    );
  }

  Widget _buildReimburseSection(AppColors c) {
    final label = switch (_reimburseStatus) {
      ReimburseStatus.none => '不报销',
      ReimburseStatus.pending => '待报销',
      ReimburseStatus.done => '已报销 ${formatCents(_reimburseCents, withSymbol: true)}',
    };
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
      child: Material(
        color: c.surface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(10),
          side: BorderSide(color: c.border),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: const ValueKey('reimburse-editor-entry'),
          onTap: _editReimburse,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
            child: Row(
              children: [
                Icon(Icons.receipt_long_outlined, size: 15, color: c.text2),
                const SizedBox(width: 6),
                Text('报销', style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w800, color: c.text)),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    label,
                    key: const ValueKey('add-bill-reimburse-label'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w700,
                      color: _reimburseStatus == ReimburseStatus.none ? c.text2 : c.pInk,
                    ),
                  ),
                ),
                Icon(Icons.chevron_right_rounded, size: 16, color: c.text2),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 不计入收支：帮人垫付的、借出去又还回来的，记下来备查，但不算进合计。
  Widget _buildExcludedSection(AppColors c) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
      child: Material(
        color: c.surface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(10),
          side: BorderSide(color: c.border),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: const ValueKey('add-bill-excluded'),
          onTap: () => setState(() => _excluded = !_excluded),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
            child: Row(
              children: [
                Icon(Icons.calculate_outlined, size: 15, color: c.text2),
                const SizedBox(width: 6),
                Text('计入收支', style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w800, color: c.text)),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    _excluded ? '不计入：照常留着，不算进支出、收入、预算和统计' : '照常计入',
                    key: const ValueKey('add-bill-excluded-label'),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: _excluded ? c.pInk : c.text2),
                  ),
                ),
                // 不用勾选框：下面「记住这家店」用的是勾选框，两个挨着容易看混。
                Icon(
                  _excluded ? Icons.toggle_off_outlined : Icons.toggle_on_rounded,
                  size: 24,
                  color: _excluded ? c.text2 : c.pInk,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  String _recurringUnit(RecurringFrequency f) {
    switch (f) {
      case RecurringFrequency.daily:
        return '天';
      case RecurringFrequency.weekly:
        return '周';
      case RecurringFrequency.monthly:
        return '个月';
      case RecurringFrequency.yearly:
        return '年';
    }
  }

  String _recurringFreqLabel(RecurringFrequency f) {
    switch (f) {
      case RecurringFrequency.daily:
        return '每天';
      case RecurringFrequency.weekly:
        return '每周';
      case RecurringFrequency.monthly:
        return '每月';
      case RecurringFrequency.yearly:
        return '每年';
    }
  }

  Widget _recurringChip(AppColors c, RecurringFrequency f) {
    final active = _recurringFrequency == f;
    return Material(
      color: active ? c.primary : c.surface2,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(999),
        side: BorderSide(color: active ? c.primary : c.border),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        key: ValueKey('recurring-freq-${f.name}'),
        onTap: () => setState(() => _recurringFrequency = f),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
          child: Text(
            _recurringFreqLabel(f),
            style: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w800,
              color: active ? c.onPrimary : c.text2,
            ),
          ),
        ),
      ),
    );
  }

  Widget _recurringStep(AppColors c, {required Key key, required IconData icon, required VoidCallback onTap}) {
    return Material(
      color: c.surface2,
      shape: const CircleBorder(),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        key: key,
        onTap: onTap,
        child: SizedBox(width: 26, height: 26, child: Icon(icon, size: 15, color: c.text)),
      ),
    );
  }

  Widget _recurringDateButton(AppColors c, {required Key key, required String label, required VoidCallback onTap}) {
    return Material(
      color: c.surface2,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(10),
        side: BorderSide(color: c.border),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        key: key,
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
          child: Text(label, style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w700, color: c.text)),
        ),
      ),
    );
  }

  Widget _buildRecurringSection(AppColors c) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
      child: Container(
        decoration: BoxDecoration(
          color: c.surface,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: c.border),
        ),
        clipBehavior: Clip.antiAlias,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            InkWell(
              key: const ValueKey('recurring-toggle'),
              onTap: () => setState(() => _recurringEnabled = !_recurringEnabled),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                child: Row(
                  children: [
                    Icon(Icons.event_repeat_rounded, size: 15, color: c.text2),
                    const SizedBox(width: 6),
                    Text('设为周期', style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w800, color: c.text)),
                    const Spacer(),
                    Text(
                      _recurringEnabled ? '已开启' : '关闭',
                      style: TextStyle(fontSize: 10, fontWeight: FontWeight.w700, color: c.text2),
                    ),
                    const SizedBox(width: 6),
                    CandySwitch(
                      value: _recurringEnabled,
                      label: '设为周期',
                      onChanged: (v) => setState(() => _recurringEnabled = v),
                    ),
                  ],
                ),
              ),
            ),
            if (_recurringEnabled)
              Padding(
                padding: const EdgeInsets.fromLTRB(10, 2, 10, 10),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        for (final f in RecurringFrequency.values) _recurringChip(c, f),
                      ],
                    ),
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        Text('每', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: c.text2)),
                        const SizedBox(width: 6),
                        _recurringStep(c, key: const ValueKey('recurring-every-dec'), icon: Icons.remove_rounded, onTap: () {
                          if (_recurringEveryN > 1) setState(() => _recurringEveryN--);
                        }),
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 8),
                          child: Text(
                            '$_recurringEveryN ${_recurringUnit(_recurringFrequency)}',
                            style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w800, color: c.text),
                          ),
                        ),
                        _recurringStep(c, key: const ValueKey('recurring-every-inc'), icon: Icons.add_rounded, onTap: () {
                          if (_recurringEveryN < 99) setState(() => _recurringEveryN++);
                        }),
                      ],
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        _recurringDateButton(c, key: const ValueKey('recurring-start-date'), label: '开始 ${occurrenceDateKey(_recurringStartDate)}', onTap: () => _pickRecurringDate(end: false)),
                        _recurringDateButton(c, key: const ValueKey('recurring-end-date'), label: _recurringEndDate == null ? '不设结束' : '结束 ${occurrenceDateKey(_recurringEndDate!)}', onTap: () => _pickRecurringDate(end: true)),
                        if (_recurringEndDate != null)
                          _recurringDateButton(c, key: const ValueKey('recurring-end-clear'), label: '清除结束', onTap: () => setState(() => _recurringEndDate = null)),
                      ],
                    ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildTitleField(AppColors c, String hintCategory) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
      child: Container(
        decoration: BoxDecoration(
          color: c.surface,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: c.border),
        ),
        child: TextField(
          key: const ValueKey('add-bill-title-field'),
          controller: _titleCtrl,
          focusNode: _titleFocus,
          maxLines: 1,
          maxLength: 20,
          textInputAction: TextInputAction.done,
          onTapOutside: (_) => _titleFocus.unfocus(),
          style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: c.text),
          decoration: InputDecoration(
            isDense: true,
            border: InputBorder.none,
            counterText: '',
            contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
            prefixIcon: Icon(Icons.title_rounded, size: 16, color: c.text2),
            prefixIconConstraints: const BoxConstraints(minWidth: 32, minHeight: 28),
            // 只写分类名容易被当成已经填好的内容，明确告诉用户这是可选标题。
            hintText: hintCategory.isEmpty
                ? '标题（可选，例如：生椰拿铁）'
                : '标题（可选，不填就显示「$hintCategory」）',
            hintStyle: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w600,
              color: c.text2.withValues(alpha: 0.78),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildNoteField(AppColors c) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
      child: Container(
        decoration: BoxDecoration(
          color: c.surface,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: c.border),
        ),
        child: TextField(
          key: const ValueKey('add-bill-note-field'),
          controller: _noteCtrl,
          focusNode: _noteFocus,
          keyboardType: TextInputType.multiline,
          textInputAction: TextInputAction.newline,
          minLines: 1,
          // AI 记账的备注会写全商品名、规格、数量单价，多给几行，免得要在小框里来回滚。
          maxLines: 8,
          onTapOutside: (_) => _noteFocus.unfocus(),
          style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: c.text, height: 1.45),
          decoration: InputDecoration(
            isDense: true,
            border: InputBorder.none,
            contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
            prefixIcon: Icon(Icons.edit_outlined, size: 15, color: c.text2),
            prefixIconConstraints: const BoxConstraints(minWidth: 32, minHeight: 28),
            suffixIcon: _noteFocus.hasFocus
                ? GestureDetector(
                    key: const ValueKey('note-done-button'),
                    behavior: HitTestBehavior.opaque,
                    onTap: _noteFocus.unfocus,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
                      child: Text(
                        '完成',
                        style: TextStyle(fontSize: 11, fontWeight: FontWeight.w800, color: c.pInk),
                      ),
                    ),
                  )
                : null,
            suffixIconConstraints: const BoxConstraints(minWidth: 0, minHeight: 0),
            hintText: _isRefund ? '退款原因，例如：少送一杯 / 退运费' : '添加备注…',
            hintStyle: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w600,
              color: c.text2.withValues(alpha: 0.78),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildImagesSection(AppColors c) {
    final mediaStore = ref.watch(mediaStoreProvider);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text(
                _isRefund ? '退款图片 ${_images.length}/$_maxRefundImages' : '图片 ${_images.length} 张',
                style: TextStyle(fontSize: 12, fontWeight: FontWeight.w800, color: c.text),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  '长按拖动 · 第 1 张为封面',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 9.5, fontWeight: FontWeight.w700, color: c.text2),
                ),
              ),
              if (widget.prefill case final p? when p.sentToAi.isNotEmpty)
                _textLink(
                  c,
                  'add-bill-view-sent',
                  '识别文字',
                  () => showAiSentSheet(context, p.sentToAi),
              ),
              if (_images.length > 1)
                OrderLink(
                  onTap: () async {
                    final next = await showDraftOrderSheet(
                      context,
                      images: _images,
                      mediaStore: mediaStore,
                    );
                    if (next != null && mounted) {
                      setState(() => _images..clear()..addAll(next));
                    }
                  },
                ),
              GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: _showAddImageSheet,
                child: Text(
                  '＋ 添加',
                  style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w800, color: c.pInk),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          ImageReorderGrid(
            images: _images,
            mediaStore: mediaStore,
            maxImages: _maxImages,
            onReorder: _reorderImages,
            onRemove: (i) => setState(() => _images.removeAt(i)),
            onAdd: _showAddImageSheet,
          ),
          if (TrashOriginals.row(ref.read(sharedPreferencesProvider), _originals, _trashOriginals) case final trash when trash.count > 0)
            CheckRow(
              '保存后把这 ${trash.count} 张截图移到相册回收站',
              key: const ValueKey('trash-originals'),
              value: trash.on,
              onChanged: _saving ? null : (v) => setState(() => _trashOriginals = v),
            ),
        ],
      ),
    );
  }
}

/// 支出 / 收入 / 退款分段切换。
class _TypeSeg extends StatelessWidget {
  const _TypeSeg({required this.options, required this.value, required this.onChanged});

  final List<(_EntryMode, String)> options;
  final _EntryMode value;
  final ValueChanged<_EntryMode> onChanged;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Container(
      width: options.length == 3 ? 192 : 132,
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(
        color: c.surface2,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Row(
        children: [
          for (final (type, label) in options)
            Expanded(
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () => onChanged(type),
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 140),
                  height: 28,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: value == type ? c.surface : Colors.transparent,
                    borderRadius: BorderRadius.circular(999),
                    boxShadow: value == type
                        ? [
                            BoxShadow(
                              color: c.text.withValues(alpha: 0.12),
                              blurRadius: 6,
                              offset: const Offset(0, 2),
                            ),
                          ]
                        : null,
                  ),
                  child: Text(
                    label,
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w800,
                      color: value == type ? c.text : c.text2,
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _TagToggle extends StatelessWidget {
  const _TagToggle({
    super.key,
    required this.label,
    required this.selected,
    required this.onTap,
    this.compact = false,
    this.colorKey,
    this.color,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;
  final bool compact;

  /// 有值时用彩色表情标签样式；为空时是中性按钮样式。
  final String? colorKey;
  final String? color;

  @override
  Widget build(BuildContext context) {
    if (colorKey != null) {
      return TagPill(
        name: colorKey!,
        color: color,
        label: label,
        selected: selected,
        compact: compact,
        onTap: onTap,
      );
    }
    final c = context.colors;
    return Material(
      color: compact ? c.surface : c.surface2,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(compact ? 9 : 11),
        side: BorderSide(
          color: selected ? c.primary : c.border,
          width: 1,
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Container(
          height: compact ? 28 : 32,
          alignment: Alignment.center,
          padding: const EdgeInsets.symmetric(horizontal: 9),
          child: Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: compact ? 9.5 : 10.5,
              fontWeight: selected ? FontWeight.w800 : FontWeight.w700,
              color: selected ? c.pInk : c.text,
              height: 1.2,
            ),
          ),
        ),
      ),
    );
  }
}

class _MetaChip extends StatelessWidget {
  const _MetaChip({super.key, this.icon, this.leading, required this.label, required this.onTap});

  final IconData? icon;
  final Widget? leading;
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Material(
      color: c.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(10),
        side: BorderSide(color: c.border),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: SizedBox(
          height: 28,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 9),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (icon != null) Icon(icon, size: 13, color: c.text2),
                ?leading,
                const SizedBox(width: 5),
                Text(
                  label,
                  style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w700, color: c.text),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _SheetAction extends StatelessWidget {
  const _SheetAction({required this.icon, required this.label, required this.onTap});

  final IconData icon;
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(12),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 11, horizontal: 6),
        child: Row(
          children: [
            Container(
              width: 34,
              height: 34,
              decoration: BoxDecoration(color: c.surface2, borderRadius: BorderRadius.circular(11)),
              child: Icon(icon, size: 18, color: c.text),
            ),
            const SizedBox(width: 10),
            Text(label, style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: c.text)),
          ],
        ),
      ),
    );
  }
}

class _OptionSheet<T> extends StatelessWidget {
  const _OptionSheet({
    required this.title,
    required this.options,
    required this.selected,
    required this.labelOf,
    this.leadingOf,
  });

  final String title;
  final List<T> options;
  final T? selected;
  final String Function(T) labelOf;
  final Widget Function(T)? leadingOf;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Text(title, style: TextStyle(fontSize: 13, fontWeight: FontWeight.w800, color: c.text)),
        ),
        for (final opt in options)
          InkWell(
            onTap: () => Navigator.of(context).pop(opt),
            borderRadius: BorderRadius.circular(12),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 9, horizontal: 6),
              child: Row(
                children: [
                  ?leadingOf?.call(opt),
                  if (leadingOf != null) const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      labelOf(opt),
                      style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: c.text),
                    ),
                  ),
                  if (selected == opt) Icon(Icons.check_rounded, size: 18, color: c.pInk),
                ],
              ),
            ),
          ),
        const SizedBox(height: 4),
      ],
    );
  }
}

/// 自定义金额键盘：1-9、小数点、0、退格。
class _CandyKeypad extends StatelessWidget {
  const _CandyKeypad({required this.onKey, required this.onCollapse});

  final ValueChanged<String> onKey;
  final VoidCallback onCollapse;

  static const _rows = [
    ['1', '2', '3'],
    ['4', '5', '6'],
    ['7', '8', '9'],
    ['.', '0', '⌫'],
  ];

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Container(
      decoration: BoxDecoration(
        color: c.surface2,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(26)),
        border: Border(top: BorderSide(color: c.border)),
        boxShadow: [
          BoxShadow(
            color: c.text.withValues(alpha: 0.08),
            blurRadius: 24,
            offset: const Offset(0, -8),
          ),
        ],
      ),
      padding: const EdgeInsets.symmetric(horizontal: 10),
      child: SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            // 整条都能点，往下划也能收起。
            Semantics(
              button: true,
              label: '收起数字键盘',
              child: GestureDetector(
                key: const ValueKey('keypad-collapse'),
                behavior: HitTestBehavior.opaque,
                onTap: onCollapse,
                onVerticalDragEnd: (d) {
                  if ((d.primaryVelocity ?? 0) > 0) onCollapse();
                },
                child: SizedBox(
                  width: double.infinity,
                  height: 32,
                  child: Icon(Icons.keyboard_arrow_down_rounded, size: 24, color: c.text2),
                ),
              ),
            ),
            for (var r = 0; r < _rows.length; r++)
              Padding(
                padding: EdgeInsets.only(bottom: r == _rows.length - 1 ? 8 : 7),
                child: Row(
                  children: [
                    for (var i = 0; i < _rows[r].length; i++) ...[
                      if (i > 0) const SizedBox(width: 7),
                      Expanded(child: _KeyButton(keyLabel: _rows[r][i], onTap: () => onKey(_rows[r][i]))),
                    ],
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _KeyButton extends StatelessWidget {
  const _KeyButton({required this.keyLabel, required this.onTap});

  final String keyLabel;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final isFn = keyLabel == '⌫';
    return Material(
      color: isFn ? c.primarySoft : c.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(13),
        side: BorderSide(color: isFn ? c.pLine : c.border),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        key: ValueKey('keypad-$keyLabel'),
        onTap: onTap,
        child: SizedBox(
          height: 47,
          child: Center(
            child: isFn
                ? Icon(Icons.backspace_outlined, size: 21, color: c.text)
                : Text(
                    keyLabel,
                    style: TextStyle(
                      fontSize: 22,
                      fontWeight: FontWeight.w800,
                      color: c.text,
                      height: 1,
                    ),
                  ),
          ),
        ),
      ),
    );
  }
}
