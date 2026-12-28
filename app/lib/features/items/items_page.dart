import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/router/app_router.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_tints.dart';
import '../../core/utils/money.dart';
import '../../core/widgets/candy_widgets.dart';
import '../../core/widgets/drag_effects.dart';
import '../../core/widgets/load_failure.dart';
import '../../data/database/app_database.dart';
import '../../data/providers.dart';
import '../../data/repositories/item_repository.dart';

/// 物品管理列表：类型平铺筛选 + 总花费/次均/日均 + 位置/渠道/分类筛选 + 物品卡片。
class ItemsPage extends ConsumerStatefulWidget {
  const ItemsPage({super.key});

  @override
  ConsumerState<ItemsPage> createState() => _ItemsPageState();
}

class _ItemsPageState extends ConsumerState<ItemsPage> {
  int? _typeId;
  String? _location;
  String? _channel;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      try {
        await seedDefaultItemTypes(ref.read(appDatabaseProvider));
      } catch (_) {}
    });
  }

  void _back() {
    if (context.canPop()) {
      context.pop();
    } else {
      context.go(AppRoutes.settings);
    }
  }

  Future<String?> _pickFilter(String title, List<String> values, String? current) async {
    final options = <String>['', ...values];
    final picked = await showCandySheet<String>(
      context,
      builder: (ctx) {
        final c = ctx.colors;
        return ConstrainedBox(
          constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(ctx).height * 0.6),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.only(left: 4, bottom: 6),
                child: Text(
                  title,
                  style: TextStyle(fontSize: 13, fontWeight: FontWeight.w800, color: c.text),
                ),
              ),
              Flexible(
                child: ListView(
                  shrinkWrap: true,
                  children: [
                    for (final v in options)
                      ListTile(
                        dense: true,
                        title: Text(
                          v.isEmpty ? '全部' : v,
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w700,
                            color: (current ?? '') == v ? c.pInk : c.text,
                          ),
                        ),
                        trailing: (current ?? '') == v
                            ? Icon(Icons.check_rounded, size: 17, color: c.primary)
                            : null,
                        onTap: () => Navigator.of(ctx).pop(v),
                      ),
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
    return picked;
  }

  Future<void> _manageTypes() async {
    await showCandySheet<void>(
      context,
      builder: (_) => const _TypeManageSheet(),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final typesAsync = ref.watch(itemTypesProvider);
    final itemsAsync = ref.watch(itemsProvider);
    final types = typesAsync.value ?? const <ItemType>[];
    final all = itemsAsync.value ?? const <ItemDetail>[];
    final effectiveType =
        types.any((t) => t.id == _typeId) ? _typeId : null;
    final locations = <String>{
      for (final d in all)
        if (d.item.location.trim().isNotEmpty) d.item.location.trim(),
    }.toList()..sort();
    final channels = <String>{
      for (final d in all)
        if (d.item.channel.trim().isNotEmpty) d.item.channel.trim(),
    }.toList()..sort();
    final effectiveLocation =
        locations.contains(_location) ? _location : null;
    final effectiveChannel = channels.contains(_channel) ? _channel : null;
    final visible = all.where((d) {
      if (effectiveType != null && d.item.typeId != effectiveType) return false;
      if (effectiveLocation != null && d.item.location.trim() != effectiveLocation) {
        return false;
      }
      if (effectiveChannel != null && d.item.channel.trim() != effectiveChannel) {
        return false;
      }
      return true;
    }).toList();

    final totalCost = visible.fold<int>(0, (s, d) => s + d.item.totalCost);
    final countItems = visible.where((d) => !d.usesDays).toList();
    final dayItems = visible.where((d) => d.usesDays).toList();
    final totalUses = countItems.fold<int>(
      0,
      (s, d) => s + (d.item.usedCount > 0 ? d.item.usedCount : 1),
    );
    final totalDays = dayItems.fold<int>(0, (s, d) => s + d.effectiveDays);
    final perUse = countItems.isEmpty || totalUses == 0 ? 0 : totalCost ~/ totalUses;
    final perDay = dayItems.isEmpty || totalDays == 0 ? 0 : totalCost ~/ totalDays;

    return Scaffold(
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
                          '物品管理',
                          style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800, color: c.text),
                        ),
                      ),
                    ),
                    GestureDetector(
                      key: const ValueKey('items-manage-types'),
                      behavior: HitTestBehavior.opaque,
                      onTap: _manageTypes,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
                        child: Text(
                          '类型管理',
                          style: TextStyle(fontSize: 11, fontWeight: FontWeight.w800, color: c.pInk),
                        ),
                      ),
                    ),
                    const SizedBox(width: 4),
                    if (!itemsAsync.hasError)
                      GestureDetector(
                        key: const ValueKey('items-add'),
                        behavior: HitTestBehavior.opaque,
                        onTap: () => context.push(AppRoutes.itemNew),
                        child: Container(
                          width: 30,
                          height: 30,
                          decoration: BoxDecoration(
                            color: c.primary,
                            shape: BoxShape.circle,
                          ),
                          child: Icon(Icons.add_rounded, size: 18, color: c.onPrimary),
                        ),
                      ),
                  ],
                ),
              ),
            ),
            SizedBox(
              height: 38,
              child: ListView(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(horizontal: 14),
                children: [
                  _typeTab(c, null, '全部'),
                  for (final t in types) _typeTab(c, t.id, t.name),
                ],
              ),
            ),
            Expanded(
              child: itemsAsync.hasError
                  ? LoadFailure(
                      message: '物品列表加载失败',
                      onRetry: () => ref.invalidate(itemsProvider),
                    )
                  : itemsAsync.isLoading && all.isEmpty
                  ? Center(child: CircularProgressIndicator(strokeWidth: 2.5, color: c.primary))
                  : RefreshIndicator(
                      color: c.primary,
                      onRefresh: () async => seedDefaultItemTypes(ref.read(appDatabaseProvider)),
                      child: ListView(
                        padding: const EdgeInsets.fromLTRB(16, 4, 16, 26),
                        children: [
                          _summaryCard(c, visible.length, totalCost, countItems.isNotEmpty, perUse, dayItems.isNotEmpty, perDay),
                          const SizedBox(height: 8),
                          Wrap(
                            spacing: 6,
                            runSpacing: 6,
                            children: [
                              _filterChip(
                                c,
                                key: const ValueKey('item-filter-location'),
                                label: effectiveLocation ?? '存储位置～',
                                active: effectiveLocation != null,
                                onTap: () async {
                                  final picked = await _pickFilter('按存储位置筛选', locations, effectiveLocation);
                                  if (picked != null && mounted) {
                                    setState(() => _location = picked.isEmpty ? null : picked);
                                  }
                                },
                              ),
                              _filterChip(
                                c,
                                key: const ValueKey('item-filter-channel'),
                                label: effectiveChannel ?? '购入渠道～',
                                active: effectiveChannel != null,
                                onTap: () async {
                                  final picked = await _pickFilter('按购入渠道筛选', channels, effectiveChannel);
                                  if (picked != null && mounted) {
                                    setState(() => _channel = picked.isEmpty ? null : picked);
                                  }
                                },
                              ),
                              _filterChip(
                                c,
                                key: const ValueKey('item-filter-category'),
                                label: effectiveType == null
                                    ? '物品分类～'
                                    : (types.where((t) => t.id == effectiveType).firstOrNull?.name ?? '物品分类～'),
                                active: effectiveType != null,
                                onTap: () async {
                                  final picked = await _pickFilter(
                                    '按物品分类筛选',
                                    [for (final t in types) t.name],
                                    effectiveType == null
                                        ? null
                                        : types.where((t) => t.id == effectiveType).firstOrNull?.name,
                                  );
                                  if (picked != null && mounted) {
                                    setState(() {
                                      if (picked.isEmpty) {
                                        _typeId = null;
                                      } else {
                                        _typeId = types.where((t) => t.name == picked).firstOrNull?.id;
                                      }
                                    });
                                  }
                                },
                              ),
                            ],
                          ),
                          const SizedBox(height: 10),
                          if (visible.isEmpty)
                            Container(
                              padding: const EdgeInsets.symmetric(vertical: 34, horizontal: 16),
                              decoration: BoxDecoration(
                                color: c.surface,
                                borderRadius: BorderRadius.circular(16),
                                border: Border.all(color: c.border),
                              ),
                              child: Column(
                                children: [
                                  Icon(Icons.inventory_2_outlined, size: 34, color: c.text2),
                                  const SizedBox(height: 8),
                                  Text(
                                    all.isEmpty
                                        ? '还没有物品，点右上角「＋」添加\n纸尿裤、衣服、奶瓶…都可以记进来'
                                        : '当前筛选下没有物品',
                                    textAlign: TextAlign.center,
                                    style: TextStyle(
                                      fontSize: 11,
                                      fontWeight: FontWeight.w600,
                                      color: c.text2,
                                      height: 1.55,
                                    ),
                                  ),
                                ],
                              ),
                            )
                          else
                            for (final d in visible) _itemCard(c, d),
                        ],
                      ),
                    ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _typeTab(AppColors c, int? id, String label) {
    final on = _typeId == id;
    return Padding(
      padding: const EdgeInsets.only(right: 8),
      child: GestureDetector(
        key: ValueKey('item-type-tab-${id ?? 'all'}'),
        behavior: HitTestBehavior.opaque,
        onTap: () => setState(() => _typeId = id),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 14),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: on ? c.primary : c.surface,
            borderRadius: BorderRadius.circular(999),
            border: Border.all(color: on ? c.primary : c.border),
          ),
          child: Text(
            label,
            style: TextStyle(
              fontSize: 11.5,
              fontWeight: FontWeight.w800,
              color: on ? c.onPrimary : c.text2,
            ),
          ),
        ),
      ),
    );
  }

  Widget _summaryCard(
    AppColors c,
    int count,
    int totalCost,
    bool showUse,
    int perUse,
    bool showDay,
    int perDay,
  ) {
    return Container(
      key: const ValueKey('items-summary'),
      padding: const EdgeInsets.fromLTRB(16, 13, 16, 13),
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
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '总花费 · $count 件物品',
                  style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w700, color: c.text2),
                ),
                const SizedBox(height: 3),
                FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerLeft,
                  child: Text(
                    formatCents(totalCost, withSymbol: true),
                    key: const ValueKey('items-total-cost'),
                    style: TextStyle(fontSize: 24, fontWeight: FontWeight.w900, color: c.text, height: 1.15),
                  ),
                ),
              ],
            ),
          ),
          Column(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              if (showDay)
                Text(
                  '日均成本 ${formatCents(perDay, withSymbol: true)}',
                  key: const ValueKey('items-per-day'),
                  style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w800, color: c.pInk),
                ),
              if (showDay && showUse) const SizedBox(height: 3),
              if (showUse)
                Text(
                  '次均成本 ${formatCents(perUse, withSymbol: true)}',
                  key: const ValueKey('items-per-use'),
                  style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w800, color: c.pInk),
                ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _filterChip(
    AppColors c, {
    required Key key,
    required String label,
    required bool active,
    required VoidCallback onTap,
  }) {
    return GestureDetector(
      key: key,
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: active ? c.pTint : c.surface,
          borderRadius: BorderRadius.circular(999),
          border: Border.all(color: active ? c.pLine : c.border),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              label,
              style: TextStyle(
                fontSize: 10.5,
                fontWeight: FontWeight.w700,
                color: active ? c.pInk : c.text2,
              ),
            ),
            const SizedBox(width: 2),
            Icon(
              active ? Icons.close_rounded : Icons.keyboard_arrow_down_rounded,
              size: 13,
              color: active ? c.pInk : c.text2,
            ),
          ],
        ),
      ),
    );
  }

  Widget _itemCard(AppColors c, ItemDetail d) {
    final item = d.item;
    final slot = item.colorSlot % 4;
    final status = d.usesDays
        ? '已陪伴 ${d.companionDays} 天'
        : '已使用 ${item.usedCount} 次';
    final perCost = d.usesDays
        ? '${formatCents(d.perDayCents, withSymbol: true)}/天'
        : '${formatCents(d.perUseCents, withSymbol: true)}/次';
    final targetPct = (d.targetProgress * 100).round();
    final days = d.daysToExpiry;
    return GestureDetector(
      key: ValueKey('item-card-${item.id}'),
      behavior: HitTestBehavior.opaque,
      onTap: () => context.push(AppRoutes.itemDetailPath(item.id)),
      child: Container(
        margin: const EdgeInsets.only(bottom: 10),
        padding: const EdgeInsets.fromLTRB(12, 11, 12, 10),
        decoration: BoxDecoration(
          color: c.surface,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: c.border),
          boxShadow: c.shadow1,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Container(
                  width: 40,
                  height: 40,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: c.memberBg(slot).withValues(alpha: 0.16),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Icon(Icons.inventory_2_outlined, size: 20, color: c.pInk),
                ),
                const SizedBox(width: 9),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        item.name,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w800,
                          color: c.text,
                          height: 1.3,
                        ),
                      ),
                      if (item.brand.trim().isNotEmpty || item.spec.trim().isNotEmpty) ...[
                        const SizedBox(height: 2),
                        Text(
                          [if (item.brand.trim().isNotEmpty) item.brand.trim(), if (item.spec.trim().isNotEmpty) item.spec.trim()].join(' · '),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 10, fontWeight: FontWeight.w600, color: c.text2, height: 1.35),
                        ),
                      ],
                      const SizedBox(height: 4),
                      Text(
                        '$status · ${item.quantity}${item.unit}',
                        key: ValueKey('item-status-${item.id}'),
                        style: TextStyle(fontSize: 10, fontWeight: FontWeight.w700, color: c.text2),
                      ),
                      if (days != null) ...[
                        const SizedBox(height: 3),
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
                          decoration: BoxDecoration(
                            color: days < 0 ? c.dangerTint : (days <= 30 ? c.warningTint : c.successTint),
                            borderRadius: BorderRadius.circular(999),
                          ),
                          child: Text(
                            days >= 0 ? '剩 $days 天' : '过期 ${-days} 天',
                            style: TextStyle(
                              fontSize: 9,
                              fontWeight: FontWeight.w800,
                              color: days < 0 ? c.dangerInk : (days <= 30 ? c.warningInk : c.successInk),
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                const SizedBox(width: 6),
                Column(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    Text(
                      formatCents(item.totalCost, withSymbol: true),
                      style: TextStyle(fontSize: 14, fontWeight: FontWeight.w800, color: c.text, height: 1.2),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      perCost,
                      key: ValueKey('item-percost-${item.id}'),
                      style: TextStyle(fontSize: 10, fontWeight: FontWeight.w700, color: c.pInk),
                    ),
                  ],
                ),
              ],
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                Text(
                  '目标${d.usesDays ? '日均' : '次均'}',
                  style: TextStyle(fontSize: 9, fontWeight: FontWeight.w700, color: c.text2),
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(999),
                    child: SizedBox(
                      height: 5,
                      child: Stack(
                        children: [
                          Container(color: c.surface2),
                          FractionallySizedBox(
                            widthFactor: d.targetProgress <= 0 ? 0 : d.targetProgress,
                            child: Container(color: d.targetProgress >= 1 ? c.success : c.primary),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                Text(
                  '$targetPct%',
                  style: TextStyle(fontSize: 9.5, fontWeight: FontWeight.w800, color: c.text2),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _TypeManageSheet extends ConsumerStatefulWidget {
  const _TypeManageSheet();

  @override
  ConsumerState<_TypeManageSheet> createState() => _TypeManageSheetState();
}

class _TypeManageSheetState extends ConsumerState<_TypeManageSheet> {
  String _err(Object e) {
    var s = e.toString();
    for (final prefix in ['Bad state: ', 'Invalid argument(s): ', 'Exception: ']) {
      if (s.startsWith(prefix)) {
        s = s.substring(prefix.length);
        break;
      }
    }
    return s;
  }

  Future<void> _rename(ItemType type) async {
    final ctrl = TextEditingController(text: type.name);
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) {
        final c = ctx.colors;
        return AlertDialog(
          backgroundColor: c.surface,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
          title: Text('重命名类型', style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: c.text)),
          content: TextField(
            key: const ValueKey('item-type-name-field'),
            controller: ctrl,
            autofocus: true,
            maxLength: 12,
            decoration: const InputDecoration(counterText: ''),
            onSubmitted: (v) => Navigator.of(ctx).pop(v.trim()),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.of(ctx).pop(), child: const Text('取消')),
            TextButton(
              key: const ValueKey('item-type-name-save'),
              onPressed: () => Navigator.of(ctx).pop(ctrl.text.trim()),
              child: const Text('保存'),
            ),
          ],
        );
      },
    );
    if (name == null || name.isEmpty || !mounted) return;
    try {
      await ref.read(itemRepositoryProvider).renameType(type.id, name);
    } catch (e) {
      if (mounted) showAppSnack(context, '重命名失败：${_err(e)}');
    }
  }

  Future<void> _add() async {
    final ctrl = TextEditingController();
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) {
        final c = ctx.colors;
        return AlertDialog(
          backgroundColor: c.surface,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
          title: Text('新增类型', style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: c.text)),
          content: TextField(
            key: const ValueKey('item-type-new-field'),
            controller: ctrl,
            autofocus: true,
            maxLength: 12,
            decoration: const InputDecoration(hintText: '例如：玩具', counterText: ''),
            onSubmitted: (v) => Navigator.of(ctx).pop(v.trim()),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.of(ctx).pop(), child: const Text('取消')),
            TextButton(
              key: const ValueKey('item-type-new-save'),
              onPressed: () => Navigator.of(ctx).pop(ctrl.text.trim()),
              child: const Text('添加'),
            ),
          ],
        );
      },
    );
    if (name == null || name.isEmpty || !mounted) return;
    try {
      final ledger = await ref.read(ledgerRepositoryProvider).getDefaultLedger();
      await ref.read(itemRepositoryProvider).createType(ledgerId: ledger.id, name: name);
    } catch (e) {
      if (mounted) showAppSnack(context, '新增类型失败：${_err(e)}');
    }
  }

  Future<void> _delete(ItemType type) async {
    final c = context.colors;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: c.surface,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: Text('删除类型「${type.name}」？', style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: c.text)),
        content: Text('这个类型下的物品会变成「未分类」，物品本身不会删除。', style: TextStyle(fontSize: 12, color: c.text2, height: 1.5)),
        actions: [
          TextButton(onPressed: () => Navigator.of(ctx).pop(false), child: Text('取消', style: TextStyle(color: c.text2))),
          TextButton(
            key: const ValueKey('item-type-delete-confirm'),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text('删除', style: TextStyle(color: c.dangerInk, fontWeight: FontWeight.w800)),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    try {
      await ref.read(itemRepositoryProvider).deleteType(type.id);
    } catch (e) {
      if (mounted) showAppSnack(context, '删除失败：${_err(e)}');
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final types = ref.watch(itemTypesProvider).value ?? const <ItemType>[];
    return ConstrainedBox(
      constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.7),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Text('类型管理', style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: c.text)),
              ),
              TextButton(
                key: const ValueKey('item-types-done'),
                onPressed: () => Navigator.of(context).pop(),
                child: Text('完成', style: TextStyle(color: c.pInk, fontWeight: FontWeight.w800)),
              ),
            ],
          ),
          Padding(
            padding: const EdgeInsets.only(left: 4, bottom: 4),
            child: Text(
              '按住 ≡ 上下拖动排序',
              style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w600, color: c.text2),
            ),
          ),
          Flexible(
            child: ReorderableListView.builder(
              shrinkWrap: true,
              buildDefaultDragHandles: false,
              itemCount: types.length,
              onReorderStart: (_) => HapticFeedback.selectionClick(),
              onReorderItem: (oldIndex, newIndex) {
                HapticFeedback.selectionClick();
                final ids = types.map((e) => e.id).toList();
                final moved = ids.removeAt(oldIndex);
                ids.insert(newIndex.clamp(0, ids.length), moved);
                ref.read(itemRepositoryProvider).reorderTypes(ids);
              },
              proxyDecorator: (child, index, animation) =>
                  animatedReorderProxy(context, child, index, animation, radius: 12),
              footer: Padding(
                padding: const EdgeInsets.only(top: 4, bottom: 8),
                child: OutlinedButton.icon(
                  key: const ValueKey('item-type-add'),
                  onPressed: _add,
                  icon: const Icon(Icons.add_rounded),
                  label: const Text('新增类型'),
                ),
              ),
              itemBuilder: (_, i) {
                final t = types[i];
                return Container(
                  key: ValueKey('item-type-row-${t.id}'),
                  margin: const EdgeInsets.symmetric(vertical: 3),
                  padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                  decoration: BoxDecoration(
                    color: c.surface2,
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Row(
                    children: [
                      Text(
                        '${i + 1}',
                        style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: c.text2),
                      ),
                      const SizedBox(width: 6),
                      ReorderableDragStartListener(
                        index: i,
                        child: Padding(
                          key: ValueKey('item-type-handle-${t.id}'),
                          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 8),
                          child: Icon(Icons.drag_handle_rounded, size: 19, color: c.text2),
                        ),
                      ),
                      const SizedBox(width: 4),
                      Expanded(
                        child: Text(
                          t.name,
                          style: TextStyle(fontSize: 13, fontWeight: FontWeight.w800, color: c.text),
                        ),
                      ),
                      TextButton(
                        key: ValueKey('item-type-rename-${t.id}'),
                        onPressed: () => _rename(t),
                        child: Text('重命名', style: TextStyle(fontSize: 11, color: c.pInk)),
                      ),
                      IconButton(
                        key: ValueKey('item-type-delete-${t.id}'),
                        visualDensity: VisualDensity.compact,
                        onPressed: () => _delete(t),
                        icon: Icon(Icons.delete_outline_rounded, size: 16, color: c.dangerInk),
                      ),
                    ],
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}
