import 'package:material_ui/material_ui.dart';

import '../../core/icons/category_icon.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_tints.dart';
import '../../core/widgets/candy_widgets.dart';
import '../../data/database/app_database.dart';
import '../../data/database/tables.dart';

/// 平铺选分类：一级分类每行 5 个，点开某个一级分类，它的二级分类平铺在这一行下面。
/// 记一笔、批量改分类、删除分类时选迁移目标都用它。
class CategoryGridPicker extends StatefulWidget {
  const CategoryGridPicker({
    super.key,
    required this.categories,
    required this.selectedId,
    required this.onSelected,
    this.onAddChild,
    this.onEdit,
    this.keyPrefix = 'cat-grid',
    this.columns = 5,
  });

  /// 同一收支类型的分类（一级 + 二级），按显示顺序排好。
  final List<Category> categories;
  final int? selectedId;
  final ValueChanged<Category> onSelected;

  /// 二级分类区域末尾的「新增」；为空则不显示。
  final ValueChanged<Category>? onAddChild;

  /// 一级分类最后的「编辑」入口；为空则不显示。
  final VoidCallback? onEdit;
  final String keyPrefix;
  final int columns;

  @override
  State<CategoryGridPicker> createState() => _CategoryGridPickerState();
}

class _CategoryGridPickerState extends State<CategoryGridPicker> {
  int? _expanded;
  bool _userToggled = false;

  int? _topOf(int? id) {
    if (id == null) return null;
    for (final c in widget.categories) {
      if (c.id == id) return c.parentId ?? c.id;
    }
    return null;
  }

  @override
  void initState() {
    super.initState();
    _expanded = _topOf(widget.selectedId);
  }

  @override
  void didUpdateWidget(covariant CategoryGridPicker oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.selectedId != widget.selectedId) {
      final top = _topOf(widget.selectedId);
      if (top != null && top != _expanded) _expanded = top;
    } else if (!_userToggled && _expanded == null) {
      _expanded = _topOf(widget.selectedId);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final tops = widget.categories.where((x) => x.parentId == null).toList();
    final selectedTop = _topOf(widget.selectedId);
    return LayoutBuilder(
      builder: (context, constraints) {
        final cols = widget.columns;
        final tileW = constraints.maxWidth / cols;
        final rows = <Widget>[];
        final cells = <Widget>[
          for (final t in tops)
            _GridTile(
              key: ValueKey('${widget.keyPrefix}-top-${t.id}'),
              width: tileW,
              category: t,
              big: true,
              selected: t.id == selectedTop,
              hasChildren: widget.categories.any((x) => x.parentId == t.id),
              onTap: () {
                setState(() {
                  _userToggled = true;
                  _expanded = (_expanded == t.id && t.id == selectedTop) ? null : t.id;
                });
                widget.onSelected(t);
              },
            ),
          if (widget.onEdit != null)
            _ActionTile(
              key: ValueKey('${widget.keyPrefix}-edit'),
              width: tileW,
              icon: Icons.tune_rounded,
              label: '编辑',
              big: true,
              onTap: widget.onEdit!,
            ),
        ];
        for (var i = 0; i < cells.length; i += cols) {
          final rowCells = cells.sublist(i, (i + cols).clamp(0, cells.length));
          rows.add(Row(children: rowCells));
          // 这一行里有展开的一级分类 → 二级分类平铺在下面。
          final rowTops = tops.skip(i).take(cols);
          Category? open;
          for (final t in rowTops) {
            if (t.id == _expanded) open = t;
          }
          if (open != null) {
            final kids = widget.categories.where((x) => x.parentId == open!.id).toList();
            if (kids.isNotEmpty || widget.onAddChild != null) {
              final innerW = (constraints.maxWidth - 12) / cols;
              rows.add(
                Container(
                  key: ValueKey('${widget.keyPrefix}-panel-${open.id}'),
                  width: double.infinity,
                  margin: const EdgeInsets.only(top: 2, bottom: 6),
                  padding: const EdgeInsets.fromLTRB(6, 8, 6, 4),
                  decoration: BoxDecoration(
                    color: c.surface2,
                    borderRadius: BorderRadius.circular(16),
                  ),
                  child: Wrap(
                    runSpacing: 4,
                    children: [
                      for (final k in kids)
                        _GridTile(
                          key: ValueKey('${widget.keyPrefix}-child-${k.id}'),
                          width: innerW,
                          category: k,
                          big: false,
                          selected: k.id == widget.selectedId,
                          hasChildren: false,
                          onTap: () => widget.onSelected(k),
                        ),
                      if (widget.onAddChild != null)
                        _ActionTile(
                          key: ValueKey('${widget.keyPrefix}-add-${open.id}'),
                          width: innerW,
                          icon: Icons.add_rounded,
                          label: '新增',
                          big: false,
                          onTap: () => widget.onAddChild!(open!),
                        ),
                    ],
                  ),
                ),
              );
            }
          }
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: rows,
        );
      },
    );
  }
}

class _GridTile extends StatelessWidget {
  const _GridTile({
    super.key,
    required this.width,
    required this.category,
    required this.big,
    required this.selected,
    required this.hasChildren,
    required this.onTap,
  });

  final double width;
  final Category category;
  final bool big;
  final bool selected;
  final bool hasChildren;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final circle = big ? 46.0 : 40.0;
    final icon = big ? 34.0 : 30.0;
    return SizedBox(
      width: width,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Opacity(
          opacity: category.hidden ? 0.45 : 1,
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                SizedBox(
                  width: circle + 6,
                  height: circle,
                  child: Stack(
                    alignment: Alignment.center,
                    clipBehavior: Clip.none,
                    children: [
                      Container(
                        width: circle,
                        height: circle,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: selected ? c.primarySoft : (big ? c.surface2 : c.surface),
                          border: selected && !big
                              ? Border.all(color: c.primary, width: 2)
                              : null,
                        ),
                      ),
                      CategoryIcon(
                        iconRef: category.iconRef,
                        iconType: category.iconType,
                        size: icon,
                      ),
                      if (big && hasChildren)
                        Positioned(
                          right: 0,
                          bottom: 0,
                          child: Container(
                            width: 15,
                            height: 15,
                            decoration: BoxDecoration(
                              color: selected ? c.primary : c.pLine,
                              shape: BoxShape.circle,
                              border: Border.all(color: c.surface, width: 1.5),
                            ),
                            child: Icon(Icons.more_horiz_rounded, size: 10, color: c.onPrimary),
                          ),
                        ),
                    ],
                  ),
                ),
                const SizedBox(height: 3),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 1),
                  child: Text(
                    category.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: big ? 11 : 10.5,
                      fontWeight: selected ? FontWeight.w800 : FontWeight.w600,
                      color: selected ? c.pInk : c.text,
                      height: 1.2,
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

class _ActionTile extends StatelessWidget {
  const _ActionTile({
    super.key,
    required this.width,
    required this.icon,
    required this.label,
    required this.big,
    required this.onTap,
  });

  final double width;
  final IconData icon;
  final String label;
  final bool big;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final circle = big ? 46.0 : 40.0;
    return SizedBox(
      width: width,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: circle,
                height: circle,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: big ? c.surface2 : c.surface,
                ),
                child: Icon(icon, size: 20, color: c.text2),
              ),
              const SizedBox(height: 3),
              Text(
                label,
                maxLines: 1,
                style: TextStyle(
                  fontSize: big ? 11 : 10.5,
                  fontWeight: FontWeight.w600,
                  color: c.text2,
                  height: 1.2,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 把分类列表按「一级 → 它的二级」排好（保持各自的排序）。
List<Category> orderCategoriesForGrid(Iterable<Category> all, CategoryKind kind) {
  final kindCats = all.where((c) => c.kind == kind).toList();
  final ordered = <Category>[];
  for (final top in kindCats.where((c) => c.parentId == null)) {
    ordered.add(top);
    ordered.addAll(kindCats.where((c) => c.parentId == top.id));
  }
  return ordered;
}

String categoryPathName(Category cat, Iterable<Category> all) {
  if (cat.parentId == null) return cat.name;
  for (final p in all) {
    if (p.id == cat.parentId) return '${p.name} / ${cat.name}';
  }
  return cat.name;
}

/// 底部弹出的平铺选分类面板：选好后点确定返回分类；取消返回 null。
/// [allowKindSwitch] 时顶部可切换支出 / 收入；[excludeIds] 里的分类不显示（例如要删除的分类）。
Future<Category?> showCategoryPickSheet(
  BuildContext context, {
  required String title,
  String? subtitle,
  required List<Category> categories,
  required CategoryKind kind,
  bool allowKindSwitch = false,
  Set<int> excludeIds = const {},
  String confirmLabel = '确定',
  int? initialSelectedId,
  String keyPrefix = 'pick-cat',
}) {
  return showCandySheet<Category>(
    context,
    builder: (ctx) => _CategoryPickSheet(
      title: title,
      subtitle: subtitle,
      categories: categories,
      kind: kind,
      allowKindSwitch: allowKindSwitch,
      excludeIds: excludeIds,
      confirmLabel: confirmLabel,
      initialSelectedId: initialSelectedId,
      keyPrefix: keyPrefix,
    ),
  );
}

class _CategoryPickSheet extends StatefulWidget {
  const _CategoryPickSheet({
    required this.title,
    required this.subtitle,
    required this.categories,
    required this.kind,
    required this.allowKindSwitch,
    required this.excludeIds,
    required this.confirmLabel,
    required this.initialSelectedId,
    required this.keyPrefix,
  });

  final String title;
  final String? subtitle;
  final List<Category> categories;
  final CategoryKind kind;
  final bool allowKindSwitch;
  final Set<int> excludeIds;
  final String confirmLabel;
  final int? initialSelectedId;
  final String keyPrefix;

  @override
  State<_CategoryPickSheet> createState() => _CategoryPickSheetState();
}

class _CategoryPickSheetState extends State<_CategoryPickSheet> {
  late CategoryKind _kind = widget.kind;
  bool _showHidden = false;
  int? _selected;

  @override
  void initState() {
    super.initState();
    _selected = widget.initialSelectedId;
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final visible = widget.categories.where((x) {
      if (widget.excludeIds.contains(x.id)) return false;
      if (x.parentId != null && widget.excludeIds.contains(x.parentId)) return false;
      if (!_showHidden && x.hidden) return false;
      if (!_showHidden && x.parentId != null) {
        for (final p in widget.categories) {
          if (p.id == x.parentId && p.hidden) return false;
        }
      }
      return true;
    });
    final ordered = orderCategoriesForGrid(visible, _kind);
    Category? sel;
    for (final x in ordered) {
      if (x.id == _selected) sel = x;
    }
    final hasHidden = widget.categories.any((x) => x.kind == _kind && x.hidden);
    return ConstrainedBox(
      constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.82),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  widget.title,
                  style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: c.text),
                ),
              ),
              if (hasHidden)
                GestureDetector(
                  key: ValueKey('${widget.keyPrefix}-show-hidden'),
                  behavior: HitTestBehavior.opaque,
                  onTap: () => setState(() => _showHidden = !_showHidden),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 2),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          _showHidden ? Icons.check_circle_rounded : Icons.radio_button_unchecked_rounded,
                          size: 16,
                          color: _showHidden ? c.primary : c.text2,
                        ),
                        const SizedBox(width: 4),
                        Text('隐藏的分类', style: TextStyle(fontSize: 11.5, color: c.text2)),
                      ],
                    ),
                  ),
                ),
            ],
          ),
          if (widget.subtitle != null) ...[
            const SizedBox(height: 4),
            Text(
              widget.subtitle!,
              style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: c.text2, height: 1.4),
            ),
          ],
          if (widget.allowKindSwitch) ...[
            const SizedBox(height: 8),
            Row(
              children: [
                for (final (k, label) in const [
                  (CategoryKind.expense, '支出分类'),
                  (CategoryKind.income, '收入分类'),
                ])
                  Padding(
                    padding: const EdgeInsets.only(right: 6),
                    child: ChoiceChip(
                      key: ValueKey('${widget.keyPrefix}-kind-${k.name}'),
                      label: Text(label),
                      selected: _kind == k,
                      onSelected: (_) => setState(() => _kind = k),
                    ),
                  ),
              ],
            ),
          ],
          const SizedBox(height: 8),
          Flexible(
            child: SingleChildScrollView(
              child: ordered.isEmpty
                  ? Padding(
                      padding: const EdgeInsets.symmetric(vertical: 24),
                      child: Text(
                        '没有可以选的分类',
                        textAlign: TextAlign.center,
                        style: TextStyle(fontSize: 12, color: c.text2),
                      ),
                    )
                  : CategoryGridPicker(
                      keyPrefix: widget.keyPrefix,
                      categories: ordered,
                      selectedId: _selected,
                      onSelected: (cat) => setState(() => _selected = cat.id),
                    ),
            ),
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: Text(
                  sel == null ? '还没选分类' : '选中：${categoryPathName(sel, widget.categories)}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: c.text2),
                ),
              ),
              TextButton(
                onPressed: () => Navigator.of(context).pop(),
                child: Text('取消', style: TextStyle(color: c.text2)),
              ),
              const SizedBox(width: 4),
              FilledButton(
                key: ValueKey('${widget.keyPrefix}-confirm'),
                style: FilledButton.styleFrom(backgroundColor: c.primary, foregroundColor: c.onPrimary),
                onPressed: sel == null ? null : () => Navigator.of(context).pop(sel),
                child: Text(widget.confirmLabel, style: const TextStyle(fontWeight: FontWeight.w800)),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
