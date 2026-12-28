import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/services/image_picker_service.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_tints.dart';
import '../../core/utils/format.dart';
import '../../core/utils/money.dart';
import '../../core/widgets/candy_widgets.dart';
import '../../core/widgets/load_failure.dart';
import '../../data/database/app_database.dart';
import '../../data/repositories/edit_conflict.dart';
import '../../data/database/tables.dart';
import '../../data/providers.dart';
import '../../data/repositories/refund_repository.dart';
import '../../data/repositories/models.dart';
import '../add_bill/draft_images.dart';
import '../add_bill/widgets/image_order_grid.dart';
import '../home/widgets/bill_card.dart' show CategoryIconBox;
import '../ledgers/ledger_widgets.dart';
import '../ledgers/ledger_writable.dart';
import 'bill_detail_providers.dart';

class _RefundValidationError implements Exception {
  _RefundValidationError(this.message);
  final String message;
}

/// 添加 / 修改退款：金额、时间、原因，最多 10 张可拖动排序的图片；保存后净额自动重算。
class AddRefundPage extends ConsumerStatefulWidget {
  const AddRefundPage({super.key, required this.billId, this.refundId});

  final int billId;

  /// 不为空时是修改这笔已有的退款。
  final int? refundId;

  @override
  ConsumerState<AddRefundPage> createState() => _AddRefundPageState();
}

class _AddRefundPageState extends ConsumerState<AddRefundPage> {
  static const int _maxImages = 10;

  final TextEditingController _amountCtrl = TextEditingController();
  final TextEditingController _reasonCtrl = TextEditingController();
  final FocusNode _reasonFocus = FocusNode();
  DateTime _occurredAt = DateTime.now();
  final List<DraftImage> _images = <DraftImage>[];
  bool _saving = false;

  bool get _isEdit => widget.refundId != null;
  bool _loaded = false;
  bool _editLoadFailed = false;
  Refund? _originalRefund;
  int get _originalAmount => _originalRefund?.amount ?? 0;
  List<Attachment> _originalAttachments = const [];
  String _initialSnapshot = '';

  @override
  void initState() {
    super.initState();
    _reasonFocus.addListener(_onReasonFocusChanged);
    if (_isEdit) {
      _loadForEdit();
    } else {
      _initialSnapshot = _snapshot();
    }
  }

  String _snapshot() => [
        parseYuanToCents(_amountCtrl.text) ?? _amountCtrl.text.trim(),
        _reasonCtrl.text.trim(),
        if (_isEdit) _occurredAt.millisecondsSinceEpoch,
        for (final d in _images) d.existing?.id ?? d.pickedPath,
      ].join('|');

  Future<void> _loadForEdit() async {
    final BillDetail? detail;
    try {
      detail = await ref.read(billRepositoryProvider).getBillDetail(widget.billId);
    } catch (_) {
      if (mounted) setState(() => _editLoadFailed = true);
      return;
    }
    final item = detail?.refunds.where((r) => r.refund.id == widget.refundId).firstOrNull;
    if (!mounted) return;
    if (item == null) {
      showAppSnack(context, '这笔退款不存在或已删除');
      Navigator.of(context).pop();
      return;
    }
    setState(() {
      _originalRefund = item.refund;
      _amountCtrl.text = formatCents(item.refund.amount);
      _reasonCtrl.text = item.refund.reason;
      _occurredAt = item.refund.occurredAt;
      _originalAttachments = item.attachments;
      _images.addAll(item.attachments.map(DraftImage.existing));
      _loaded = true;
      _initialSnapshot = _snapshot();
    });
  }

  void _onReasonFocusChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _reasonFocus.removeListener(_onReasonFocusChanged);
    _reasonFocus.dispose();
    _amountCtrl.dispose();
    _reasonCtrl.dispose();
    super.dispose();
  }

  Future<void> _pickDateTime() async {
    final date = await showDatePicker(
      context: context,
      initialDate: _occurredAt,
      firstDate: DateTime(2020, 1, 1),
      lastDate: DateTime(2100, 12, 31),
      helpText: '选择退款日期',
    );
    if (!mounted || date == null) return;
    final time = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(_occurredAt),
      helpText: '选择退款时间',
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

  Future<void> _addImages() async {
    final remaining = _maxImages - _images.length;
    if (remaining <= 0) {
      showAppSnack(context, '退款图片最多 $_maxImages 张');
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
              '添加退款图片（还可添加 $remaining 张）',
              style: TextStyle(fontSize: 13, fontWeight: FontWeight.w800, color: ctx.colors.text),
            ),
          ),
          _sheetAction(ctx, Icons.photo_library_outlined, '从相册多选', () => Navigator.of(ctx).pop('gallery')),
          _sheetAction(ctx, Icons.photo_camera_outlined, '拍照', () => Navigator.of(ctx).pop('camera')),
          const SizedBox(height: 6),
          _sheetAction(ctx, Icons.close_rounded, '取消', () => Navigator.of(ctx).pop()),
        ],
      ),
    );
    if (!mounted || action == null) return;
    try {
      final service = ref.read(imagePickerServiceProvider);
      if (action == 'gallery') {
        final files = await service.pickMultiple(limit: remaining);
        if (!mounted || files.isEmpty) return;
        setState(() => _images.addAll(files.take(remaining).map((f) => DraftImage.picked(f.path))));
      } else if (action == 'camera') {
        final file = await service.pickFromCamera();
        if (!mounted || file == null) return;
        setState(() => _images.add(DraftImage.picked(file.path)));
      }
    } catch (e) {
      if (mounted) showAppSnack(context, '选择图片失败：$e');
    }
  }

  Widget _sheetAction(BuildContext ctx, IconData icon, String label, VoidCallback onTap) {
    final c = ctx.colors;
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

  bool get _hasUnsavedChanges => (!_isEdit || _loaded) && _snapshot() != _initialSnapshot;

  /// 关闭 / 返回：填过内容就先确认，免得误触把写好的退款详情和图片丢掉。
  Future<void> _close() async {
    if (_saving) return;
    if (_hasUnsavedChanges) {
      FocusScope.of(context).unfocus();
      final discard = await showDialog<bool>(
        context: context,
        builder: (ctx) {
          final c = ctx.colors;
          return AlertDialog(
            backgroundColor: c.surface,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
            title: Text(_isEdit ? '放弃这次修改？' : '放弃这笔退款？', style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: c.text)),
            content: Text('还没有保存，退出后刚才填的内容不会保留。', style: TextStyle(fontSize: 12, color: c.text2)),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(false),
                child: Text('继续编辑', style: TextStyle(color: c.text2)),
              ),
              TextButton(
                key: const ValueKey('refund-discard'),
                onPressed: () => Navigator.of(ctx).pop(true),
                child: Text('放弃', style: TextStyle(color: c.dangerInk, fontWeight: FontWeight.w800)),
              ),
            ],
          );
        },
      );
      if (discard != true || !mounted) return;
    }
    Navigator.of(context).pop();
  }

  Future<void> _save() async {
    if (_saving || (_isEdit && !_loaded)) return;
    final cents = parseYuanToCents(_amountCtrl.text);
    if (cents == null || cents <= 0) {
      showAppSnack(
        context,
        _amountCtrl.text.trim().isEmpty ? '先输入退款金额' : '请输入正确的退款金额',
      );
      return;
    }
    FocusScope.of(context).unfocus();
    setState(() => _saving = true);
    try {
      final billRepo = ref.read(billRepositoryProvider);
      final detail = await billRepo.getBillDetail(widget.billId);
      if (!mounted) return;
      if (detail == null) throw _RefundValidationError('原账单不存在或已删除');
      final remaining =
          detail.bill.amount - detail.refundedCents - detail.reimbursedCents + _originalAmount;
      // 已经超额的账单，改退款时保持原金额或改低都可以。
      final limit = remaining > _originalAmount ? remaining : _originalAmount;
      if (limit <= 0) {
        throw _RefundValidationError('这笔账单已经退完（或报销完）了，不能再加退款');
      }
      if (cents > limit) {
        throw _RefundValidationError(
          '退款不能超过可退金额 ${formatCents(limit, withSymbol: true)}',
        );
      }
      final refunds = ref.read(refundRepositoryProvider);
      final attachments = ref.read(attachmentRepositoryProvider);
      final mediaStore = ref.read(mediaStoreProvider);
      final db = ref.read(appDatabaseProvider);
      final reason = _reasonCtrl.text.trim();
      // 新图片先存进图库，主记录和附件关联在同一个事务里：图片写失败时退款也回滚，重试不会多出一笔。
      final imported = await importPickedImages(mediaStore, _images, kind: 'refund');
      if (!mounted) return;
      var refundId = 0;
      await db.transaction(() async {
        if (_isEdit) {
          refundId = widget.refundId!;
          await refunds.updateRefund(
            id: refundId,
            expected: _originalRefund!,
            amountCents: cents,
            occurredAt: _occurredAt,
            reason: reason,
          );
        } else {
          refundId = await refunds.addRefund(
            billId: widget.billId,
            amountCents: cents,
            occurredAt: _occurredAt,
            reason: reason,
          );
        }
        await saveEditedImages(
          attachments: attachments,
          mediaStore: mediaStore,
          ownerType: AttachmentOwnerType.refund,
          ownerId: refundId,
          originals: _originalAttachments,
          images: _images,
          kind: 'refund',
          imported: imported,
        );
      });
      if (!mounted) return;
      Navigator.of(context).pop(true);
    } on EditConflict catch (e) {
      if (mounted) showAppSnack(context, e.message);
    } on _RefundValidationError catch (e) {
      if (mounted) showAppSnack(context, e.message);
    } on RefundLimitError catch (e) {
      if (mounted) {
        showAppSnack(
          context,
          e.maxCents <= 0
              ? '这笔账单已经退完（或报销完）了，不能再加退款'
              : '退款不能超过可退金额 ${formatCents(e.maxCents, withSymbol: true)}',
        );
      }
    } catch (_) {
      if (mounted) showAppSnack(context, '保存退款失败，请检查原账单和图片后重试');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final readOnly = ref.watch(ledgerReadOnlyReasonProvider);
    final detailAsync = ref.watch(billDetailProvider(widget.billId));
    final detail = detailAsync.value;
    final failed = detailAsync.hasError || _editLoadFailed;
    final loading = (_isEdit && !_loaded) || detailAsync.isLoading;
    // 可退 = 原金额 − 已退款 − 已报销（与仓库层 RefundRepository.refundableCents 一致）。
    final remaining = detail == null
        ? 0
        : detail.bill.amount - detail.refundedCents - detail.reimbursedCents + _originalAmount;
    final title =
        detail == null ? '' : billDisplayTitle(detail.bill, detail.category);
    final mediaStore = ref.watch(mediaStoreProvider);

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
                          _isEdit ? '修改退款' : '添加退款',
                          style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800, color: c.text),
                        ),
                      ),
                    ),
                    CandyPillButton(
                      label: _saving ? '保存中…' : '保存',
                      height: 30,
                      onTap: _saving || readOnly != null || failed || loading || detail == null ? null : _save,
                    ),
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
              child: failed
                  ? LoadFailure(
                      message: '退款信息加载失败',
                      onRetry: () {
                        if (detailAsync.hasError) ref.invalidate(billDetailProvider(widget.billId));
                        if (_editLoadFailed) {
                          setState(() => _editLoadFailed = false);
                          _loadForEdit();
                        }
                      },
                    )
                  : loading
                  ? const Center(child: CircularProgressIndicator())
                  : detail == null
                  ? const Center(child: Text('原账单不存在或已删除'))
                  : SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 20),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Container(
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: c.surface,
                        borderRadius: BorderRadius.circular(14),
                        border: Border.all(color: c.border),
                        boxShadow: c.shadow1,
                      ),
                      child: Row(
                        children: [
                          CategoryIconBox(category: detail.category, size: 36),
                          const SizedBox(width: 9),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  title,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(fontSize: 13, fontWeight: FontWeight.w800, color: c.text),
                                ),
                                const SizedBox(height: 2),
                                Text(
                                  '原价 ${formatCents(detail.bill.amount, withSymbol: true)} · ${_isEdit ? '其他退款' : '已退'} ${formatCents(detail.refundedCents - _originalAmount, withSymbol: true)}',
                                  style: TextStyle(fontSize: 9.5, fontWeight: FontWeight.w600, color: c.text2),
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(width: 6),
                          Column(
                            crossAxisAlignment: CrossAxisAlignment.end,
                            children: [
                              Text('可退', style: TextStyle(fontSize: 9, fontWeight: FontWeight.w700, color: c.text2)),
                              Text(
                                formatCents(remaining < 0 ? 0 : remaining, withSymbol: true),
                                style: TextStyle(fontSize: 13, fontWeight: FontWeight.w800, color: c.pInk),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 12),
                    Text('退款金额', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w800, color: c.text)),
                    const SizedBox(height: 6),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 4),
                      decoration: BoxDecoration(
                        color: c.surface,
                        borderRadius: BorderRadius.circular(14),
                        border: Border.all(color: c.border),
                      ),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.center,
                        children: [
                          Padding(
                            padding: const EdgeInsets.only(bottom: 2),
                            child: Text('¥', style: TextStyle(fontSize: 22, fontWeight: FontWeight.w800, color: c.text2)),
                          ),
                          const SizedBox(width: 6),
                          Expanded(
                            child: TextField(
                              key: const ValueKey('refund-amount-field'),
                              controller: _amountCtrl,
                              // 进来就是为了填金额：直接聚焦弹出数字键盘。
                              autofocus: !_isEdit,
                              keyboardType: const TextInputType.numberWithOptions(decimal: true),
                              inputFormatters: [
                                FilteringTextInputFormatter.allow(RegExp(r'^\d{0,7}(\.\d{0,2})?')),
                              ],
                              style: TextStyle(fontSize: 32, fontWeight: FontWeight.w800, color: c.text, height: 1.25),
                              decoration: InputDecoration(
                                border: InputBorder.none,
                                isDense: true,
                                contentPadding: const EdgeInsets.symmetric(vertical: 6),
                                hintText: '0.00',
                                hintStyle: TextStyle(fontSize: 32, fontWeight: FontWeight.w800, color: c.text2.withValues(alpha: 0.55), height: 1.25),
                              ),
                            ),
                          ),
                          InkWell(
                            onTap: remaining <= 0
                                ? null
                                : () => setState(() {
                                      _amountCtrl.text = formatCents(remaining);
                                    }),
                            borderRadius: BorderRadius.circular(999),
                            child: Container(
                              padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
                              decoration: BoxDecoration(
                                color: c.surface2,
                                borderRadius: BorderRadius.circular(999),
                                border: Border.all(color: c.border),
                              ),
                              child: Text('全部可退', style: TextStyle(fontSize: 10, fontWeight: FontWeight.w800, color: c.pInk)),
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 10),
                    Row(
                      children: [
                        Text('退款时间', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: c.text2)),
                        const SizedBox(width: 8),
                        Material(
                          color: c.surface,
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(10),
                            side: BorderSide(color: c.border),
                          ),
                          clipBehavior: Clip.antiAlias,
                          child: InkWell(
                            onTap: _pickDateTime,
                            child: SizedBox(
                              height: 28,
                              child: Padding(
                                padding: const EdgeInsets.symmetric(horizontal: 9),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(Icons.calendar_today_outlined, size: 13, color: c.text2),
                                    const SizedBox(width: 5),
                                    Text(
                                      '${_occurredAt.month}-${_occurredAt.day} ${weekdaysZh[_occurredAt.weekday - 1]} ${timeLabel(_occurredAt)}',
                                      style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w700, color: c.text),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    Container(
                      decoration: BoxDecoration(
                        color: c.surface,
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(color: c.border),
                      ),
                      child: TextField(
                        key: const ValueKey('refund-reason-field'),
                        controller: _reasonCtrl,
                        focusNode: _reasonFocus,
                        keyboardType: TextInputType.multiline,
                        textInputAction: TextInputAction.newline,
                        minLines: 1,
                        maxLines: 4,
                        onTapOutside: (_) => _reasonFocus.unfocus(),
                        style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: c.text, height: 1.45),
                        decoration: InputDecoration(
                          isDense: true,
                          border: InputBorder.none,
                          contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 11),
                          prefixIcon: Icon(Icons.edit_outlined, size: 15, color: c.text2),
                          prefixIconConstraints: const BoxConstraints(minWidth: 32, minHeight: 28),
                          suffixIcon: _reasonFocus.hasFocus
                              ? GestureDetector(
                                  key: const ValueKey('refund-reason-done-button'),
                                  behavior: HitTestBehavior.opaque,
                                  onTap: _reasonFocus.unfocus,
                                  child: Padding(
                                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 11),
                                    child: Text(
                                      '完成',
                                      style: TextStyle(fontSize: 11, fontWeight: FontWeight.w800, color: c.pInk),
                                    ),
                                  ),
                                )
                              : null,
                          suffixIconConstraints: const BoxConstraints(minWidth: 0, minHeight: 0),
                          hintText: '退款原因，例如：少送一杯 / 退运费',
                          hintStyle: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: c.text2.withValues(alpha: 0.78)),
                        ),
                      ),
                    ),
                    const SizedBox(height: 12),
                    Row(
                      children: [
                        Text(
                          '退款图片 ${_images.length}/$_maxImages 张',
                          style: TextStyle(fontSize: 12, fontWeight: FontWeight.w800, color: c.text),
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            '选填 · 长按拖动',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 9.5, fontWeight: FontWeight.w700, color: c.text2),
                          ),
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
                          onTap: _addImages,
                          child: Text('＋ 添加', style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w800, color: c.pInk)),
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    ImageReorderGrid(
                      images: _images,
                      mediaStore: mediaStore,
                      maxImages: _maxImages,
                      onReorder: (oldIndex, targetIndex) => setState(() {
                        final item = _images.removeAt(oldIndex);
                        _images.insert(targetIndex.clamp(0, _images.length), item);
                      }),
                      onRemove: (i) => setState(() => _images.removeAt(i)),
                      onAdd: _addImages,
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
    return PopScope<Object?>(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _close();
      },
      child: AbsorbPointer(absorbing: _saving, child: page),
    );
  }
}
