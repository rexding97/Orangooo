import 'dart:io';

import 'package:drift/drift.dart' show Value;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../../ai/import/import_file_picker.dart';
import '../../core/icons/category_icon.dart';
import '../../core/icons/icon_catalog.dart';
import '../../core/icons/icon_pack.dart';
import '../../core/router/app_router.dart';
import '../../core/services/image_picker_service.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_tints.dart';
import '../../core/utils/money.dart';
import '../../core/widgets/candy_widgets.dart';
import '../../core/widgets/drag_effects.dart';
import '../../core/widgets/load_failure.dart';
import '../../data/database/app_database.dart';
import '../../data/database/tables.dart';
import '../../data/providers.dart';
import '../../data/repositories/budget_repository.dart';
import '../../data/repositories/category_repository.dart';
import 'category_grid_picker.dart';
import 'custom_icon_editor_page.dart';

/// 分类与图标设置。
///
/// - 每个一级分类一张卡片，二级分类在卡片里平铺；点二级分类弹出操作（换图标、重命名、隐藏、删除）。
/// - 所有修改先记在页面里，**点「完成」才保存**；有未保存的修改时返回会先问要不要保存。
/// - 删除有账单的分类时，先选一个分类把账单迁过去。
class CategoryManagementPage extends ConsumerStatefulWidget {
  const CategoryManagementPage({
    super.key,
    this.initialKind = CategoryKind.expense,
  });

  final CategoryKind initialKind;

  @override
  ConsumerState<CategoryManagementPage> createState() =>
      _CategoryManagementPageState();
}

/// 待执行的删除：[id] 这棵分类树删掉，账单迁到 [target]（没有账单时为 null）。
class _PendingDelete {
  _PendingDelete(this.id, this.target, this.treeIds);

  final int id;
  int? target;

  /// 删除时一起删掉的分类（自己加当时的二级分类），模拟预算用。
  final Set<int> treeIds;
}

/// 模拟一次删除：删哪棵树、迁到哪。
class _DeleteOp {
  const _DeleteOp(this.treeIds, this.target);

  final Set<int> treeIds;
  final int? target;
}

class _IconPick {
  const _IconPick(this.type, this.ref, this.colorSlot);

  final String type;
  final String ref;
  final int colorSlot;
}

class _CategoryManagementPageState
    extends ConsumerState<CategoryManagementPage> {
  late CategoryKind _kind = widget.initialKind;
  bool _loading = true;
  bool _loadFailed = false;
  bool _saving = false;
  bool _importing = false;
  bool _dirty = false;
  int _ledgerId = 0;
  int _tempId = -1;

  /// 页面打开时的分类（用来比对改了什么）。
  final Map<int, Category> _orig = <int, Category>{};

  /// 正在编辑的分类（不含已删除的）；新建的 id 为负数。
  final Map<int, Category> _cats = <int, Category>{};
  final List<_PendingDelete> _deletes = <_PendingDelete>[];

  /// 暂存的删除会迁进来的账单数（按目标分类）。
  final Map<int, int> _incoming = <int, int>{};
  final Set<int> _expanded = <int>{};

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _load();
    });
  }

  Future<void> _load() async {
    try {
      final ledger = await ref.read(ledgerRepositoryProvider).getDefaultLedger();
      final all = await ref
          .read(categoryRepositoryProvider)
          .getCategories(includeHidden: true);
      if (!mounted) return;
      setState(() {
        _ledgerId = ledger.id;
        for (final c in all) {
          _orig[c.id] = c;
          _cats[c.id] = c;
        }
        final firstTop = _siblings(_kind, null);
        if (firstTop.isNotEmpty) _expanded.add(firstTop.first.id);
        _loading = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _loadFailed = true;
      });
    }
  }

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

  // ---------------------------------------------------------------------------
  // 暂存的数据
  // ---------------------------------------------------------------------------

  List<Category> _siblings(CategoryKind kind, int? parentId) {
    final list = _cats.values
        .where((c) => c.kind == kind && c.parentId == parentId)
        .toList()
      ..sort((a, b) {
        final s = a.sort.compareTo(b.sort);
        if (s != 0) return s;
        // 同排序号时：已有的按 id，新建的（负 id）排后面、按创建先后。
        final ak = a.id < 0 ? (1 << 30) - a.id : a.id;
        final bk = b.id < 0 ? (1 << 30) - b.id : b.id;
        return ak.compareTo(bk);
      });
    return list;
  }

  List<Category> _children(int id) {
    final cat = _cats[id];
    if (cat == null) return const [];
    return _siblings(cat.kind, id);
  }

  Category _with(
    Category c, {
    String? name,
    String? iconType,
    String? iconRef,
    int? colorSlot,
    int? sort,
    bool? hidden,
  }) {
    return Category(
      id: c.id,
      uuid: c.uuid,
      createdAt: c.createdAt,
      updatedAt: c.updatedAt,
      deviceId: c.deviceId,
      rev: c.rev,
      deletedAt: c.deletedAt,
      ledgerId: c.ledgerId,
      parentId: c.parentId,
      kind: c.kind,
      name: name ?? c.name,
      iconType: iconType ?? c.iconType,
      iconRef: iconRef ?? c.iconRef,
      colorSlot: colorSlot ?? c.colorSlot,
      sort: sort ?? c.sort,
      hidden: hidden ?? c.hidden,
    );
  }

  void _put(Category c) {
    setState(() {
      _cats[c.id] = c;
      _dirty = true;
    });
  }

  String? _nameProblem(CategoryKind kind, int? parentId, String name, {int? excludeId}) {
    if (name.trim().isEmpty) return '分类名不能为空';
    final taken = _cats.values.any(
      (c) =>
          c.id != excludeId &&
          c.kind == kind &&
          c.parentId == parentId &&
          c.name.trim() == name.trim(),
    );
    return taken ? '同一级下已经有「${name.trim()}」了' : null;
  }

  String _pathOf(Category c) => categoryPathName(c, _cats.values);

  // ---------------------------------------------------------------------------
  // 操作（都只改页面里的数据，点「完成」才写库）
  // ---------------------------------------------------------------------------

  Future<String?> _promptName({
    required String title,
    String initial = '',
    String hint = '分类名称',
  }) {
    final controller = TextEditingController(text: initial);
    return showDialog<String>(
      context: context,
      builder: (ctx) {
        final c = ctx.colors;
        return AlertDialog(
          backgroundColor: c.surface,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
          title: Text(
            title,
            style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: c.text),
          ),
          content: TextField(
            key: const ValueKey('category-name-field'),
            controller: controller,
            autofocus: true,
            maxLength: 16,
            style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: c.text),
            decoration: InputDecoration(
              hintText: hint,
              hintStyle: TextStyle(fontSize: 13, color: c.text2),
              counterText: '',
              focusedBorder: UnderlineInputBorder(
                borderSide: BorderSide(color: c.primary, width: 2),
              ),
            ),
            onSubmitted: (v) => Navigator.of(ctx).pop(v.trim()),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: Text('取消', style: TextStyle(color: c.text2)),
            ),
            TextButton(
              key: const ValueKey('category-name-confirm'),
              onPressed: () => Navigator.of(ctx).pop(controller.text.trim()),
              child: Text('确定', style: TextStyle(color: c.pInk, fontWeight: FontWeight.w800)),
            ),
          ],
        );
      },
    );
  }

  Category _newCategory({
    required int id,
    int? parentId,
    required CategoryKind kind,
    required String name,
    required int sort,
  }) {
    final other = resolveBuiltinIcon('other');
    final now = DateTime.now();
    return Category(
      id: id,
      uuid: '',
      createdAt: now,
      updatedAt: now,
      deviceId: '',
      rev: 0,
      ledgerId: _ledgerId,
      parentId: parentId,
      kind: kind,
      name: name,
      iconType: 'builtin',
      iconRef: other.ref,
      colorSlot: other.colorSlot,
      sort: sort,
      hidden: false,
    );
  }

  Future<void> _addTop() async {
    final name = await _promptName(
      title: _kind == CategoryKind.income ? '新建收入大类' : '新建支出大类',
      hint: '例如：三餐四季',
    );
    if (!mounted || name == null || name.isEmpty) return;
    final problem = _nameProblem(_kind, null, name);
    if (problem != null) {
      showAppSnack(context, problem);
      return;
    }
    final tops = _siblings(_kind, null);
    final id = _tempId--;
    _put(_newCategory(
      id: id,
      kind: _kind,
      name: name,
      sort: tops.isEmpty ? 0 : tops.last.sort + 1,
    ));
    setState(() => _expanded.add(id));
    await _changeIcon(_cats[id]!);
  }

  Future<void> _addChild(Category top) async {
    final kids = _children(top.id);
    if (kids.length >= maxChildCategories) {
      showAppSnack(context, '每个大类最多 $maxChildCategories 个小类');
      return;
    }
    final name = await _promptName(title: '在「${top.name}」下新增小类', hint: '例如：早午晚餐');
    if (!mounted || name == null || name.isEmpty) return;
    final problem = _nameProblem(top.kind, top.id, name);
    if (problem != null) {
      showAppSnack(context, problem);
      return;
    }
    final id = _tempId--;
    _put(_newCategory(
      id: id,
      parentId: top.id,
      kind: top.kind,
      name: name,
      sort: kids.isEmpty ? 0 : kids.last.sort + 1,
    ));
    setState(() => _expanded.add(top.id));
    await _changeIcon(_cats[id]!);
  }

  Future<void> _rename(Category cat) async {
    final name = await _promptName(title: '重命名「${cat.name}」', initial: cat.name);
    if (!mounted || name == null || name.isEmpty || name == cat.name) return;
    final problem = _nameProblem(cat.kind, cat.parentId, name, excludeId: cat.id);
    if (problem != null) {
      showAppSnack(context, problem);
      return;
    }
    _put(_with(cat, name: name));
  }

  void _toggleHidden(Category cat) {
    _put(_with(cat, hidden: !cat.hidden));
  }

  Future<void> _changeIcon(Category cat) async {
    final pick = await showCandySheet<_IconPick>(
      context,
      builder: (ctx) => _IconPickerSheet(category: cat),
    );
    if (!mounted || pick == null) return;
    final cur = _cats[cat.id];
    if (cur == null) return;
    _put(_with(cur, iconType: pick.type, iconRef: pick.ref, colorSlot: pick.colorSlot));
  }

  /// 选一个压缩包，图片名和当前页签里的分类同名就换上；没有的先问要不要新建。
  /// 和别的修改一样，点「完成」才保存。
  Future<void> _importIcons() async {
    if (_importing) return;
    setState(() => _importing = true);
    String? path;
    try {
      final picked = await ref.read(importFilePickerProvider).pick();
      if (picked == null || !mounted) return;
      path = picked.path;
      final kind = _kind;
      final pack = await openIconPack(path);
      if (!mounted) return;
      bool has(String name) => _cats.values.any((c) => c.kind == kind && c.name.trim() == name);
      final missing = [for (final name in pack.keys) if (!has(name)) name];
      var create = false;
      if (missing.isNotEmpty) {
        final choice = await _askMissing(missing, matched: pack.length - missing.length);
        if (choice == null || !mounted) return;
        create = choice;
      }
      final store = ref.read(mediaStoreProvider);
      final refs = <String, String>{};
      var broken = 0;
      for (final e in pack.entries) {
        if (!create && missing.contains(e.key)) continue;
        try {
          refs[e.key] = await store.saveIconPng(await iconPackPng(e.value));
        } catch (_) {
          broken++;
        }
      }
      if (!mounted) return;
      var changed = 0, added = 0;
      setState(() {
        for (final MapEntry(key: name, value: icon) in refs.entries) {
          final same = [for (final c in _cats.values) if (c.kind == kind && c.name.trim() == name) c];
          for (final c in same) {
            _cats[c.id] = _with(c, iconType: 'custom', iconRef: icon);
            changed++;
          }
          if (same.isEmpty) {
            final tops = _siblings(kind, null);
            final id = _tempId--;
            _cats[id] = _with(
              _newCategory(id: id, kind: kind, name: name, sort: tops.isEmpty ? 0 : tops.last.sort + 1),
              iconType: 'custom',
              iconRef: icon,
            );
            added++;
          }
        }
        if (changed + added > 0) _dirty = true;
      });
      showAppSnack(
        context,
        changed + added == 0
            ? '没有换图标'
            : [
                if (changed > 0) '换了 $changed 个图标',
                if (added > 0) '新建了 $added 个分类',
                if (broken > 0) '$broken 张图片读不了',
                '点「完成」保存',
              ].join('，'),
      );
    } on IconPackException catch (e) {
      if (mounted) showAppSnack(context, e.message);
    } catch (e) {
      if (mounted) showAppSnack(context, '导入失败：${_err(e)}');
    } finally {
      if (path != null) File(path).delete().ignore();
      if (mounted) setState(() => _importing = false);
    }
  }

  /// 图标包里有、账本里没有的分类：true 新建，false 只换同名的，null 取消。
  Future<bool?> _askMissing(List<String> names, {required int matched}) => showDialog<bool>(
    context: context,
    builder: (ctx) {
      final c = ctx.colors;
      return AlertDialog(
        backgroundColor: c.surface,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: Text(
          '有 ${names.length} 个分类你还没有',
          style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: c.text),
        ),
        content: SingleChildScrollView(
          child: Text(
            '${names.join('、')}\n\n${matched > 0 ? '另外 $matched 个和现有分类同名，会直接换上。' : ''}'
            '新建的会放在${_kind == CategoryKind.income ? '收入' : '支出'}大类的最后面。',
            style: TextStyle(fontSize: 13, height: 1.6, color: c.text2),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: Text('取消', style: TextStyle(color: c.text2)),
          ),
          if (matched > 0)
            TextButton(
              key: const ValueKey('icon-pack-matched'),
              onPressed: () => Navigator.of(ctx).pop(false),
              child: Text('只换同名的', style: TextStyle(color: c.pInk)),
            ),
          TextButton(
            key: const ValueKey('icon-pack-create'),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text('一起新建', style: TextStyle(color: c.pInk, fontWeight: FontWeight.w800)),
          ),
        ],
      );
    },
  );

  Future<void> _reorderChildren(Category top) async {
    final kids = _children(top.id);
    if (kids.length < 2) {
      showAppSnack(context, '小类不到两个，不用排序');
      return;
    }
    final order = await showCandySheet<List<int>>(
      context,
      builder: (ctx) => _ChildOrderSheet(title: '调整「${top.name}」的小类顺序', items: kids),
    );
    if (!mounted || order == null) return;
    setState(() {
      for (var i = 0; i < order.length; i++) {
        final c = _cats[order[i]];
        if (c != null) _cats[c.id] = _with(c, sort: i);
      }
      _dirty = true;
    });
  }

  void _reorderTops(int oldIndex, int newIndex) {
    final tops = _siblings(_kind, null);
    if (oldIndex == newIndex) return;
    final moved = tops.removeAt(oldIndex);
    tops.insert(newIndex, moved);
    setState(() {
      for (var i = 0; i < tops.length; i++) {
        _cats[tops[i].id] = _with(tops[i], sort: i);
      }
      _dirty = true;
    });
  }

  Future<int> _billCount(int id) async {
    var n = _incoming[id] ?? 0;
    if (id > 0) {
      n += await ref.read(categoryRepositoryProvider).countBillsUsingCategory(id);
    }
    return n;
  }

  /// 模拟一次删除对预算的影响：判断规则走仓储的 [planBudgetMove]，只用于确认提示，不改库。
  ({List<Budget> left, List<Budget> disabled}) _applyBudgetDelete(
    List<Budget> budgets,
    _DeleteOp op,
  ) {
    final from = budgets.where((b) => op.treeIds.contains(b.categoryId)).toList();
    if (from.isEmpty) return (left: budgets, disabled: const <Budget>[]);
    final targetId = op.target;
    final targetCat = targetId == null ? null : (_cats[targetId] ?? _orig[targetId]);
    final targetBudgets = targetId == null || targetCat == null
        ? const <Budget>[]
        : budgets.where((b) => b.categoryId == targetId).toList();
    final plan = planBudgetMove(
      fromBudgets: from,
      targetBudgets: targetBudgets,
      target: targetCat,
    );
    final movedIds = {for (final b in plan.moved) b.id};
    final disabledIds = {for (final b in plan.disabled) b.id};
    return (
      left: [
        for (final b in budgets)
          if (!disabledIds.contains(b.id))
            movedIds.contains(b.id)
                ? b.copyWith(categoryId: Value(targetId))
                : b,
      ],
      disabled: plan.disabled,
    );
  }

  ({List<Budget> left, List<Budget> disabled}) _runBudgetDeletes(
    List<Budget> budgets,
    List<_DeleteOp> ops,
  ) {
    var left = budgets;
    final disabled = <Budget>[];
    for (final op in ops) {
      final r = _applyBudgetDelete(left, op);
      left = r.left;
      disabled.addAll(r.disabled);
    }
    return (left: left, disabled: disabled);
  }

  /// 「完成」时先删有已有目标的，再删目标还没保存的新分类。
  List<_DeleteOp> _saveOrder(List<_DeleteOp> ops) => [
        ...ops.where((o) => o.target == null || o.target! > 0),
        ...ops.where((o) => o.target != null && o.target! < 0),
      ];

  Future<void> _delete(Category cat) async {
    final kids = _children(cat.id);
    final tree = <int>{cat.id, for (final k in kids) k.id};
    var bills = 0;
    try {
      for (final id in tree) {
        bills += await _billCount(id);
      }
    } catch (e) {
      if (mounted) showAppSnack(context, '读取账单数量失败：${_err(e)}');
      return;
    }
    if (!mounted) return;
    List<Budget> activeBudgets;
    try {
      activeBudgets = (await ref.read(budgetRepositoryProvider).getBudgets())
          .where((b) => b.ledgerId == _ledgerId)
          .toList()
        ..sort((a, b) => a.id.compareTo(b.id));
    } catch (e) {
      if (mounted) showAppSnack(context, '读取预算失败：${_err(e)}');
      return;
    }
    if (!mounted) return;
    final ownerById = {for (final b in activeBudgets) b.id: b.categoryId};

    // 这次删除会让哪些预算停用：按保存顺序模拟，扣掉之前待删项已经会停用的。
    List<Budget> newlyDisabled(int? target) {
      final before = _runBudgetDeletes(
        activeBudgets,
        _saveOrder([for (final d in _deletes) _DeleteOp(d.treeIds, d.target)]),
      ).disabled.map((b) => b.id).toSet();
      final after = _runBudgetDeletes(
        activeBudgets,
        _saveOrder([
          for (final d in _deletes)
            _DeleteOp(
              d.treeIds,
              d.target != null && tree.contains(d.target) ? target : d.target,
            ),
          if (cat.id > 0) _DeleteOp(tree, target),
        ]),
      ).disabled;
      return [
        for (final b in after)
          if (!before.contains(b.id)) b,
      ];
    }

    String budgetStopLine(Budget b) {
      final ownerId = ownerById[b.id] ?? b.categoryId;
      final owner = ownerId == null ? null : (_orig[ownerId] ?? _cats[ownerId]);
      final name = owner == null
          ? '已删除分类'
          : categoryPathName(owner, [..._cats.values, ..._orig.values]);
      final period = b.period == BudgetPeriod.yearly.name ? '每年' : '每月';
      return '「$name」$period ${formatCents(b.amount, withSymbol: true)} 的预算将停用。';
    }

    final what = kids.isEmpty ? '「${cat.name}」' : '「${cat.name}」和它下面的 ${kids.length} 个小类';
    int? target;
    if (bills > 0) {
      final ordered = <Category>[];
      for (final t in _siblings(cat.kind, null)) {
        if (tree.contains(t.id)) continue;
        ordered.add(t);
        ordered.addAll(_children(t.id));
      }
      if (ordered.isEmpty) {
        showAppSnack(context, '没有其他分类可以迁移账单，请先新建一个分类');
        return;
      }
      final picked = await showCategoryPickSheet(
        context,
        title: '删除$what',
        subtitle: '这里面有 $bills 笔账单，选一个分类把它们迁过去（点「完成」后才生效）',
        categories: ordered,
        kind: cat.kind,
        excludeIds: tree,
        confirmLabel: '迁移并删除',
        keyPrefix: 'migrate',
      );
      if (!mounted || picked == null) return;
      target = picked.id;
      final disabled = newlyDisabled(target);
      if (disabled.isNotEmpty) {
        final targetPath = _pathOf(_cats[target]!);
        final stopText = disabled.map(budgetStopLine).join('\n');
        final ok = await showDialog<bool>(
          context: context,
          builder: (ctx) {
            final c = ctx.colors;
            return AlertDialog(
              backgroundColor: c.surface,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
              title: Text('确认删除$what？',
                  style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: c.text)),
              content: Text(
                '$bills 笔账单会迁到「$targetPath」。\n$stopText\n目标分类的预算不变。',
                style: TextStyle(fontSize: 13, color: c.text2),
              ),
              actions: [
                TextButton(
                  key: const ValueKey('category-delete-budget-cancel'),
                  onPressed: () => Navigator.of(ctx).pop(false),
                  child: Text('取消', style: TextStyle(color: c.text2)),
                ),
                TextButton(
                  key: const ValueKey('category-delete-budget-confirm'),
                  onPressed: () => Navigator.of(ctx).pop(true),
                  child: Text('迁移并删除',
                      style: TextStyle(color: c.dangerInk, fontWeight: FontWeight.w800)),
                ),
              ],
            );
          },
        );
        if (ok != true || !mounted) return;
      }
    } else {
      final disabled = newlyDisabled(null);
      final stopText = disabled.map(budgetStopLine).join('\n');
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) {
          final c = ctx.colors;
          return AlertDialog(
            backgroundColor: c.surface,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
            title: Text('删除$what？',
                style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: c.text)),
            content: Text(
              '这里面没有账单。点「完成」后才会真正删除。'
              '${stopText.isEmpty ? '' : '\n$stopText'}',
              style: TextStyle(fontSize: 13, color: c.text2),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(false),
                child: Text('取消', style: TextStyle(color: c.text2)),
              ),
              TextButton(
                key: const ValueKey('category-delete-confirm'),
                onPressed: () => Navigator.of(ctx).pop(true),
                child: Text('删除', style: TextStyle(color: c.dangerInk, fontWeight: FontWeight.w800)),
              ),
            ],
          );
        },
      );
      if (ok != true || !mounted) return;
    }
    final targetPath = target == null ? '' : _pathOf(_cats[target]!);
    setState(() {
      // 之前迁到这棵树里的账单，改迁到新目标。
      for (final d in _deletes) {
        if (d.target != null && tree.contains(d.target)) d.target = target;
      }
      if (target != null) _incoming[target] = (_incoming[target] ?? 0) + bills;
      for (final id in tree) {
        _cats.remove(id);
        _incoming.remove(id);
      }
      if (cat.id > 0) {
        _deletes.add(_PendingDelete(cat.id, target, tree));
      } else {
        // 新建的大类被删：下面已有的小类不存在（新建大类只能有新建小类），不需要写库。
      }
      _dirty = true;
    });
    if (mounted) {
      showAppSnack(
        context,
        target == null
            ? '已删除$what，点「完成」保存'
            : '已删除$what，$bills 笔账单会迁到「$targetPath」，点「完成」保存',
      );
    }
  }

  Future<void> _openActions(Category cat) async {
    final isTop = cat.parentId == null;
    final kids = isTop ? _children(cat.id) : const <Category>[];
    final action = await showCandySheet<String>(
      context,
      builder: (ctx) {
        final c = ctx.colors;
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(4, 0, 4, 8),
              child: Row(
                children: [
                  CategoryIcon(iconRef: cat.iconRef, iconType: cat.iconType, size: 40),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(cat.name,
                            style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: c.text)),
                        const SizedBox(height: 2),
                        Text(
                          '${_pathOf(cat)} · ${cat.kind == CategoryKind.income ? '收入' : '支出'}${cat.hidden ? ' · 已隐藏' : ''}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: c.text2),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            _ActionRow(
              key: const ValueKey('cat-action-icon'),
              icon: Icons.image_outlined,
              label: '更换图标',
              onTap: () => Navigator.of(ctx).pop('icon'),
            ),
            _ActionRow(
              key: const ValueKey('cat-action-rename'),
              icon: Icons.edit_outlined,
              label: '重命名',
              onTap: () => Navigator.of(ctx).pop('rename'),
            ),
            _ActionRow(
              key: const ValueKey('cat-action-hide'),
              icon: cat.hidden ? Icons.visibility_outlined : Icons.visibility_off_outlined,
              label: cat.hidden ? '显示分类' : '隐藏分类',
              subtitle: cat.hidden ? '重新出现在记一笔的分类里' : '隐藏后记一笔时不再显示',
              onTap: () => Navigator.of(ctx).pop('hide'),
            ),
            if (isTop) ...[
              _ActionRow(
                key: const ValueKey('cat-action-add-child'),
                icon: Icons.add_rounded,
                label: '新增小类',
                subtitle: '已有 ${kids.length}/$maxChildCategories 个',
                onTap: kids.length >= maxChildCategories ? null : () => Navigator.of(ctx).pop('add'),
              ),
              _ActionRow(
                key: const ValueKey('cat-action-order'),
                icon: Icons.swap_vert_rounded,
                label: '调整小类顺序',
                onTap: kids.length < 2 ? null : () => Navigator.of(ctx).pop('order'),
              ),
            ],
            _ActionRow(
              key: const ValueKey('cat-action-delete'),
              icon: Icons.delete_outline_rounded,
              label: isTop && kids.isNotEmpty ? '删除大类（连同小类）' : '删除分类',
              subtitle: '有账单时先选择迁移到哪个分类',
              danger: true,
              onTap: () => Navigator.of(ctx).pop('delete'),
            ),
            const SizedBox(height: 4),
            _ActionRow(
              icon: Icons.close_rounded,
              label: '取消',
              onTap: () => Navigator.of(ctx).pop(),
            ),
          ],
        );
      },
    );
    if (!mounted || action == null) return;
    final cur = _cats[cat.id];
    if (cur == null) return;
    switch (action) {
      case 'icon':
        await _changeIcon(cur);
      case 'rename':
        await _rename(cur);
      case 'hide':
        _toggleHidden(cur);
      case 'add':
        await _addChild(cur);
      case 'order':
        await _reorderChildren(cur);
      case 'delete':
        await _delete(cur);
    }
  }

  // ---------------------------------------------------------------------------
  // 保存 / 退出
  // ---------------------------------------------------------------------------

  Future<bool> _save() async {
    if (_saving) return false;
    if (!_dirty) return true;
    setState(() => _saving = true);
    final db = ref.read(appDatabaseProvider);
    final repo = ref.read(categoryRepositoryProvider);
    final idMap = <int, int>{};
    int mapId(int id) => id < 0 ? idMap[id]! : id;
    try {
      await db.transaction(() async {
        // 1) 删除（迁移目标是已有分类的先做，腾出名字）。
        for (final d in _deletes.where((d) => d.target == null || d.target! > 0)) {
          await repo.deleteCategoryTree(categoryId: d.id, targetCategoryId: d.target);
        }
        // 2) 改名 / 换图标 / 隐藏。
        for (final c in _cats.values.where((c) => c.id > 0)) {
          final o = _orig[c.id];
          if (o == null) continue;
          final changed = o.name != c.name ||
              o.iconType != c.iconType ||
              o.iconRef != c.iconRef ||
              o.colorSlot != c.colorSlot ||
              o.hidden != c.hidden;
          if (!changed) continue;
          await repo.updateCategory(
            id: c.id,
            name: o.name != c.name ? c.name : null,
            iconType: c.iconType,
            iconRef: c.iconRef,
            colorSlot: c.colorSlot,
            hidden: o.hidden != c.hidden ? c.hidden : null,
          );
        }
        // 3) 新建：先大类再小类（按创建先后）。
        final created = _cats.values.where((c) => c.id < 0).toList()
          ..sort((a, b) => b.id.compareTo(a.id));
        for (final c in [
          ...created.where((c) => c.parentId == null),
          ...created.where((c) => c.parentId != null),
        ]) {
          idMap[c.id] = await repo.createCategory(
            ledgerId: _ledgerId,
            name: c.name,
            parentId: c.parentId == null ? null : mapId(c.parentId!),
            kind: c.kind,
            iconType: c.iconType,
            iconRef: c.iconRef,
            colorSlot: c.colorSlot,
          );
          if (c.hidden) {
            await repo.updateCategory(id: idMap[c.id]!, hidden: true);
          }
        }
        // 4) 迁到新建分类的删除。
        for (final d in _deletes.where((d) => d.target != null && d.target! < 0)) {
          await repo.deleteCategoryTree(categoryId: d.id, targetCategoryId: mapId(d.target!));
        }
        // 5) 排序。
        for (final kind in CategoryKind.values) {
          final tops = _siblings(kind, null);
          await repo.setSortOrder([for (final t in tops) mapId(t.id)]);
          for (final t in tops) {
            final kids = _siblings(kind, t.id);
            if (kids.isNotEmpty) {
              await repo.setSortOrder([for (final k in kids) mapId(k.id)]);
            }
          }
        }
      });
      if (!mounted) return true;
      setState(() {
        _saving = false;
        _dirty = false;
      });
      showAppSnack(context, '分类已保存');
      return true;
    } catch (e) {
      if (!mounted) return false;
      setState(() => _saving = false);
      showAppSnack(context, '保存失败：${_err(e)}');
      return false;
    }
  }

  void _leave() {
    if (context.canPop()) {
      context.pop();
    } else {
      context.go(AppRoutes.settings);
    }
  }

  Future<void> _done() async {
    if (await _save() && mounted) _leave();
  }

  Future<void> _back() async {
    if (!_dirty) {
      _leave();
      return;
    }
    final choice = await showDialog<String>(
      context: context,
      builder: (ctx) {
        final c = ctx.colors;
        return AlertDialog(
          backgroundColor: c.surface,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
          title: Text('保存刚才的修改？',
              style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: c.text)),
          content: Text('分类的修改还没保存，不保存的话退出后就没有了。',
              style: TextStyle(fontSize: 13, color: c.text2)),
          actions: [
            TextButton(
              key: const ValueKey('cat-unsaved-discard'),
              onPressed: () => Navigator.of(ctx).pop('discard'),
              child: Text('不保存', style: TextStyle(color: c.dangerInk)),
            ),
            TextButton(
              key: const ValueKey('cat-unsaved-keep'),
              onPressed: () => Navigator.of(ctx).pop('keep'),
              child: Text('继续编辑', style: TextStyle(color: c.text2)),
            ),
            TextButton(
              key: const ValueKey('cat-unsaved-save'),
              onPressed: () => Navigator.of(ctx).pop('save'),
              child: Text('保存', style: TextStyle(color: c.pInk, fontWeight: FontWeight.w800)),
            ),
          ],
        );
      },
    );
    if (!mounted) return;
    switch (choice) {
      case 'discard':
        setState(() => _dirty = false);
        _leave();
      case 'save':
        await _done();
    }
  }

  // ---------------------------------------------------------------------------
  // 界面
  // ---------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final tops = _siblings(_kind, null);
    return PopScope<Object?>(
      canPop: !_dirty,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _back();
      },
      child: Scaffold(
        backgroundColor: c.bg,
        body: SafeArea(
          bottom: false,
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 14),
                child: SizedBox(
                  height: 48,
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
                            '分类与图标',
                            style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800, color: c.text),
                          ),
                        ),
                      ),
                      CandyPillButton(
                        key: const ValueKey('category-done'),
                        label: _saving ? '保存中…' : '完成',
                        height: 32,
                        onTap: _loading || _loadFailed || _saving ? null : _done,
                      ),
                    ],
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 2, 16, 6),
                child: Container(
                  height: 36,
                  padding: const EdgeInsets.all(3),
                  decoration: BoxDecoration(
                    color: c.surface2,
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Row(
                    children: [
                      Expanded(child: _kindTab(c, CategoryKind.expense, '支出分类')),
                      Expanded(child: _kindTab(c, CategoryKind.income, '收入分类')),
                    ],
                  ),
                ),
              ),
              if (_dirty)
                Container(
                  key: const ValueKey('category-dirty-banner'),
                  width: double.infinity,
                  margin: const EdgeInsets.fromLTRB(16, 0, 16, 6),
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                  decoration: BoxDecoration(
                    color: c.c3Tint,
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Text(
                    '有还没保存的修改，点右上角「完成」保存',
                    style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: c.warningInk),
                  ),
                ),
              Expanded(
                child: _loadFailed
                    ? LoadFailure(
                        message: '分类加载失败',
                        onRetry: () {
                          if (_loading) return;
                          setState(() {
                            _loadFailed = false;
                            _loading = true;
                          });
                          _load();
                        },
                      )
                    : _loading
                    ? Center(
                        child: SizedBox(
                          width: 26,
                          height: 26,
                          child: CircularProgressIndicator(strokeWidth: 3, color: c.primary),
                        ),
                      )
                    : ReorderableListView.builder(
                        padding: const EdgeInsets.fromLTRB(12, 2, 12, 24),
                        buildDefaultDragHandles: false,
                        itemCount: tops.length,
                        onReorderItem: _reorderTops,
                        onReorderStart: (_) => HapticFeedback.selectionClick(),
                        proxyDecorator: (child, index, animation) =>
                            animatedReorderProxy(context, child, index, animation, radius: 18),
                        footer: Padding(
                          padding: const EdgeInsets.only(top: 6),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              OutlinedButton.icon(
                                key: const ValueKey('cat-add-top'),
                                onPressed: _addTop,
                                icon: const Icon(Icons.add_rounded),
                                label: Text(_kind == CategoryKind.income ? '新建收入大类' : '新建支出大类'),
                              ),
                              TextButton.icon(
                                key: const ValueKey('cat-import-icons'),
                                onPressed: _importing ? null : _importIcons,
                                icon: const Icon(Icons.folder_zip_outlined, size: 18),
                                label: Text(_importing ? '正在导入…' : '导入图标包'),
                              ),
                              Text(
                                '选一个 zip 压缩包，图片用分类名命名，如「工资.png」',
                                textAlign: TextAlign.center,
                                style: TextStyle(fontSize: 12, color: c.text2),
                              ),
                            ],
                          ),
                        ),
                        itemBuilder: (context, i) => _buildTopCard(c, tops[i], i),
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _kindTab(AppColors c, CategoryKind kind, String label) {
    final on = _kind == kind;
    return GestureDetector(
      key: ValueKey('kind-tab-${kind.name}'),
      behavior: HitTestBehavior.opaque,
      onTap: () {
        if (_kind == kind) return;
        setState(() {
          _kind = kind;
          final tops = _siblings(kind, null);
          if (tops.isNotEmpty && !tops.any((t) => _expanded.contains(t.id))) {
            _expanded.add(tops.first.id);
          }
        });
      },
      child: Container(
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: on ? c.surface : Colors.transparent,
          borderRadius: BorderRadius.circular(999),
          boxShadow: on ? c.shadow1 : null,
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 13,
            fontWeight: FontWeight.w800,
            color: on ? c.text : c.text2,
          ),
        ),
      ),
    );
  }

  Widget _buildTopCard(AppColors c, Category top, int index) {
    final open = _expanded.contains(top.id);
    final kids = _children(top.id);
    return Padding(
      key: ValueKey('cat-top-${top.id}'),
      padding: const EdgeInsets.only(bottom: 8),
      child: Container(
        decoration: BoxDecoration(
          color: c.surface,
          borderRadius: BorderRadius.circular(18),
          border: Border.all(color: c.border),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: InkWell(
                    key: ValueKey('cat-top-toggle-${top.id}'),
                    borderRadius: BorderRadius.circular(18),
                    onTap: () => setState(() {
                      if (!_expanded.remove(top.id)) _expanded.add(top.id);
                    }),
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(8, 8, 4, 8),
                      child: Row(
                        children: [
                          Icon(
                            open ? Icons.arrow_drop_down_rounded : Icons.arrow_right_rounded,
                            size: 26,
                            color: c.text,
                          ),
                          Opacity(
                            opacity: top.hidden ? 0.45 : 1,
                            child: CategoryIcon(iconRef: top.iconRef, iconType: top.iconType, size: 36),
                          ),
                          const SizedBox(width: 8),
                          Flexible(
                            child: Text(
                              top.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 15,
                                fontWeight: FontWeight.w800,
                                color: top.hidden ? c.text2 : c.text,
                              ),
                            ),
                          ),
                          if (top.hidden) ...[
                            const SizedBox(width: 6),
                            Text('已隐藏', style: TextStyle(fontSize: 11, color: c.text2)),
                          ],
                          const SizedBox(width: 6),
                          Text(
                            '${kids.length}',
                            style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: c.text2),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
                IconButton(
                  key: ValueKey('cat-top-more-${top.id}'),
                  tooltip: '「${top.name}」的操作',
                  onPressed: () => _openActions(top),
                  icon: Icon(Icons.more_horiz_rounded, color: c.text),
                ),
                ReorderableDragStartListener(
                  index: index,
                  child: Padding(
                    key: ValueKey('cat-top-drag-${top.id}'),
                    padding: const EdgeInsets.fromLTRB(2, 10, 12, 10),
                    child: Icon(Icons.drag_handle_rounded, color: c.text2),
                  ),
                ),
              ],
            ),
            if (open)
              Padding(
                padding: const EdgeInsets.fromLTRB(8, 0, 8, 8),
                child: LayoutBuilder(
                  builder: (context, constraints) {
                    final w = constraints.maxWidth / 5;
                    return Wrap(
                      runSpacing: 2,
                      children: [
                        for (final k in kids)
                          _ChildTile(
                            key: ValueKey('cat-child-${k.id}'),
                            width: w,
                            category: k,
                            onTap: () => _openActions(k),
                          ),
                        if (kids.length < maxChildCategories)
                          _AddTile(
                            key: ValueKey('cat-add-child-${top.id}'),
                            width: w,
                            onTap: () => _addChild(top),
                          ),
                      ],
                    );
                  },
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _ChildTile extends StatelessWidget {
  const _ChildTile({super.key, required this.width, required this.category, required this.onTap});

  final double width;
  final Category category;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return SizedBox(
      width: width,
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 6),
          child: Opacity(
            opacity: category.hidden ? 0.45 : 1,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                CategoryIcon(iconRef: category.iconRef, iconType: category.iconType, size: 38),
                const SizedBox(height: 4),
                Text(
                  category.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: c.text, height: 1.2),
                ),
                if (category.hidden)
                  Text('已隐藏', style: TextStyle(fontSize: 9.5, color: c.text2, height: 1.2)),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _AddTile extends StatelessWidget {
  const _AddTile({super.key, required this.width, required this.onTap});

  final double width;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return SizedBox(
      width: width,
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 6),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 38,
                height: 38,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  border: Border.all(color: c.pLine, width: 1.5),
                ),
                child: Icon(Icons.add_rounded, size: 22, color: c.pInk),
              ),
              const SizedBox(height: 4),
              Text('新增', style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: c.pInk, height: 1.2)),
            ],
          ),
        ),
      ),
    );
  }
}

/// 选图标：内置图标 / 我的上传（可上传新图标）。返回选中的图标。
class _IconPickerSheet extends ConsumerStatefulWidget {
  const _IconPickerSheet({required this.category});

  final Category category;

  @override
  ConsumerState<_IconPickerSheet> createState() => _IconPickerSheetState();
}

class _IconPickerSheetState extends ConsumerState<_IconPickerSheet> {
  late int _tab = widget.category.iconType == 'custom' ? 1 : 0;
  List<String> _custom = const [];

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  Future<void> _refresh() async {
    try {
      final list = await ref.read(mediaStoreProvider).listCustomIcons();
      if (mounted) setState(() => _custom = list);
    } catch (_) {
      // 读取失败时只显示内置图标。
    }
  }

  Future<void> _upload() async {
    try {
      final files = await ref.read(imagePickerServiceProvider).pickMultiple(limit: 1);
      if (!mounted || files.isEmpty) return;
      final result = await Navigator.of(context).push<CustomIconResult>(
        MaterialPageRoute(
          fullscreenDialog: true,
          builder: (_) => CustomIconEditorPage(imagePath: files.first.path),
        ),
      );
      if (!mounted || result == null) return;
      Navigator.of(context).pop(_IconPick('custom', result.relativePath, result.colorSlot));
    } catch (e) {
      if (mounted) showAppSnack(context, '上传图标失败：$e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final cat = widget.category;
    return SizedBox(
      height: MediaQuery.sizeOf(context).height * 0.62,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              CategoryIcon(iconRef: cat.iconRef, iconType: cat.iconType, size: 34),
              const SizedBox(width: 8),
              Expanded(
                child: Text('给「${cat.name}」选图标',
                    style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: c.text)),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              for (final (i, label) in [(0, '内置图标'), (1, '我的上传 ${_custom.length}')])
                Padding(
                  padding: const EdgeInsets.only(right: 6),
                  child: ChoiceChip(
                    key: ValueKey('icon-tab-$i'),
                    label: Text(label),
                    selected: _tab == i,
                    onSelected: (_) => setState(() => _tab = i),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 8),
          Expanded(
            child: GridView.builder(
              gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
                maxCrossAxisExtent: 70,
                mainAxisExtent: 78,
              ),
              itemCount: _tab == 0 ? builtinIcons.length : _custom.length + 1,
              itemBuilder: (context, i) {
                if (_tab == 0) {
                  final info = builtinIcons[i];
                  return _IconCell(
                    key: ValueKey('builtin-icon-${info.ref}'),
                    label: info.name,
                    selected: cat.iconType == 'builtin' && cat.iconRef == info.ref,
                    onTap: () => Navigator.of(context).pop(_IconPick('builtin', info.ref, info.colorSlot)),
                    child: CategoryIcon(iconRef: info.ref, size: 38),
                  );
                }
                if (i == 0) {
                  return _IconCell(
                    key: const ValueKey('upload-custom-icon'),
                    label: '上传图标',
                    selected: false,
                    onTap: _upload,
                    child: Container(
                      width: 38,
                      height: 38,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: c.pTint,
                        border: Border.all(color: c.pLine, width: 1.5),
                      ),
                      child: Icon(Icons.add_rounded, size: 20, color: c.pInk),
                    ),
                  );
                }
                final path = _custom[i - 1];
                final base = p.basenameWithoutExtension(path);
                return _IconCell(
                  key: ValueKey('custom-icon-$path'),
                  label: base.length >= 4 ? '#${base.substring(0, 4)}' : '#$base',
                  selected: cat.iconType == 'custom' && cat.iconRef == path,
                  onTap: () => Navigator.of(context).pop(_IconPick('custom', path, cat.colorSlot)),
                  child: CategoryIcon(iconRef: path, iconType: 'custom', size: 38),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

class _IconCell extends StatelessWidget {
  const _IconCell({
    super.key,
    required this.label,
    required this.selected,
    required this.onTap,
    required this.child,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 46,
            height: 46,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              border: selected ? Border.all(color: c.primary, width: 2) : null,
            ),
            child: child,
          ),
          const SizedBox(height: 3),
          Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 10.5,
              fontWeight: selected ? FontWeight.w800 : FontWeight.w600,
              color: selected ? c.pInk : c.text2,
            ),
          ),
        ],
      ),
    );
  }
}

/// 拖动调整小类顺序，点「好了」返回新顺序（id 列表）。
class _ChildOrderSheet extends StatefulWidget {
  const _ChildOrderSheet({required this.title, required this.items});

  final String title;
  final List<Category> items;

  @override
  State<_ChildOrderSheet> createState() => _ChildOrderSheetState();
}

class _ChildOrderSheetState extends State<_ChildOrderSheet> {
  late final List<Category> _items = [...widget.items];

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return SizedBox(
      height: MediaQuery.sizeOf(context).height * 0.7,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(widget.title,
                    style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: c.text)),
              ),
              TextButton(
                key: const ValueKey('cat-order-confirm'),
                onPressed: () => Navigator.of(context).pop([for (final x in _items) x.id]),
                child: Text('好了', style: TextStyle(color: c.pInk, fontWeight: FontWeight.w800)),
              ),
            ],
          ),
          Text('按住右边的 ≡ 上下拖动', style: TextStyle(fontSize: 11.5, color: c.text2)),
          const SizedBox(height: 6),
          Expanded(
            child: ReorderableListView.builder(
              buildDefaultDragHandles: false,
              itemCount: _items.length,
              onReorderItem: (o, n) => setState(() {
                HapticFeedback.selectionClick();
                _items.insert(n, _items.removeAt(o));
              }),
              onReorderStart: (_) => HapticFeedback.selectionClick(),
              proxyDecorator: (child, index, animation) =>
                  animatedReorderProxy(context, child, index, animation, radius: 14),
              itemBuilder: (context, i) {
                final x = _items[i];
                return ListTile(
                  key: ValueKey('cat-order-${x.id}'),
                  contentPadding: const EdgeInsets.symmetric(horizontal: 4),
                  leading: CategoryIcon(iconRef: x.iconRef, iconType: x.iconType, size: 34),
                  title: Text(x.name, style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700, color: c.text)),
                  trailing: ReorderableDragStartListener(
                    index: i,
                    child: Icon(Icons.drag_handle_rounded, color: c.text2),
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

class _ActionRow extends StatelessWidget {
  const _ActionRow({
    super.key,
    required this.icon,
    required this.label,
    required this.onTap,
    this.subtitle,
    this.danger = false,
  });

  final IconData icon;
  final String label;
  final String? subtitle;
  final VoidCallback? onTap;
  final bool danger;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final enabled = onTap != null;
    final fg = danger ? c.dangerInk : c.text;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(12),
      child: Opacity(
        opacity: enabled ? 1 : 0.45,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 4),
          child: Row(
            children: [
              Container(
                width: 38,
                height: 38,
                decoration: BoxDecoration(
                  color: danger ? c.dangerTint : c.surface2,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Icon(icon, size: 20, color: danger ? c.dangerInk : c.text),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(label, style: TextStyle(fontSize: 14, fontWeight: FontWeight.w800, color: fg)),
                    if (subtitle != null) ...[
                      const SizedBox(height: 1),
                      Text(subtitle!, style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: c.text2)),
                    ],
                  ],
                ),
              ),
              Icon(Icons.chevron_right_rounded, size: 18, color: c.text2),
            ],
          ),
        ),
      ),
    );
  }
}
