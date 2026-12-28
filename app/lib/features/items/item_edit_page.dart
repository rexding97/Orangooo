import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/router/app_router.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_tints.dart';
import '../../core/utils/money.dart';
import '../../core/widgets/candy_widgets.dart';
import '../../core/widgets/load_failure.dart';
import '../../data/database/app_database.dart';
import '../../data/repositories/edit_conflict.dart';
import '../../data/providers.dart';
import '../../data/database/tables.dart';
import '../../data/repositories/item_repository.dart';
import '../add_bill/widgets/image_order_grid.dart';
import '../attachments/attachment_images.dart';

/// 新增 / 编辑物品。
class ItemEditPage extends ConsumerStatefulWidget {
  const ItemEditPage({super.key, this.editItemId});

  final int? editItemId;

  @override
  ConsumerState<ItemEditPage> createState() => _ItemEditPageState();
}

class _ItemEditPageState extends ConsumerState<ItemEditPage> {
  final _nameCtrl = TextEditingController();
  final _brandCtrl = TextEditingController();
  final _specCtrl = TextEditingController();
  final _unitCtrl = TextEditingController(text: '件');
  final _qtyCtrl = TextEditingController(text: '1');
  final _costCtrl = TextEditingController();
  final _channelCtrl = TextEditingController();
  final _locationCtrl = TextEditingController();
  final _targetCtrl = TextEditingController();
  int? _typeId;
  DateTime _purchasedAt = DateTime.now();
  DateTime? _expiryAt;
  String _trackingMode = 'count';
  Item? _originalItem;
  List<Attachment> _originalAttachments = const [];
  List<DraftImage> _images = <DraftImage>[];
  bool _loading = false;
  bool _loadFailed = false;
  bool _saving = false;

  bool get _isEdit => widget.editItemId != null;

  @override
  void initState() {
    super.initState();
    _loading = _isEdit;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      try {
        await seedDefaultItemTypes(ref.read(appDatabaseProvider));
      } catch (_) {}
      if (mounted && _isEdit) await _load();
    });
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _loadFailed = false;
    });
    try {
      final detail = await ref.read(itemRepositoryProvider).getItemDetail(widget.editItemId!);
      if (detail == null) {
        if (mounted) {
          showAppSnack(context, '物品不存在或已删除');
          context.pop();
        }
        return;
      }
      if (!mounted) return;
      final item = detail.item;
      setState(() {
        _nameCtrl.text = item.name;
        _brandCtrl.text = item.brand;
        _specCtrl.text = item.spec;
        _unitCtrl.text = item.unit;
        _qtyCtrl.text = '${item.quantity}';
        _costCtrl.text = formatCents(item.totalCost);
        _channelCtrl.text = item.channel;
        _locationCtrl.text = item.location;
        _targetCtrl.text = item.targetCost > 0 ? formatCents(item.targetCost) : '';
        _typeId = item.typeId;
        _purchasedAt = item.purchasedAt;
        _expiryAt = item.expiryAt;
        _trackingMode = item.trackingMode;
        _originalItem = item;
        _originalAttachments = detail.attachments;
        _images = [for (final a in detail.attachments) DraftImage.existing(a)];
      });
    } catch (_) {
      _loadFailed = true;
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  void dispose() {
    _nameCtrl.dispose();
    _brandCtrl.dispose();
    _specCtrl.dispose();
    _unitCtrl.dispose();
    _qtyCtrl.dispose();
    _costCtrl.dispose();
    _channelCtrl.dispose();
    _locationCtrl.dispose();
    _targetCtrl.dispose();
    super.dispose();
  }

  void _back() {
    if (_saving) return;
    if (context.canPop()) {
      context.pop();
    } else {
      context.go(AppRoutes.items);
    }
  }

  Future<void> _pickDate({required bool expiry}) async {
    final now = DateTime.now();
    final picked = await showDatePicker(
      context: context,
      initialDate: expiry ? (_expiryAt ?? DateTime(now.year + 1)) : _purchasedAt,
      firstDate: DateTime(2000),
      lastDate: DateTime(now.year + 20),
    );
    if (picked == null || !mounted) return;
    setState(() {
      if (expiry) {
        _expiryAt = picked;
      } else {
        _purchasedAt = picked;
      }
    });
  }

  String _date(DateTime d) =>
      '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

  Future<void> _save() async {
    if (_saving || _loading || _loadFailed) return;
    final name = _nameCtrl.text.trim();
    if (name.isEmpty) {
      showAppSnack(context, '先填写物品名称');
      return;
    }
    final cost = parseYuanToCents(_costCtrl.text);
    if (_costCtrl.text.trim().isNotEmpty && cost == null) {
      showAppSnack(context, '请输入正确的花费金额');
      return;
    }
    final qty = int.tryParse(_qtyCtrl.text.trim());
    if (qty == null || qty < 0) {
      showAppSnack(context, '请输入正确的数量');
      return;
    }
    final target = _targetCtrl.text.trim().isEmpty ? 0 : parseYuanToCents(_targetCtrl.text);
    if (_targetCtrl.text.trim().isNotEmpty && target == null) {
      showAppSnack(context, '请输入正确的目标成本');
      return;
    }
    FocusScope.of(context).unfocus();
    setState(() => _saving = true);
    try {
      final repo = ref.read(itemRepositoryProvider);
      final mediaStore = ref.read(mediaStoreProvider);
      final attachRepo = ref.read(attachmentRepositoryProvider);
      final db = ref.read(appDatabaseProvider);
      // 新图片先存进图库，主记录和附件关联在同一个事务里：图片写失败时物品也回滚，重试不会多出一条。
      final imported = await importDraftImages(
        mediaStore: mediaStore,
        drafts: _images,
        kind: 'item',
      );
      if (!mounted) return;
      if (_isEdit) {
        final itemId = widget.editItemId!;
        await db.transaction(() async {
          await repo.updateItem(
            id: itemId,
            expected: _originalItem!,
            typeId: _typeId,
            name: name,
            brand: _brandCtrl.text,
            spec: _specCtrl.text,
            unit: _unitCtrl.text,
            quantity: qty,
            totalCostCents: cost ?? 0,
            purchasedAt: _purchasedAt,
            channel: _channelCtrl.text,
            location: _locationCtrl.text,
            expiryAt: _expiryAt,
            trackingMode: _trackingMode,
            targetCostCents: target ?? 0,
          );
          await syncDraftAttachments(
            repo: attachRepo,
            mediaStore: mediaStore,
            ownerType: AttachmentOwnerType.item,
            ownerId: itemId,
            originals: _originalAttachments,
            drafts: _images,
            kind: 'item',
            imported: imported,
          );
        });
        if (mounted) {
          Navigator.of(context).pop(true);
        }
      } else {
        final ledger = await ref.read(ledgerRepositoryProvider).getDefaultLedger();
        if (!mounted) return;
        final existing = ref.read(itemsProvider).value ?? const <ItemDetail>[];
        await db.transaction(() async {
          final itemId = await repo.createItem(
            ledgerId: ledger.id,
            typeId: _typeId,
            name: name,
            brand: _brandCtrl.text,
            spec: _specCtrl.text,
            unit: _unitCtrl.text,
            quantity: qty,
            totalCostCents: cost ?? 0,
            purchasedAt: _purchasedAt,
            channel: _channelCtrl.text,
            location: _locationCtrl.text,
            expiryAt: _expiryAt,
            trackingMode: _trackingMode,
            targetCostCents: target ?? 0,
            colorSlot: existing.length % 4,
          );
          await syncDraftAttachments(
            repo: attachRepo,
            mediaStore: mediaStore,
            ownerType: AttachmentOwnerType.item,
            ownerId: itemId,
            originals: const [],
            drafts: _images,
            kind: 'item',
            imported: imported,
          );
        });
        if (!mounted) return;
        showAppSnack(context, '已添加物品「$name」');
        Navigator.of(context).pop(true);
      }
    } on EditConflict catch (e) {
      if (mounted) showAppSnack(context, e.message);
    } catch (_) {
      if (mounted) showAppSnack(context, '保存失败，请检查图片和存储空间后重试');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  InputDecoration _dec(AppColors c, String hint) => InputDecoration(
        hintText: hint,
        hintStyle: TextStyle(fontSize: 12, color: c.text2),
        filled: true,
        fillColor: c.surface2,
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide.none,
        ),
        contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
      );

  Widget _field(
    AppColors c,
    String label,
    TextEditingController ctrl,
    String hint, {
    Key? key,
    TextInputType? keyboardType,
    int? maxLines = 1,
  }) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(left: 2, bottom: 4),
            child: Text(label, style: TextStyle(fontSize: 11, fontWeight: FontWeight.w800, color: c.text2)),
          ),
          TextField(
            key: key,
            controller: ctrl,
            keyboardType: keyboardType,
            maxLines: maxLines,
            style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: c.text),
            decoration: _dec(c, hint),
          ),
        ],
      ),
    );
  }

  Widget _dateRow(AppColors c, String label, DateTime? value, VoidCallback onTap, {VoidCallback? onClear}) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(left: 2, bottom: 4),
            child: Text(label, style: TextStyle(fontSize: 11, fontWeight: FontWeight.w800, color: c.text2)),
          ),
          InkWell(
            onTap: onTap,
            borderRadius: BorderRadius.circular(12),
            child: Container(
              height: 40,
              padding: const EdgeInsets.symmetric(horizontal: 10),
              decoration: BoxDecoration(
                color: c.surface2,
                borderRadius: BorderRadius.circular(12),
              ),
              child: Row(
                children: [
                  Icon(Icons.calendar_today_outlined, size: 14, color: c.text2),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      value == null ? '不设置' : _date(value),
                      style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: value == null ? c.text2 : c.text),
                    ),
                  ),
                  if (value != null && onClear != null)
                    GestureDetector(
                      onTap: onClear,
                      child: Icon(Icons.close_rounded, size: 16, color: c.text2),
                    ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final types = ref.watch(itemTypesProvider).value ?? const <ItemType>[];
    final page = Scaffold(
      backgroundColor: c.bg,
      body: SafeArea(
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
                          _isEdit ? '编辑物品' : '新增物品',
                          style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800, color: c.text),
                        ),
                      ),
                    ),
                    CandyPillButton(
                      key: const ValueKey('item-save'),
                      label: _saving ? '保存中…' : '保存',
                      height: 30,
                      onTap: _saving || _loading || _loadFailed ? null : _save,
                    ),
                  ],
                ),
              ),
            ),
            Expanded(
              child: _loadFailed
                  ? LoadFailure(message: '物品加载失败', onRetry: _load)
                  : _loading
                  ? Center(child: CircularProgressIndicator(strokeWidth: 2.5, color: c.primary))
                  : ListView(
                      padding: const EdgeInsets.fromLTRB(16, 6, 16, 28),
                      children: [
                        Container(
                          padding: const EdgeInsets.fromLTRB(12, 12, 12, 4),
                          decoration: BoxDecoration(
                            color: c.surface,
                            borderRadius: BorderRadius.circular(18),
                            border: Border.all(color: c.border),
                          ),
                          child: Column(
                            children: [
                              _field(c, '物品名称', _nameCtrl, '例如：好奇小森林纸尿裤', key: const ValueKey('item-name-field')),
                              Row(
                                children: [
                                  Expanded(child: _field(c, '品牌', _brandCtrl, '例如：好奇 Huggies')),
                                  const SizedBox(width: 8),
                                  Expanded(child: _field(c, '规格', _specCtrl, '例如：S码 4-8kg')),
                                ],
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(height: 10),
                        Container(
                          padding: const EdgeInsets.fromLTRB(12, 12, 12, 4),
                          decoration: BoxDecoration(
                            color: c.surface,
                            borderRadius: BorderRadius.circular(18),
                            border: Border.all(color: c.border),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Padding(
                                padding: const EdgeInsets.only(left: 2, bottom: 6),
                                child: Text('物品分类', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w800, color: c.text2)),
                              ),
                              Wrap(
                                spacing: 6,
                                runSpacing: 6,
                                children: [
                                  _typeChip(c, null, '未分类'),
                                  for (final t in types) _typeChip(c, t.id, t.name),
                                ],
                              ),
                              const SizedBox(height: 12),
                              Row(
                                children: [
                                  Expanded(child: _field(c, '当前数量', _qtyCtrl, '1', key: const ValueKey('item-qty-field'), keyboardType: TextInputType.number)),
                                  const SizedBox(width: 8),
                                  Expanded(child: _field(c, '单位', _unitCtrl, '件 / 包 / 片', key: const ValueKey('item-unit-field'))),
                                ],
                              ),
                              _field(c, '累计花费（元）', _costCtrl, '0.00', key: const ValueKey('item-cost-field'), keyboardType: const TextInputType.numberWithOptions(decimal: true)),
                            ],
                          ),
                        ),
                        const SizedBox(height: 10),
                        Container(
                          padding: const EdgeInsets.fromLTRB(12, 12, 12, 4),
                          decoration: BoxDecoration(
                            color: c.surface,
                            borderRadius: BorderRadius.circular(18),
                            border: Border.all(color: c.border),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Padding(
                                padding: const EdgeInsets.only(left: 2, bottom: 6),
                                child: Text('统计方式', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w800, color: c.text2)),
                              ),
                              Row(
                                children: [
                                  Expanded(
                                    child: _modeChip(
                                      c,
                                      key: const ValueKey('item-mode-count'),
                                      label: '按使用次数 · 次均成本',
                                      selected: _trackingMode == 'count',
                                      onTap: () => setState(() => _trackingMode = 'count'),
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  Expanded(
                                    child: _modeChip(
                                      c,
                                      key: const ValueKey('item-mode-days'),
                                      label: '按陪伴天数 · 日均成本',
                                      selected: _trackingMode == 'days',
                                      onTap: () => setState(() => _trackingMode = 'days'),
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 10),
                              _field(
                                c,
                                _trackingMode == 'days' ? '目标日均成本（可选）' : '目标次均成本（可选）',
                                _targetCtrl,
                                '例如 0.50',
                                key: const ValueKey('item-target-field'),
                                keyboardType: const TextInputType.numberWithOptions(decimal: true),
                              ),
                              _dateRow(c, '购买日期', _purchasedAt, () => _pickDate(expiry: false)),
                              _dateRow(
                                c,
                                '到期日期（可选）',
                                _expiryAt,
                                () => _pickDate(expiry: true),
                                onClear: () => setState(() => _expiryAt = null),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(height: 10),
                        Container(
                          padding: const EdgeInsets.fromLTRB(12, 12, 12, 4),
                          decoration: BoxDecoration(
                            color: c.surface,
                            borderRadius: BorderRadius.circular(18),
                            border: Border.all(color: c.border),
                          ),
                          child: Column(
                            children: [
                              Row(
                                children: [
                                  Expanded(child: _field(c, '购入渠道（可选）', _channelCtrl, '例如：淘宝', key: const ValueKey('item-channel-field'))),
                                  const SizedBox(width: 8),
                                  Expanded(child: _field(c, '存储位置（可选）', _locationCtrl, '例如：婴儿房', key: const ValueKey('item-location-field'))),
                                ],
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(height: 10),
                        PendingImagesEditor(
                          key: const ValueKey('item-images-editor'),
                          images: _images,
                          maxImages: 10,
                          title: '物品图片',
                          keyPrefix: 'item-img',
                          onChanged: (next) => setState(() => _images = next),
                        ),
                      ],
                    ),
            ),
          ],
        ),
      ),
    );
    return PopScope<Object?>(
      canPop: !_saving,
      child: AbsorbPointer(absorbing: _saving, child: page),
    );
  }

  Widget _typeChip(AppColors c, int? id, String label) {
    final on = _typeId == id;
    return GestureDetector(
      key: ValueKey('item-type-option-${id ?? 'none'}'),
      behavior: HitTestBehavior.opaque,
      onTap: () => setState(() => _typeId = id),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: on ? c.primarySoft : c.surface2,
          borderRadius: BorderRadius.circular(999),
          border: Border.all(color: on ? c.primary : c.border),
        ),
        child: Text(
          label,
          style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w700, color: on ? c.pInk : c.text2),
        ),
      ),
    );
  }

  Widget _modeChip(
    AppColors c, {
    required Key key,
    required String label,
    required bool selected,
    required VoidCallback onTap,
  }) {
    return GestureDetector(
      key: key,
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: selected ? c.primarySoft : c.surface2,
          borderRadius: BorderRadius.circular(11),
          border: Border.all(color: selected ? c.primary : c.border),
        ),
        child: Text(
          label,
          textAlign: TextAlign.center,
          style: TextStyle(
            fontSize: 10,
            fontWeight: selected ? FontWeight.w800 : FontWeight.w600,
            color: selected ? c.pInk : c.text2,
            height: 1.3,
          ),
        ),
      ),
    );
  }
}
