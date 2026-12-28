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
import '../../data/providers.dart';
import '../../data/repositories/item_repository.dart';
import '../attachments/attachment_images.dart';

/// 物品详情：总花费 / 库存 / 已陪伴 / 已使用 / 均价 / 分类 / 渠道 / 购买日期 + 日志与使用记录。
class ItemDetailPage extends ConsumerStatefulWidget {
  const ItemDetailPage({super.key, required this.itemId});

  final int itemId;

  @override
  ConsumerState<ItemDetailPage> createState() => _ItemDetailPageState();
}

class _ItemDetailPageState extends ConsumerState<ItemDetailPage> {
  bool _showUses = false;

  void _back() {
    if (context.canPop()) {
      context.pop();
    } else {
      context.go(AppRoutes.items);
    }
  }

  String _stamp(DateTime d) =>
      '${d.month}月${d.day}日 ${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';

  String _date(DateTime d) =>
      '${d.year}/${d.month.toString().padLeft(2, '0')}/${d.day.toString().padLeft(2, '0')}';

  Future<void> _buy(ItemDetail detail) async {
    final qtyCtrl = TextEditingController(text: '1');
    final amountCtrl = TextEditingController();
    final noteCtrl = TextEditingController();
    String? error;
    final result = await showDialog<({int qty, int amount, String note})>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) {
          final c = ctx.colors;
          void submit() {
            final qty = int.tryParse(qtyCtrl.text.trim());
            final amount = parseYuanToCents(amountCtrl.text);
            if (qty == null || qty <= 0) {
              setDialogState(() => error = '请输入正确的数量');
              return;
            }
            if (amount == null || amount < 0) {
              setDialogState(() => error = '请输入正确的金额');
              return;
            }
            Navigator.of(ctx).pop((qty: qty, amount: amount, note: noteCtrl.text.trim()));
          }

          return AlertDialog(
            key: const ValueKey('item-buy-dialog'),
            backgroundColor: c.surface,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
            title: Text(
              '买入 · ${detail.item.name}',
              style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: c.text),
            ),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        key: const ValueKey('item-buy-qty'),
                        controller: qtyCtrl,
                        keyboardType: TextInputType.number,
                        decoration: const InputDecoration(labelText: '数量'),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: TextField(
                        key: const ValueKey('item-buy-amount'),
                        controller: amountCtrl,
                        autofocus: true,
                        keyboardType: const TextInputType.numberWithOptions(decimal: true),
                        decoration: const InputDecoration(labelText: '花费', prefixText: '¥ '),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                TextField(
                  key: const ValueKey('item-buy-note'),
                  controller: noteCtrl,
                  decoration: const InputDecoration(labelText: '备注（可选）'),
                ),
                if (error != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Text(error!, style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: c.dangerInk)),
                  ),
              ],
            ),
            actions: [
              TextButton(onPressed: () => Navigator.of(ctx).pop(), child: Text('取消', style: TextStyle(color: c.text2))),
              TextButton(
                key: const ValueKey('item-buy-save'),
                onPressed: submit,
                child: Text('买入', style: TextStyle(color: c.pInk, fontWeight: FontWeight.w800)),
              ),
            ],
          );
        },
      ),
    );
    if (result == null || !mounted) return;
    try {
      await ref.read(itemRepositoryProvider).addBuy(
            itemId: detail.item.id,
            quantity: result.qty,
            amountCents: result.amount,
            occurredAt: DateTime.now(),
            note: result.note,
          );
      if (mounted) {
        showAppSnack(
          context,
          '已买入 +${result.qty}${detail.item.unit} · ${formatCents(result.amount, withSymbol: true)}',
        );
      }
    } catch (e) {
      if (mounted) showAppSnack(context, '保存失败：$e');
    }
  }

  Future<void> _use(ItemDetail detail) async {
    final qtyCtrl = TextEditingController(text: '1');
    final noteCtrl = TextEditingController();
    String? error;
    final result = await showDialog<({int qty, String note})>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) {
          final c = ctx.colors;
          void submit() {
            final qty = int.tryParse(qtyCtrl.text.trim());
            if (qty == null || qty <= 0) {
              setDialogState(() => error = '请输入正确的数量');
              return;
            }
            Navigator.of(ctx).pop((qty: qty, note: noteCtrl.text.trim()));
          }

          return AlertDialog(
            key: const ValueKey('item-use-dialog'),
            backgroundColor: c.surface,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
            title: Text(
              '使用 · ${detail.item.name}',
              style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: c.text),
            ),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  key: const ValueKey('item-use-qty'),
                  controller: qtyCtrl,
                  autofocus: true,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(labelText: '使用数量'),
                ),
                const SizedBox(height: 8),
                TextField(
                  key: const ValueKey('item-use-note'),
                  controller: noteCtrl,
                  decoration: const InputDecoration(labelText: '备注（可选）'),
                ),
                if (error != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Text(error!, style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: c.dangerInk)),
                  ),
              ],
            ),
            actions: [
              TextButton(onPressed: () => Navigator.of(ctx).pop(), child: Text('取消', style: TextStyle(color: c.text2))),
              TextButton(
                key: const ValueKey('item-use-save'),
                onPressed: submit,
                child: Text('使用', style: TextStyle(color: c.pInk, fontWeight: FontWeight.w800)),
              ),
            ],
          );
        },
      ),
    );
    if (result == null || !mounted) return;
    try {
      await ref.read(itemRepositoryProvider).addUse(
            itemId: detail.item.id,
            quantity: result.qty,
            occurredAt: DateTime.now(),
            note: result.note,
          );
      if (mounted) showAppSnack(context, '已记录使用 ${result.qty}${detail.item.unit}');
    } catch (e) {
      if (mounted) showAppSnack(context, '保存失败：$e');
    }
  }

  Future<void> _delete(ItemDetail detail) async {
    final c = context.colors;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: c.surface,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: Text(
          '删除物品「${detail.item.name}」？',
          style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: c.text),
        ),
        content: Text(
          '它的 ${detail.logs.length} 条日志也会一起删除。',
          style: TextStyle(fontSize: 12, color: c.text2, height: 1.5),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.of(ctx).pop(false), child: Text('取消', style: TextStyle(color: c.text2))),
          TextButton(
            key: const ValueKey('item-delete-confirm'),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text('删除', style: TextStyle(color: c.dangerInk, fontWeight: FontWeight.w800)),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    try {
      await ref.read(itemRepositoryProvider).deleteItem(detail.item.id);
      if (mounted) {
        showAppSnack(context, '已删除物品');
        _back();
      }
    } catch (e) {
      if (mounted) showAppSnack(context, '删除失败：$e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final repo = ref.watch(itemRepositoryProvider);
    return Scaffold(
      backgroundColor: c.bg,
      body: SafeArea(
        child: StreamBuilder<ItemDetail?>(
          key: ValueKey(widget.itemId),
          stream: repo.watchItemDetail(widget.itemId),
          builder: (context, snap) {
            final detail = snap.data;
            if (detail == null) {
              return Column(
                children: [
                  SizedBox(
                    height: 46,
                    child: Row(
                      children: [
                        const SizedBox(width: 14),
                        CandyIconButton(icon: Icons.chevron_left_rounded, tooltip: '返回', onTap: _back),
                      ],
                    ),
                  ),
                  Expanded(
                    child: Center(
                      child: snap.hasError
                          ? LoadFailure(message: '物品详情加载失败', onRetry: () => setState(() {}))
                          : snap.connectionState == ConnectionState.waiting
                          ? SizedBox(width: 24, height: 24, child: CircularProgressIndicator(strokeWidth: 2.5, color: c.primary))
                          : Text('物品不存在或已删除', style: TextStyle(fontSize: 13, color: c.text2)),
                    ),
                  ),
                ],
              );
            }
            final item = detail.item;
            // 手动调整库存或花费的记录和买入列在一起。
            final stockLogs = [for (final l in detail.logs) if (l.kind != 'use') l];
            final logs = _showUses ? detail.useLogs : stockLogs;
            final days = detail.daysToExpiry;
            return Column(
              children: [
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 14),
                  child: SizedBox(
                    height: 46,
                    child: Row(
                      children: [
                        CandyIconButton(icon: Icons.chevron_left_rounded, tooltip: '返回', onTap: _back),
                        Expanded(
                          child: Center(
                            child: Text(
                              item.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: c.text),
                            ),
                          ),
                        ),
                        CandyIconButton(
                          key: const ValueKey('item-detail-edit'),
                          icon: Icons.edit_outlined,
                          tooltip: '编辑物品',
                          onTap: () => context.push(AppRoutes.itemEditPath(item.id)),
                        ),
                        CandyIconButton(
                          key: const ValueKey('item-detail-delete'),
                          icon: Icons.delete_outline_rounded,
                          tooltip: '删除物品',
                          onTap: () => _delete(detail),
                        ),
                      ],
                    ),
                  ),
                ),
                Expanded(
                  child: ListView(
                    padding: const EdgeInsets.fromLTRB(16, 2, 16, 26),
                    children: [
                      _headerCard(c, detail, days),
                      const SizedBox(height: 8),
                      AttachmentImageStrip(
                        attachments: detail.attachments,
                        emptyText: '还没有图片，点右上角编辑可以添加图片附件',
                      ),
                      const SizedBox(height: 10),
                      Row(
                        children: [
                          Expanded(
                            child: _actionButton(
                              c,
                              key: const ValueKey('item-action-buy'),
                              icon: Icons.add_shopping_cart_rounded,
                              label: '买入',
                              filled: true,
                              onTap: () => _buy(detail),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: _actionButton(
                              c,
                              key: const ValueKey('item-action-use'),
                              icon: Icons.done_all_rounded,
                              label: '使用',
                              filled: false,
                              onTap: () => _use(detail),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      Container(
                        padding: const EdgeInsets.fromLTRB(10, 10, 10, 10),
                        decoration: BoxDecoration(
                          color: c.surface,
                          borderRadius: BorderRadius.circular(18),
                          border: Border.all(color: c.border),
                        ),
                        child: Column(
                          children: [
                            Row(
                              children: [
                                Expanded(child: _metric(c, '总花费', formatCents(item.totalCost, withSymbol: true), key: const ValueKey('item-detail-total'))),
                                Expanded(child: _metric(c, '当前库存', '${item.quantity}${item.unit}', key: const ValueKey('item-detail-qty'))),
                              ],
                            ),
                            const SizedBox(height: 10),
                            Row(
                              children: [
                                Expanded(child: _metric(c, '已陪伴', '${detail.companionDays} 天', key: const ValueKey('item-detail-days'))),
                                Expanded(child: _metric(c, '已使用', '${item.usedCount} 次', key: const ValueKey('item-detail-uses'))),
                              ],
                            ),
                            const SizedBox(height: 10),
                            Row(
                              children: [
                                Expanded(child: _metric(c, '均价', '${formatCents(detail.averageCents, withSymbol: true)}/${item.unit}', key: const ValueKey('item-detail-avg'))),
                                Expanded(
                                  child: _metric(
                                    c,
                                    detail.usesDays ? '日均成本' : '次均成本',
                                    detail.usesDays
                                        ? '${formatCents(detail.perDayCents, withSymbol: true)}/天'
                                        : '${formatCents(detail.perUseCents, withSymbol: true)}/次',
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 10),
                            Divider(height: 1, color: c.border),
                            const SizedBox(height: 8),
                            _infoRow(c, '物品分类', detail.typeName),
                            _infoRow(c, '购买渠道', item.channel.trim().isEmpty ? '—' : item.channel.trim()),
                            _infoRow(c, '存储位置', item.location.trim().isEmpty ? '—' : item.location.trim()),
                            _infoRow(c, '购买日期', _date(item.purchasedAt)),
                            if (item.expiryAt != null)
                              _infoRow(
                                c,
                                '到期日期',
                                '${_date(item.expiryAt!)}${days == null ? '' : (days >= 0 ? ' · 剩 $days 天' : ' · 过期 ${-days} 天')}',
                              ),
                            if (item.targetCost > 0)
                              _infoRow(
                                c,
                                detail.usesDays ? '目标日均' : '目标次均',
                                '${formatCents(item.targetCost, withSymbol: true)} · 已达成 ${(detail.targetProgress * 100).round()}%',
                              ),
                            if (item.brand.trim().isNotEmpty) _infoRow(c, '品牌', item.brand.trim()),
                            if (item.spec.trim().isNotEmpty) _infoRow(c, '规格', item.spec.trim()),
                          ],
                        ),
                      ),
                      const SizedBox(height: 12),
                      Container(
                        padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
                        decoration: BoxDecoration(
                          color: c.surface2,
                          borderRadius: BorderRadius.circular(999),
                        ),
                        child: Row(
                          children: [
                            Expanded(
                              child: _tabButton(
                                c,
                                key: const ValueKey('item-tab-logs'),
                                label: '物品日志 ${stockLogs.length}',
                                selected: !_showUses,
                                onTap: () => setState(() => _showUses = false),
                              ),
                            ),
                            Expanded(
                              child: _tabButton(
                                c,
                                key: const ValueKey('item-tab-uses'),
                                label: '使用记录 ${detail.useLogs.length}',
                                selected: _showUses,
                                onTap: () => setState(() => _showUses = true),
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 8),
                      if (logs.isEmpty)
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 22),
                          child: Text(
                            _showUses ? '还没有使用记录' : '还没有买入记录',
                            textAlign: TextAlign.center,
                            style: TextStyle(fontSize: 11.5, color: c.text2),
                          ),
                        )
                      else
                        for (final log in logs) _logRow(c, item, log),
                    ],
                  ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _headerCard(AppColors c, ItemDetail detail, int? days) {
    final item = detail.item;
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [c.pTint2, c.surface],
        ),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: c.pLine.withValues(alpha: 0.6)),
        boxShadow: c.shadow1,
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 52,
            height: 52,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: c.surface.withValues(alpha: 0.8),
              borderRadius: BorderRadius.circular(14),
            ),
            child: Icon(Icons.inventory_2_outlined, size: 26, color: c.pInk),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  item.name,
                  style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w800, color: c.text, height: 1.3),
                ),
                const SizedBox(height: 3),
                Text(
                  '${detail.typeName}${item.brand.trim().isEmpty ? '' : ' · ${item.brand.trim()}'}${item.spec.trim().isEmpty ? '' : ' · ${item.spec.trim()}'}',
                  style: TextStyle(fontSize: 10, fontWeight: FontWeight.w600, color: c.text2, height: 1.4),
                ),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  children: [
                    if (item.quantity > 0 && item.quantity < 5)
                      CandyTag('库存不多', background: c.c3Tint),
                    if (days != null)
                      CandyTag(
                        days >= 0 ? '剩 $days 天' : '过期 ${-days} 天',
                        background: days < 0 ? c.dangerTint : (days <= 30 ? c.warningTint : c.successTint),
                      ),
                    if (detail.targetProgress >= 1 && item.targetCost > 0)
                      CandyTag('已达成目标', background: c.successTint),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _metric(AppColors c, String label, String value, {Key? key}) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label, style: TextStyle(fontSize: 9.5, fontWeight: FontWeight.w700, color: c.text2)),
        const SizedBox(height: 2),
        FittedBox(
          fit: BoxFit.scaleDown,
          alignment: Alignment.centerLeft,
          child: Text(
            value,
            key: key,
            style: TextStyle(fontSize: 13, fontWeight: FontWeight.w800, color: c.text),
          ),
        ),
      ],
    );
  }

  Widget _infoRow(AppColors c, String label, String value) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 68,
            child: Text(label, style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w600, color: c.text2)),
          ),
          Expanded(
            child: Text(value, style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: c.text, height: 1.4)),
          ),
        ],
      ),
    );
  }

  Widget _actionButton(
    AppColors c, {
    required Key key,
    required IconData icon,
    required String label,
    required bool filled,
    required VoidCallback onTap,
  }) {
    return InkWell(
      key: key,
      onTap: onTap,
      borderRadius: BorderRadius.circular(12),
      child: Container(
        height: 40,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: filled ? c.primary : c.surface,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: filled ? c.primary : c.border),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 16, color: filled ? c.onPrimary : c.pInk),
            const SizedBox(width: 4),
            Text(
              label,
              style: TextStyle(fontSize: 12, fontWeight: FontWeight.w800, color: filled ? c.onPrimary : c.pInk),
            ),
          ],
        ),
      ),
    );
  }

  Widget _tabButton(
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
        height: 32,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: selected ? c.surface : Colors.transparent,
          borderRadius: BorderRadius.circular(999),
          boxShadow: selected ? c.shadow1 : null,
        ),
        child: Text(
          label,
          style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w800, color: selected ? c.text : c.text2),
        ),
      ),
    );
  }

  Widget _logRow(AppColors c, Item item, ItemLog log) {
    String label;
    IconData icon;
    Color color;
    switch (log.kind) {
      case 'create':
        label = '创建';
        icon = Icons.auto_awesome_outlined;
        color = c.pInk;
      case 'use':
        label = '使用';
        icon = Icons.remove_circle_outline_rounded;
        color = c.warningInk;
      case 'adjust':
        label = '调整';
        icon = Icons.tune_rounded;
        color = c.pInk;
      default:
        label = '买入';
        icon = Icons.add_shopping_cart_rounded;
        color = c.successInk;
    }
    final qty = log.deltaQuantity;
    final qtyText = '${qty >= 0 ? '+' : ''}$qty${item.unit}';
    final adjust = log.kind == 'adjust';
    // 调整记录的金额是花费的增减，可正可负；其他记录是花出去的钱。
    if (adjust && log.amount != 0) label = qty == 0 ? '调整花费' : '调整数量和花费';
    final money = adjust
        ? (log.amount == 0 ? null : '${log.amount > 0 ? '+' : '-'}${formatCents(log.amount.abs(), withSymbol: true)}')
        : (log.amount > 0 ? '-${formatCents(log.amount, withSymbol: true)}' : null);
    return Container(
      key: ValueKey('item-log-${log.id}'),
      margin: const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: c.surface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: c.border),
      ),
      child: Row(
        children: [
          Container(
            width: 28,
            height: 28,
            decoration: BoxDecoration(color: c.surface2, borderRadius: BorderRadius.circular(8)),
            child: Icon(icon, size: 15, color: color),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '$label · ${_stamp(log.occurredAt)}${log.unitPrice > 0 ? ' · 均价 ${formatCents(log.unitPrice, withSymbol: true)}' : ''}',
                  style: TextStyle(fontSize: 10, fontWeight: FontWeight.w700, color: c.text2),
                ),
                if (log.note.trim().isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Text(log.note.trim(), style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w600, color: c.text)),
                  ),
              ],
            ),
          ),
          const SizedBox(width: 6),
          Column(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              if (money != null)
                Text(
                  money,
                  style: TextStyle(fontSize: 11, fontWeight: FontWeight.w800, color: c.text),
                ),
              if (!adjust || qty != 0)
                Text(
                  qtyText,
                  style: TextStyle(
                    fontSize: 10.5,
                    fontWeight: FontWeight.w800,
                    color: qty >= 0 ? c.successInk : c.warningInk,
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }
}
