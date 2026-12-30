import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/router/app_router.dart';
import '../../core/services/image_picker_service.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_tints.dart';
import '../../core/utils/format.dart';
import '../../core/utils/money.dart';
import '../../core/utils/tag_style.dart';
import '../../core/widgets/account_picker_sheet.dart';
import '../../core/widgets/candy_widgets.dart';
import '../../core/widgets/option_sheet.dart';
import '../../core/widgets/tag_picker_sheet.dart';
import '../../core/widgets/load_failure.dart';
import '../../data/database/app_database.dart';
import '../../data/database/tables.dart';
import '../../data/ledgers/ledger_providers.dart';
import '../../data/media/media_store.dart';
import '../../data/providers.dart';
import '../../data/repositories/bill_repository.dart';
import '../../data/repositories/edit_conflict.dart';
import '../../data/repositories/models.dart';
import '../../sync/member_label.dart';
import '../add_bill/draft_images.dart';
import '../add_bill/widgets/image_order_grid.dart';
import '../categories/category_grid_picker.dart';
import '../home/widgets/bill_card.dart' show CategoryIconBox;
import '../image_order/image_order_sheet.dart';
import '../image_viewer/fullscreen_image_viewer.dart';
import '../ledgers/ledger_widgets.dart';
import '../ledgers/ledger_writable.dart';
import '../reimburse/reimburse_editor.dart';
import 'bill_detail_providers.dart';
import 'bill_links_card.dart';

/// 账单详情：图片轮播、字段、退款区块与净额；数据全部来自 [billDetailProvider]。
class BillDetailPage extends ConsumerStatefulWidget {
  const BillDetailPage({super.key, required this.billId});

  final int billId;

  @override
  ConsumerState<BillDetailPage> createState() => _BillDetailPageState();
}

class _BillDetailPageState extends ConsumerState<BillDetailPage> {
  late final PageController _pageController;
  int _page = 0;

  @override
  void initState() {
    super.initState();
    _pageController = PageController(viewportFraction: 0.9);
  }

  @override
  void dispose() {
    _pageController.dispose();
    super.dispose();
  }

  void _back() {
    if (context.canPop()) {
      context.pop();
    } else {
      context.go(AppRoutes.home);
    }
  }

  String _titleOf(BillDetail detail) =>
      billDisplayTitle(detail.bill, detail.category);

  String _signOf(BillType type, int cents) {
    final abs = formatCents(cents.abs(), withSymbol: true);
    switch (type) {
      case BillType.expense:
        return cents >= 0 ? '-$abs' : '+$abs';
      case BillType.income:
        return '+$abs';
      case BillType.transfer:
        return abs;
    }
  }

  String _categoryPath(BillDetail detail, List<Category> categories) {
    final cat = detail.category;
    if (cat == null) return '未分类';
    for (final x in categories) {
      if (x.id == cat.parentId) return '${x.name} / ${cat.name}';
    }
    return cat.name;
  }

  Future<void> _showMore(BillDetail detail) async {
    final action = await showCandySheet<String>(
      context,
      builder: (ctx) => Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Text('账单操作', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w800, color: ctx.colors.text)),
          ),
          _sheetRow(ctx, Icons.edit_outlined, '编辑账单', () => Navigator.of(ctx).pop('edit')),
          _sheetRow(ctx, Icons.copy_rounded, '复制账单', () => Navigator.of(ctx).pop('copy')),
          _sheetRow(ctx, Icons.delete_outline_rounded, '删除账单', () => Navigator.of(ctx).pop('delete'), danger: true),
          const SizedBox(height: 6),
          _sheetRow(ctx, Icons.close_rounded, '取消', () => Navigator.of(ctx).pop()),
        ],
      ),
    );
    if (!mounted || action == null) return;
    if (action == 'edit') {
      context.push(AppRoutes.billEditPath(widget.billId));
    } else if (action == 'copy') {
      context.push(AppRoutes.billCopyPath(widget.billId));
    } else if (action == 'delete') {
      final Set<Object> shown;
      try {
        shown = await ref.read(billRepositoryProvider).getDeletionPreview([detail.bill.id]);
      } catch (_) {
        if (mounted) showAppSnack(context, '读取账单失败，请重试');
        return;
      }
      if (!mounted) return;
      if (!shown.contains(detail.bill)) {
        showAppSnack(context, '账单已有变化，请重新确认');
        return;
      }
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (ctx) {
          final c = ctx.colors;
          return AlertDialog(
            backgroundColor: c.surface,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
            title: Text('删除这笔账单？', style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: c.text)),
            content: Text('关联的退款和图片也会一起删除。', style: TextStyle(fontSize: 12, color: c.text2)),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(false),
                child: Text('再想想', style: TextStyle(color: c.text2)),
              ),
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(true),
                child: Text('删除', style: TextStyle(color: c.dangerInk, fontWeight: FontWeight.w800)),
              ),
            ],
          );
        },
      );
      if (confirmed != true || !mounted) return;
      try {
        final repo = ref.read(billRepositoryProvider);
        final deleted = await repo.batchDeleteBills([detail.bill.id], expected: shown);
        if (!mounted) return;
        final navigator = Navigator.of(context);
        showAppSnack(
          context, '账单已删除',
          actionLabel: deleted.isEmpty ? null : '撤销',
          onAction: deleted.isEmpty ? null : () async {
            try {
              final n = await repo.restoreDeletions(deleted);
              if (navigator.mounted && n == 0) showAppSnack(navigator.context, '账单已有变化，未恢复');
            } catch (_) {
              if (navigator.mounted) showAppSnack(navigator.context, '撤销失败，请检查账单');
            }
          },
        );
        _back();
      } on EditConflict {
        if (mounted) showAppSnack(context, '账单、标签、退款或图片已有变化，请重新确认');
      } catch (e) {
        if (mounted) showAppSnack(context, '删除失败：$e');
      }
    }
  }

  Widget _sheetRow(BuildContext ctx, IconData icon, String label, VoidCallback onTap, {bool danger = false}) {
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
              decoration: BoxDecoration(
                color: danger ? c.dangerTint : c.surface2,
                borderRadius: BorderRadius.circular(11),
              ),
              child: Icon(icon, size: 18, color: danger ? c.dangerInk : c.text),
            ),
            const SizedBox(width: 10),
            Text(
              label,
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w700,
                color: danger ? c.dangerInk : c.text,
              ),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final detailAsync = ref.watch(billDetailProvider(widget.billId));
    final categories = ref.watch(categoriesProvider).value ?? const <Category>[];
    final detail = detailAsync.hasError ? null : detailAsync.value;
    final mediaStore = ref.watch(mediaStoreProvider);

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
                      icon: Icons.chevron_left_rounded,
                      tooltip: '返回',
                      onTap: _back,
                    ),
                    Expanded(
                      child: Center(
                        child: Text(
                          '账单详情',
                          style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800, color: c.text),
                        ),
                      ),
                    ),
                    CandyIconButton(
                      icon: Icons.more_horiz_rounded,
                      tooltip: '更多',
                      onTap: detail == null ? null : () => _showMore(detail),
                    ),
                  ],
                ),
              ),
            ),
            Expanded(
              child: detail == null
                  ? _buildMissingOrLoading(c, detailAsync)
                  : SingleChildScrollView(
                      padding: const EdgeInsets.only(bottom: 16),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          if (detail.overCents > 0) _buildOverNotice(detail),
                          _buildCarousel(context, detail, mediaStore),
                          if (detail.attachments.isNotEmpty)
                            _buildCarouselMeta(context, detail, mediaStore),
                          _buildInfoCard(context, detail, categories),
                          _buildReimburseCard(context, detail),
                          _buildRefundCard(context, detail, mediaStore),
                          // 用得少的放在后面，报销和退款还在原来的位置。
                          BillLinksCard(billId: detail.bill.id),
                        ],
                      ),
                    ),
            ),
          ],
        ),
      ),
      bottomNavigationBar: detail == null ? null : _buildBottomBar(context, detail),
    );
  }

  Widget _buildMissingOrLoading(AppColors c, AsyncValue<BillDetail?> async) {
    if (async.hasError) {
      return LoadFailure(
        message: '账单详情加载失败',
        onRetry: () => ref.invalidate(billDetailProvider(widget.billId)),
      );
    }
    if (async.isLoading) {
      return Center(
        child: SizedBox(
          width: 26,
          height: 26,
          child: CircularProgressIndicator(strokeWidth: 3, color: c.primary),
        ),
      );
    }
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 76,
            height: 76,
            decoration: BoxDecoration(color: c.pTint, shape: BoxShape.circle),
            child: Icon(Icons.receipt_long_outlined, size: 34, color: c.primary),
          ),
          const SizedBox(height: 12),
          Text('账单不存在或已删除', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w800, color: c.text)),
          const SizedBox(height: 10),
          CandyPillButton(label: '回到主页', height: 34, onTap: () => context.go(AppRoutes.home)),
        ],
      ),
    );
  }

  Widget _buildCarousel(BuildContext context, BillDetail detail, MediaStore mediaStore) {
    final c = context.colors;
    final list = detail.attachments;
    if (list.isEmpty) {
      return GestureDetector(
        key: const ValueKey('detail-add-image'),
        behavior: HitTestBehavior.opaque,
        onTap: () => _addImages(detail, mediaStore),
        child: Container(
          margin: const EdgeInsets.fromLTRB(16, 2, 16, 0),
          height: 84,
          decoration: BoxDecoration(
            color: c.surface,
            borderRadius: BorderRadius.circular(18),
            border: Border.all(color: c.border),
            boxShadow: c.shadow1,
          ),
          child: Center(
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.add_photo_alternate_outlined, color: c.pInk, size: 20),
                const SizedBox(width: 8),
                Text(
                  _addingImages ? '正在加图…' : '还没有图片，点这里添加',
                  style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700, color: c.pInk),
                ),
              ],
            ),
          ),
        ),
      );
    }
    return SizedBox(
      height: 170,
      child: PageView.builder(
        controller: _pageController,
        padEnds: false,
        itemCount: list.length,
        onPageChanged: (i) => setState(() => _page = i),
        itemBuilder: (context, i) {
          final a = list[i];
          return Padding(
            padding: EdgeInsets.only(left: i == 0 ? 16 : 6, right: i == list.length - 1 ? 16 : 0),
            child: GestureDetector(
              key: ValueKey('carousel-$i'),
              onTap: () => openImageViewer(
                context,
                attachments: list,
                mediaStore: mediaStore,
                initialIndex: i,
              ),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(20),
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    ThumbImage(
                      file: mediaStore.thumbFile(a.thumbPath),
                      seed: a.sha256,
                      radius: 20,
                      iconSize: 44,
                    ),
                    Positioned(
                      left: 10,
                      top: 10,
                      child: _pill(c, '图 ${i + 1}', dark: false),
                    ),
                    Positioned(
                      right: 10,
                      top: 10,
                      child: _pill(c, '${i + 1} / ${list.length}', dark: true),
                    ),
                    Positioned(
                      right: 2,
                      bottom: 2,
                      child: IconButton(
                        key: ValueKey('detail-remove-image-$i'),
                        tooltip: '删除这张图',
                        onPressed: () => _removeImage(a),
                        icon: Container(
                          width: 28,
                          height: 28,
                          decoration: BoxDecoration(
                            color: c.text.withValues(alpha: 0.74),
                            shape: BoxShape.circle,
                          ),
                          child: Icon(Icons.delete_outline_rounded, size: 16, color: c.bg),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _pill(AppColors c, String text, {required bool dark}) {
    return Container(
      height: 22,
      padding: const EdgeInsets.symmetric(horizontal: 8),
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: dark ? c.text.withValues(alpha: 0.74) : c.glass,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 9.5,
          fontWeight: FontWeight.w800,
          color: dark ? c.bg : c.text,
        ),
      ),
    );
  }

  Future<void> _reorderBillImages(BillDetail detail, MediaStore mediaStore) async {
    final ids = await showImageOrderSheet(
      context,
      images: [
        for (final a in detail.attachments)
          OrderableImage(id: a.id, file: mediaStore.thumbFile(a.thumbPath), seed: a.sha256),
      ],
    );
    if (ids == null || !mounted) return;
    await ref.read(attachmentRepositoryProvider).reorderAttachments(
          ownerType: AttachmentOwnerType.bill,
          ownerId: detail.bill.id,
          orderedIds: [for (final id in ids) id as int],
        );
    if (!mounted) return;
    setState(() => _page = 0);
    if (_pageController.hasClients) _pageController.jumpToPage(0);
    showAppSnack(context, '图片顺序已保存');
  }

  Widget _imageAction(AppColors c, String key, String text, VoidCallback onTap) => GestureDetector(
    key: ValueKey(key),
    behavior: HitTestBehavior.opaque,
    onTap: onTap,
    child: Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
        decoration: BoxDecoration(
          color: c.primary.withValues(alpha: 0.14),
          borderRadius: BorderRadius.circular(999),
        ),
        child: Text(
          text,
          style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w800, color: c.pInk),
        ),
      ),
    ),
  );

  static const _maxImages = 30;
  bool _addingImages = false;

  Future<void> _addImages(BillDetail detail, MediaStore mediaStore) async {
    if (_addingImages) return;
    final source = await showOptionSheet<String>(
      context,
      title: '加图片',
      options: const ['gallery', 'camera'],
      keyOf: (s) => 'detail-image-$s',
      labelOf: (s) => s == 'gallery' ? '从相册选（可多选）' : '拍一张',
      leadingOf: (s, c) => Icon(
        s == 'gallery' ? Icons.photo_library_outlined : Icons.photo_camera_outlined,
        size: 18,
        color: c.pInk,
      ),
    );
    if (source == null || !mounted) return;
    final picker = ref.read(imagePickerServiceProvider);
    final room = _maxImages - detail.attachments.length;
    try {
      final files = source == 'gallery'
          ? (await picker.pickMultiple(limit: room)).take(room).toList()
          : [?await picker.pickFromCamera()];
      if (files.isEmpty || !mounted) return;
      setState(() => _addingImages = true);
      final items = await importPickedImages(
        mediaStore,
        [for (final f in files) DraftImage.picked(f.path)],
        kind: 'bill',
      );
      if (!mounted) return;
      final bills = ref.read(billRepositoryProvider);
      final images = ref.read(attachmentRepositoryProvider);
      await bills.db.transaction(() async {
        await bills.checkEditSource(detail);
        await images.checkEditSource(AttachmentOwnerType.bill, detail.bill.id, detail.attachments);
        await images.addAttachments(
          ownerType: AttachmentOwnerType.bill,
          ownerId: detail.bill.id,
          items: items,
        );
      });
      if (mounted) showAppSnack(context, '加了 ${items.length} 张图');
    } on EditConflict catch (e) {
      if (mounted) showAppSnack(context, e.message);
    } catch (e) {
      if (mounted) showAppSnack(context, '没加上：$e');
    } finally {
      if (mounted) setState(() => _addingImages = false);
    }
  }

  /// 直接删，给一个撤销；比每次弹窗确认快。
  Future<void> _removeImage(Attachment image) async {
    final repo = ref.read(attachmentRepositoryProvider);
    final int? rev;
    try {
      rev = await repo.removeAttachment(image.id, expected: image);
    } catch (_) {
      if (mounted) showAppSnack(context, '图片删除失败，请重试');
      return;
    }
    if (!mounted) return;
    if (rev == null) {
      showAppSnack(context, '图片已有变化，未删除');
      return;
    }
    if (_page > 0) setState(() => _page--);
    showAppSnack(
      context,
      '已删除这张图',
      actionLabel: '撤销',
      onAction: () async {
        try {
          final ok = await repo.restoreAttachment(image.id, expectedRev: rev, expectedUuid: image.uuid);
          if (mounted && !ok) showAppSnack(context, '账单或图片已有变化，未恢复');
        } catch (_) {
          if (mounted) showAppSnack(context, '图片恢复失败，请检查账单');
        }
      },
    );
  }

  Widget _buildCarouselMeta(BuildContext context, BillDetail detail, MediaStore mediaStore) {
    final c = context.colors;
    final total = detail.attachments.length;
    return Padding(
      padding: const EdgeInsets.fromLTRB(18, 4, 18, 0),
      child: Row(
        children: [
          // 图多了圆点会把右边的「调整顺序」挤出屏幕；超过 12 张改用文字页码。
          if (total > 12)
            Text(
              '${_page + 1} / $total',
              style: TextStyle(fontSize: 10, fontWeight: FontWeight.w800, color: c.text2),
            )
          else
          for (var i = 0; i < total; i++)
            AnimatedContainer(
              duration: const Duration(milliseconds: 150),
              margin: const EdgeInsets.only(right: 4),
              width: i == _page ? 15 : 5,
              height: 5,
              decoration: BoxDecoration(
                color: i == _page ? c.primary : c.border,
                borderRadius: BorderRadius.circular(999),
              ),
            ),
          const Spacer(),
          if (total > 0 && total < _maxImages)
            _imageAction(
              c,
              'detail-add-image',
              _addingImages ? '正在加图…' : '＋ 加图',
              () => _addImages(detail, mediaStore),
            ),
          if (total > 1) ...[
            const SizedBox(width: 6),
            _imageAction(c, 'detail-image-order', '⇅ 调整顺序', () => _reorderBillImages(detail, mediaStore)),
          ],
        ],
      ),
    );
  }

  /// 一行「名称 — 内容」；给了 [onTap] 的可以直接点开修改。
  Widget _kv(
    BuildContext context,
    String label,
    Widget child, {
    VoidCallback? onTap,
    String? tapKey,
  }) {
    final c = context.colors;
    final row = Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          // 按系统字号放大，免得「记账人」在大字号下折成两行。
          width: MediaQuery.textScalerOf(context).scale(34),
          child: Text(
            label,
            style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w700, color: c.text2, height: 1.55),
          ),
        ),
        const SizedBox(width: 8),
        Expanded(child: child),
        if (onTap != null)
          Padding(
            padding: const EdgeInsets.only(left: 6, top: 1),
            child: Icon(Icons.edit_outlined, size: 13, color: c.pInk),
          ),
      ],
    );
    final padded = Padding(padding: const EdgeInsets.symmetric(vertical: 4), child: row);
    if (onTap == null) return padded;
    return InkWell(
      key: tapKey == null ? null : ValueKey(tapKey),
      borderRadius: BorderRadius.circular(8),
      onTap: onTap,
      child: padded,
    );
  }

  Future<void> _saveDetail(BillDetail source, Future<void> Function(BillRepository repo) save) {
    final repo = ref.read(billRepositoryProvider);
    return repo.db.transaction(() async {
      await repo.checkEditSource(source);
      await save(repo);
    });
  }

  Future<void> _quickSave(BillDetail source, Future<void> Function(BillRepository repo) save, String done) async {
    try {
      await _saveDetail(source, save);
      if (mounted) showAppSnack(context, done);
    } on EditConflict catch (e) {
      if (mounted) showAppSnack(context, e.message);
    } catch (e) {
      if (mounted) showAppSnack(context, '修改失败：$e');
    }
  }

  Future<void> _editNote(BillDetail detail) => _editText(
    source: detail,
    title: '改备注',
    initial: detail.bill.note,
    hint: '买了什么、规格、要记住的事…',
    lines: 6,
    save: (repo, text) => repo.updateTexts(detail.bill.id, note: text),
  );

  Future<void> _editText({
    required BillDetail source,
    required String title,
    required String initial,
    required String hint,
    required Future<void> Function(BillRepository repo, String text) save,
    int lines = 1,
  }) async {
    final ctrl = TextEditingController(text: initial.trim());
    var saving = false;
    String? error;
    final saved = await showDialog<bool>(
      context: context,
      builder: (_) => StatefulBuilder(builder: (ctx, setDialogState) {
        final c = ctx.colors;
        Future<void> submit() async {
          if (saving || !mounted) return;
          final text = ctrl.text.trim();
          if (text == initial.trim()) {
            Navigator.of(ctx).pop(false);
            return;
          }
          setDialogState(() => saving = true);
          try {
            await _saveDetail(source, (repo) => save(repo, text));
            if (ctx.mounted) Navigator.of(ctx).pop(true);
          } catch (e) {
            if (!ctx.mounted) return;
            setDialogState(() {
              saving = false;
              error = e is EditConflict ? e.message : '保存失败，请重试';
            });
          }
        }
        return AlertDialog(
          backgroundColor: c.surface,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
          title: Text(
            title,
            style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: c.text),
          ),
          content: SizedBox(
            width: double.maxFinite,
            child: TextField(
              key: const ValueKey('detail-text-field'),
              controller: ctrl,
              autofocus: true,
              minLines: lines > 1 ? 3 : 1,
              maxLines: lines,
              style: TextStyle(fontSize: 13.5, color: c.text, height: 1.5),
              readOnly: saving,
              decoration: InputDecoration(hintText: hint, errorText: error, errorMaxLines: 2),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: Text('取消', style: TextStyle(color: c.text2)),
            ),
            TextButton(
              key: const ValueKey('detail-text-save'),
              onPressed: saving ? null : submit,
              child: Text('保存', style: TextStyle(color: c.pInk, fontWeight: FontWeight.w800)),
            ),
          ],
        );
      }),
    );
    if (saved == true && mounted) showAppSnack(context, '已保存');
  }

  Future<void> _editCategory(BillDetail detail, List<Category> categories) async {
    final picked = await showCategoryPickSheet(
      context,
      title: '改分类',
      categories: categories,
      kind: detail.bill.type == BillType.income ? CategoryKind.income : CategoryKind.expense,
      initialSelectedId: detail.bill.categoryId,
      confirmLabel: '改到这里',
      keyPrefix: 'detail-category',
    );
    if (picked == null || !mounted || picked.id == detail.bill.categoryId) return;
    await _quickSave(
      detail,
      (repo) => repo.batchSetCategory([detail.bill.id], picked.id),
      '分类改为「${categoryPathName(picked, categories)}」',
    );
  }

  Future<void> _editAccount(BillDetail detail) async {
    final accounts = await ref.read(accountRepositoryProvider).getAccounts(includeArchived: false);
    if (!mounted) return;
    if (accounts.isEmpty) {
      showAppSnack(context, '没有可用账户，请先到「我的 › 资产账户」新建');
      return;
    }
    bool isCurrent(Account a) =>
        detail.bill.accountId == null ? a.name == detail.bill.account : a.id == detail.bill.accountId;
    final current = accounts.where(isCurrent).firstOrNull;
    final pickedId = await showAccountPicker(
      context,
      title: '改账户',
      accounts: accounts,
      keyPrefix: 'detail-account-',
      selectedId: current?.id,
    );
    if (pickedId == null || !mounted || pickedId == current?.id) return;
    final picked = accounts.firstWhere((a) => a.id == pickedId);
    await _quickSave(
      detail,
      (repo) => repo.batchSetAccount([detail.bill.id], picked.id),
      '账户改为「${picked.name}」',
    );
  }

  Future<void> _editMember(BillDetail detail, String? myMemberUuid) async {
    final members = ref.read(membersProvider).value ?? const <Member>[];
    if (members.isEmpty) return;
    final picked = await showOptionSheet<Member>(
      context,
      title: '改记账人',
      options: members,
      keyOf: (m) => 'detail-member-${m.id}',
      labelOf: (m) => memberDisplayName(m, myMemberUuid),
      leadingOf: (m, c) =>
          MiniAvatar(name: memberAvatarName(m, myMemberUuid), slot: m.colorSlot, size: 20),
      selected: (m) => m.id == detail.bill.memberId,
    );
    if (picked == null || !mounted || picked.id == detail.bill.memberId) return;
    await _quickSave(
      detail,
      (repo) => repo.batchSetMember([detail.bill.id], picked.id),
      '记账人改为「${memberDisplayName(picked, myMemberUuid)}」',
    );
  }

  Future<void> _editTags(BillDetail detail) async {
    final before = {for (final t in detail.tags) t.id};
    final picked = await showTagPickerSheet(
      context,
      initialSelected: before,
      keyPrefix: 'detail-tag',
      confirmKey: 'detail-tag-confirm',
      title: '改标签',
    );
    if (picked == null || !mounted) return;
    final add = picked.difference(before).toList();
    final remove = before.difference(picked).toList();
    if (add.isEmpty && remove.isEmpty) return;
    await _quickSave(detail, (repo) async {
      if (add.isNotEmpty) await repo.batchAddTags([detail.bill.id], add);
      if (remove.isNotEmpty) await repo.batchRemoveTags([detail.bill.id], remove);
    }, '标签已更新');
  }

  Future<void> _editReimburse(BillDetail detail) async {
    final draft = await showReimburseEditor(
      context,
      billAmountCents: detail.bill.amount,
      refundedCents: detail.refundedCents,
      initialStatus: detail.bill.reimburseStatus,
      initialAmountCents: detail.bill.reimbursedAmount,
      initialDate: detail.bill.reimbursedAt,
      initialNote: detail.bill.reimburseNote,
    );
    if (draft == null || !mounted) return;
    try {
      final done = draft.status == ReimburseStatus.done;
      await _saveDetail(detail, (repo) => repo.updateReimbursement(
            billId: detail.bill.id,
            status: draft.status,
            reimbursedCents: done ? draft.amountCents : null,
            reimbursedAt: done ? draft.reimbursedAt : null,
            reimburseNote: done ? draft.note : '',
          ));
      if (mounted) showAppSnack(context, '报销设置已保存');
    } on EditConflict catch (e) {
      if (mounted) showAppSnack(context, e.message);
    } on ArgumentError catch (e) {
      if (mounted) showAppSnack(context, '保存失败：${e.message}');
    } catch (e) {
      if (mounted) showAppSnack(context, '保存失败：$e');
    }
  }

  /// 多端合并后退款（和报销）超过了原金额：说清多了多少、现在按多少算、该怎么办。
  Widget _buildOverNotice(BillDetail detail) {
    final what = !detail.hasReimbursement
        ? '退款'
        : (detail.hasRefund ? '退款和报销加起来' : '报销');
    final fix = !detail.hasReimbursement ? '退款' : (detail.hasRefund ? '退款或报销' : '报销');
    final base = detail.bill.type == BillType.income ? '原金额' : '原价';
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 2, 16, 6),
      child: NoticeBox(
        '$what比$base多 ${formatCents(detail.overCents, withSymbol: true)}，待核对。'
        '这笔先按 0 元计入收支，请改掉多余的一笔$fix。',
        key: const ValueKey('bill-detail-over'),
        tone: NoticeTone.warning,
      ),
    );
  }

  Widget _buildReimburseCard(BuildContext context, BillDetail detail) {
    final c = context.colors;
    final bill = detail.bill;
    final status = bill.reimburseStatus;
    final statusLabel = status == ReimburseStatus.done
        ? '已报销'
        : (status == ReimburseStatus.pending ? '待报销' : '不报销');
    final tint = status == ReimburseStatus.done
        ? c.successTint
        : (status == ReimburseStatus.pending ? c.c3Tint : c.surface2);
    return Container(
      margin: const EdgeInsets.fromLTRB(16, 9, 16, 0),
      padding: const EdgeInsets.fromLTRB(14, 10, 14, 10),
      decoration: BoxDecoration(
        color: c.surface,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: c.border),
        boxShadow: c.shadow1,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 7,
                height: 7,
                decoration: BoxDecoration(color: c.primary, shape: BoxShape.circle),
              ),
              const SizedBox(width: 6),
              Text('报销', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w800, color: c.text)),
              const SizedBox(width: 7),
              CandyTag(statusLabel, background: tint),
              const Spacer(),
              TextButton(
                key: const ValueKey('bill-reimburse-edit'),
                onPressed: () => _editReimburse(detail),
                style: TextButton.styleFrom(
                  minimumSize: const Size(0, 28),
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                child: Text(
                  status == ReimburseStatus.none ? '设置报销' : '修改报销',
                  style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w800, color: c.pInk),
                ),
              ),
            ],
          ),
          if (status == ReimburseStatus.pending)
            Padding(
              padding: const EdgeInsets.only(top: 3),
              child: Text(
                '这笔账待报销，已计入主页「待报销」合计。',
                style: TextStyle(fontSize: 10, fontWeight: FontWeight.w600, color: c.text2),
              ),
            ),
          if (status == ReimburseStatus.done)
            Padding(
              padding: const EdgeInsets.only(top: 3),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '已报销 ${formatCents(bill.reimbursedAmount, withSymbol: true)}'
                    '${bill.reimbursedAt == null ? '' : ' · ${fullDateLabel(bill.reimbursedAt!)}'}',
                    key: const ValueKey('bill-detail-reimburse-summary'),
                    style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w700, color: c.text),
                  ),
                  if (bill.reimburseNote.trim().isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: Text(
                        bill.reimburseNote.trim(),
                        style: TextStyle(fontSize: 10, fontWeight: FontWeight.w600, color: c.text2),
                      ),
                    ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildInfoCard(BuildContext context, BillDetail detail, List<Category> categories) {
    final c = context.colors;
    final bill = detail.bill;
    final member = detail.member;
    final myMemberUuid = ref.watch(ledgerIdentityProvider).memberUuid;
    final netText = formatCents(detail.netAmountCents, withSymbol: true);
    final lossParts = <String>[
      '${detail.hasDiscount ? '实付' : '原价'} ${formatCents(bill.amount, withSymbol: true)}',
    ];
    if (detail.hasRefund) {
      lossParts.add('累计退款 ${formatCents(detail.refundedCents, withSymbol: true)}');
    }
    if (detail.hasReimbursement) {
      lossParts.add('已报销 ${formatCents(detail.reimbursedCents, withSymbol: true)}');
    }
    final lossFormula = lossParts.join(' − ');
    return Container(
      margin: const EdgeInsets.fromLTRB(16, 6, 16, 0),
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 10),
      decoration: BoxDecoration(
        color: c.surface,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: c.border),
        boxShadow: c.shadow1,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              CategoryIconBox(category: detail.category, size: 40),
              const SizedBox(width: 9),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      _titleOf(detail),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w800, color: c.text, height: 1.25),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '${_categoryPath(detail, categories)} · ${dateTimeLabel(bill.occurredAt)}',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 10, fontWeight: FontWeight.w600, color: c.text2),
                    ),
                    if (bill.recurringRuleId != null ||
                        bill.reimburseStatus != ReimburseStatus.none)
                      Padding(
                        padding: const EdgeInsets.only(top: 4),
                        child: Wrap(
                          spacing: 5,
                          runSpacing: 4,
                          children: [
                            if (bill.recurringRuleId != null)
                              CandyTag('周期', background: c.c1Tint),
                            if (bill.reimburseStatus == ReimburseStatus.pending)
                              CandyTag('待报销', background: c.c3Tint),
                            if (bill.reimburseStatus == ReimburseStatus.done)
                              CandyTag('已报销', background: c.successTint),
                          ],
                        ),
                      ),
                  ],
                ),
              ),
              const SizedBox(width: 6),
              Column(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Text(
                    _signOf(bill.type, bill.amount),
                    style: TextStyle(fontSize: 16.5, fontWeight: FontWeight.w800, color: c.text, height: 1.2),
                  ),
                  if (detail.hasDeductions)
                    Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: Text(
                        '净额 $netText',
                        style: TextStyle(fontSize: 9, fontWeight: FontWeight.w800, color: c.pInk),
                      ),
                    ),
                ],
              ),
            ],
          ),
          if (detail.hasDeductions) ...[
            const SizedBox(height: 8),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              decoration: BoxDecoration(
                color: c.surface2,
                borderRadius: BorderRadius.circular(10),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      lossFormula,
                      key: const ValueKey('bill-detail-net-formula'),
                      style: TextStyle(fontSize: 10, fontWeight: FontWeight.w700, color: c.text2),
                    ),
                  ),
                  const SizedBox(width: 6),
                  Text(
                    '净额 $netText',
                    style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w800, color: c.pInk),
                  ),
                ],
              ),
            ),
          ],
          if (detail.hasDiscount) ...[
            const SizedBox(height: 8),
            Container(
              key: const ValueKey('bill-detail-discount'),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              decoration: BoxDecoration(
                color: c.c4Tint,
                borderRadius: BorderRadius.circular(10),
              ),
              child: Row(
                children: [
                  Icon(Icons.local_offer_outlined, size: 13, color: c.pInk),
                  const SizedBox(width: 5),
                  Expanded(
                    child: Text(
                      '原价 ${formatCents(detail.originalAmountCents, withSymbol: true)} − 优惠 ${formatCents(detail.discountCents, withSymbol: true)} = 实付 ${formatCents(bill.amount, withSymbol: true)}',
                      style: TextStyle(
                        fontSize: 10,
                        fontWeight: FontWeight.w700,
                        color: c.pInk,
                        height: 1.4,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
          const SizedBox(height: 8),
          _kv(
            context,
            '分类',
            onTap: () => _editCategory(detail, categories),
            tapKey: 'detail-edit-category',
            Text(
              _categoryPath(detail, categories),
              style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w700, color: c.text, height: 1.55),
            ),
          ),
          _kv(
            context,
            '账户',
            onTap: () => _editAccount(detail),
            tapKey: 'detail-edit-account',
            Text(
              bill.account.isEmpty ? '点这里选账户' : bill.account,
              style: TextStyle(
                fontSize: 10.5,
                fontWeight: FontWeight.w700,
                color: bill.account.isEmpty ? c.text2 : c.text,
                height: 1.55,
              ),
            ),
          ),
          if (bill.merchant.trim().isNotEmpty) ...[
            _kv(
              context,
              '商户',
              onTap: () => _editText(
                source: detail,
                title: '改商户',
                initial: bill.merchant,
                hint: '店名',
                save: (repo, text) => repo.updateTexts(bill.id, merchant: text),
              ),
              tapKey: 'detail-edit-merchant',
              Text(
                bill.merchant.trim(),
                key: const ValueKey('bill-detail-merchant'),
                style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w700, color: c.text, height: 1.55),
              ),
            ),
          ],
          _kv(
            context,
            '记账人',
            onTap: () => _editMember(detail, myMemberUuid),
            tapKey: 'detail-edit-member',
            Row(
              children: [
                MiniAvatar(
                  name: memberAvatarName(member, myMemberUuid),
                  slot: member?.colorSlot ?? 0,
                  size: 15,
                ),
                const SizedBox(width: 4),
                Flexible(
                  child: Text(
                    '${memberRecorderLabel(member, myMemberUuid)}的 · ${shortDateTime(bill.occurredAt)}',
                    style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w700, color: c.text, height: 1.55),
                  ),
                ),
              ],
            ),
          ),
          _kv(
            context,
            '备注',
            onTap: () => _editNote(detail),
            tapKey: 'detail-edit-note',
            bill.note.trim().isEmpty
                ? Text(
                    '点这里写备注',
                    key: const ValueKey('bill-detail-note'),
                    style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w700, color: c.text2, height: 1.55),
                  )
                // 点一下是修改，长按可以选字复制。
                : SelectableText(
                    bill.note.trim(),
                    key: const ValueKey('bill-detail-note'),
                    onTap: () => _editNote(detail),
                    style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w700, color: c.text, height: 1.55),
                  ),
          ),
          _kv(
            context,
            '标签',
            onTap: () => _editTags(detail),
            tapKey: 'detail-edit-tags',
            detail.tags.isEmpty
                ? Text('点这里加标签', style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w700, color: c.text2, height: 1.55))
                : Wrap(
                    spacing: 5,
                    runSpacing: 4,
                    children: [
                      for (final tag in detail.tags)
                        CandyTag(
                          tagLabel(tag.name, emoji: tag.emoji),
                          background: tagBackground(c, tag.name, color: tag.color),
                          foreground: tagForeground(c, tag.name, color: tag.color),
                        ),
                    ],
                  ),
          ),
        ],
      ),
    );
  }

  Widget _step(AppColors c, String label, bool active) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2.5),
      decoration: BoxDecoration(
        color: active ? c.primarySoft : c.surface2,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 9,
          fontWeight: active ? FontWeight.w800 : FontWeight.w700,
          color: active ? c.text : c.text2,
          height: 1.3,
        ),
      ),
    );
  }

  Widget _buildRefundCard(BuildContext context, BillDetail detail, MediaStore mediaStore) {
    final c = context.colors;
    final status = detail.refundStatus;
    return Container(
      margin: const EdgeInsets.fromLTRB(16, 9, 16, 0),
      padding: const EdgeInsets.fromLTRB(14, 11, 14, 11),
      decoration: BoxDecoration(
        color: c.surface,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: c.border),
        boxShadow: c.shadow1,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 7,
                height: 7,
                decoration: BoxDecoration(color: c.primary, shape: BoxShape.circle),
              ),
              const SizedBox(width: 6),
              Text('退款记录', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w800, color: c.text)),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '已退 ${formatCents(detail.refundedCents, withSymbol: true)} · 共 ${detail.refunds.length} 笔',
                  textAlign: TextAlign.end,
                  style: TextStyle(fontSize: 10, fontWeight: FontWeight.w700, color: c.text2),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Wrap(
            crossAxisAlignment: WrapCrossAlignment.center,
            runSpacing: 4,
            children: [
              _step(c, '无退款', status == RefundStatus.none),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4),
                child: Text('›', style: TextStyle(fontSize: 10, fontWeight: FontWeight.w800, color: c.text2)),
              ),
              _step(c, '部分退款', status == RefundStatus.partial),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4),
                child: Text('›', style: TextStyle(fontSize: 10, fontWeight: FontWeight.w800, color: c.text2)),
              ),
              _step(c, '全额退款', status == RefundStatus.full || status == RefundStatus.over),
            ],
          ),
          if (detail.refunds.isEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 8, bottom: 2),
              child: Text(
                '还没有退款记录；退款会挂在这笔账单下，按净额统计。',
                style: TextStyle(fontSize: 10, fontWeight: FontWeight.w600, color: c.text2),
              ),
            )
          else
            for (final item in detail.refunds) ...[
              Padding(
                padding: const EdgeInsets.only(top: 7),
                child: Divider(height: 1, thickness: 1, color: c.lineSoft),
              ),
              _buildRefundItem(context, item, mediaStore),
            ],
          const SizedBox(height: 8),
          Material(
            color: c.pTint,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(12),
              side: BorderSide(color: c.pLine, width: 1.5),
            ),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: ref.watch(ledgerReadOnlyReasonProvider) == null
                  ? () => context.push(AppRoutes.billRefundPath(widget.billId))
                  : null,
              child: SizedBox(
                height: 38,
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Icon(Icons.add_rounded, size: 15, color: c.pInk),
                    const SizedBox(width: 3),
                    Text('添加退款', style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w800, color: c.pInk)),
                    const SizedBox(width: 6),
                    Flexible(
                      child: Text(
                        '可多次部分退款，每次都写详情、加图片',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 9, fontWeight: FontWeight.w600, color: c.text2),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildRefundItem(BuildContext context, RefundWithAttachments item, MediaStore mediaStore) {
    final c = context.colors;
    final r = item.refund;
    final atts = item.attachments;
    return InkWell(
      key: ValueKey('refund-item-${r.id}'),
      borderRadius: BorderRadius.circular(10),
      onTap: () => _showRefundSheet(item, mediaStore),
      child: Padding(
      padding: const EdgeInsets.symmetric(vertical: 7),
      child: Row(
        children: [
          if (atts.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: GestureDetector(
                onTap: () => openImageViewer(
                  context,
                  attachments: atts,
                  mediaStore: mediaStore,
                ),
                child: ThumbImage(
                  file: mediaStore.thumbFile(atts.first.thumbPath),
                  seed: atts.first.sha256,
                  width: 36,
                  height: 36,
                  radius: 10,
                  iconSize: 16,
                ),
              ),
            )
          else
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: Container(
                width: 36,
                height: 36,
                decoration: BoxDecoration(
                  color: c.surface2,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Icon(Icons.receipt_long_outlined, size: 16, color: c.text2),
              ),
            ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Text(
                      '-${formatCents(r.amount, withSymbol: true)}',
                      style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w800, color: c.dangerInk),
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        r.reason.trim().isEmpty ? '退款' : r.reason.trim(),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w700, color: c.text),
                      ),
                    ),
                    const SizedBox(width: 4),
                    Text(
                      shortDateTime(r.occurredAt),
                      style: TextStyle(fontSize: 9, fontWeight: FontWeight.w600, color: c.text2),
                    ),
                  ],
                ),
                if (atts.length > 1)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Text(
                      '附图 ${atts.length} 张 · 点缩略图查看',
                      style: TextStyle(fontSize: 9.5, fontWeight: FontWeight.w600, color: c.text2),
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(width: 2),
          Icon(Icons.chevron_right_rounded, size: 16, color: c.text2),
        ],
      ),
      ),
    );
  }

  /// 删掉这笔退款后净额怎么变：超额账单上删掉多余的一笔，净额可能还是 0。
  String _refundDeleteHint(Refund r, BillDetail detail) {
    final back = computeNetAmountCents(
      amountCents: detail.bill.amount,
      refundedCents: detail.refundedCents - r.amount,
      reimbursedCents: detail.reimbursedCents,
    ) - detail.netAmountCents;
    return back > 0
        ? '删除后这笔账单的净额会加回 ${formatCents(back, withSymbol: true)}。'
        : '删除后这笔账单的净额仍是 ${formatCents(0, withSymbol: true)}。';
  }

  /// 点退款记录：看完整原因和全部附图；记错了可以修改，或删掉（需要确认）。
  Future<void> _showRefundSheet(RefundWithAttachments item, MediaStore mediaStore) async {
    final r = item.refund;
    final atts = item.attachments;
    final action = await showCandySheet<String>(
      context,
      builder: (ctx) {
        final c = ctx.colors;
        return ConstrainedBox(
          constraints: BoxConstraints(maxHeight: MediaQuery.of(ctx).size.height * 0.75),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Text('退款详情', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w800, color: c.text)),
                    const Spacer(),
                    Text(
                      fullDateLabel(r.occurredAt),
                      style: TextStyle(fontSize: 10, fontWeight: FontWeight.w700, color: c.text2),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Text(
                  '-${formatCents(r.amount, withSymbol: true)}',
                  style: TextStyle(fontSize: 22, fontWeight: FontWeight.w800, color: c.dangerInk),
                ),
                const SizedBox(height: 6),
                Text(
                  r.reason.trim().isEmpty ? '没有填写退款原因' : r.reason.trim(),
                  key: const ValueKey('refund-sheet-reason'),
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    height: 1.5,
                    color: r.reason.trim().isEmpty ? c.text2 : c.text,
                  ),
                ),
                if (atts.isNotEmpty) ...[
                  const SizedBox(height: 10),
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      for (var i = 0; i < atts.length; i++)
                        GestureDetector(
                          onTap: () => openImageViewer(
                            ctx,
                            attachments: atts,
                            mediaStore: mediaStore,
                            initialIndex: i,
                          ),
                          child: ThumbImage(
                            file: mediaStore.thumbFile(atts[i].thumbPath),
                            seed: atts[i].sha256,
                            width: 56,
                            height: 56,
                            radius: 10,
                            iconSize: 18,
                          ),
                        ),
                    ],
                  ),
                ],
                const SizedBox(height: 12),
                _sheetRow(ctx, Icons.edit_outlined, '修改这笔退款', () => Navigator.of(ctx).pop('edit')),
                _sheetRow(
                  ctx,
                  Icons.delete_outline_rounded,
                  '删除这笔退款',
                  () => Navigator.of(ctx).pop('delete'),
                  danger: true,
                ),
                _sheetRow(ctx, Icons.close_rounded, '关闭', () => Navigator.of(ctx).pop()),
              ],
            ),
          ),
        );
      },
    );
    if (!mounted) return;
    if (action == 'edit') {
      context.push(AppRoutes.billRefundPath(widget.billId, edit: r.id));
      return;
    }
    if (action != 'delete') return;
    final detail = ref.read(billDetailProvider(widget.billId)).value;
    if (detail == null || !detail.refunds.any((it) => it.refund == r)) {
      showAppSnack(context, '账单或退款已有变化，请重新确认');
      return;
    }
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) {
        final c = ctx.colors;
        return AlertDialog(
          backgroundColor: c.surface,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
          title: Text('删除这笔退款？', style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: c.text)),
          content: Text(
            _refundDeleteHint(r, detail),
            style: TextStyle(fontSize: 12, color: c.text2),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: Text('再想想', style: TextStyle(color: c.text2)),
            ),
            TextButton(
              key: const ValueKey('refund-delete-confirm'),
              onPressed: () => Navigator.of(ctx).pop(true),
              child: Text('删除', style: TextStyle(color: c.dangerInk, fontWeight: FontWeight.w800)),
            ),
          ],
        );
      },
    );
    if (confirmed != true || !mounted) return;
    try {
      await ref.read(refundRepositoryProvider).softDeleteRefund(r.id, expected: item, expectedBill: detail);
      if (mounted) showAppSnack(context, '退款已删除');
    } on EditConflict {
      if (mounted) showAppSnack(context, '账单、退款或图片已有变化，请重新确认');
    } catch (e) {
      if (mounted) showAppSnack(context, '删除失败：$e');
    }
  }

  Widget _buildBottomBar(BuildContext context, BillDetail detail) {
    final c = context.colors;
    final readOnly = ref.watch(ledgerReadOnlyReasonProvider);
    final writable = readOnly == null;
    return Container(
      decoration: BoxDecoration(
        color: c.glassStrong,
        border: Border(top: BorderSide(color: c.border)),
      ),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
          child: Row(
            children: [
              Expanded(
                child: _BarButton(
                  icon: Icons.edit_outlined,
                  label: '编辑账单',
                  onTap: writable ? () => context.push(AppRoutes.billEditPath(widget.billId)) : null,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: _BarButton(
                  key: const ValueKey('detail-copy-bill'),
                  icon: Icons.copy_rounded,
                  label: '复制账单',
                  onTap: writable ? () => context.push(AppRoutes.billCopyPath(widget.billId)) : null,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: _BarButton(
                  icon: Icons.add_rounded,
                  label: '再记一笔',
                  primary: true,
                  onTap: writable ? () => context.push(AppRoutes.billNew) : null,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _BarButton extends StatelessWidget {
  const _BarButton({
    super.key,
    required this.icon,
    required this.label,
    required this.onTap,
    this.primary = false,
  });

  final IconData icon;
  final String label;

  /// 当前账本不能记账时为 null，按钮变淡。
  final VoidCallback? onTap;
  final bool primary;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Opacity(
      opacity: onTap == null ? 0.45 : 1,
      child: Material(
        color: primary ? c.primary : c.surface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(14),
          side: primary ? BorderSide.none : BorderSide(color: c.border, width: 1.5),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: SizedBox(
            height: 46,
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(icon, size: 17, color: primary ? c.onPrimary : c.text),
                const SizedBox(width: 5),
                // 三个按钮并排，字号调大时缩一点，不挤出去。
                Flexible(
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(
                      label,
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w800,
                        color: primary ? c.onPrimary : c.text,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
