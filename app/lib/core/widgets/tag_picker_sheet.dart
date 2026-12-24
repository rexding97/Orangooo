import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../data/database/app_database.dart';
import '../../data/providers.dart';
import '../theme/app_colors.dart';
import '../theme/app_tints.dart';
import 'candy_widgets.dart';
import 'tag_pill.dart';

/// 标签选择底部弹层：顶部搜索 + 一级标签分组切换 + 二级标签平铺选择。
/// 确定后返回选中的标签 id 集合；点取消/返回则为 null。
Future<Set<int>?> showTagPickerSheet(
  BuildContext context, {
  required Set<int> initialSelected,
  String keyPrefix = 'tag-picker',
  String confirmKey = 'tag-picker-confirm',
  String title = '选择标签',
  String confirmLabel = '完成',
  bool allowEmptyConfirm = true,
  Future<int?> Function(int? suggestedParentId)? onCreateTag,
}) {
  return showCandySheet<Set<int>>(
    context,
    builder: (ctx) => _TagPickerSheet(
      initialSelected: initialSelected,
      keyPrefix: keyPrefix,
      confirmKey: confirmKey,
      title: title,
      confirmLabel: confirmLabel,
      allowEmptyConfirm: allowEmptyConfirm,
      onCreateTag: onCreateTag,
    ),
  );
}

class _TagPickerSheet extends ConsumerStatefulWidget {
  const _TagPickerSheet({
    required this.initialSelected,
    required this.keyPrefix,
    required this.confirmKey,
    required this.title,
    required this.confirmLabel,
    required this.allowEmptyConfirm,
    this.onCreateTag,
  });

  final Set<int> initialSelected;
  final String keyPrefix;
  final String confirmKey;
  final String title;
  final String confirmLabel;
  final bool allowEmptyConfirm;
  final Future<int?> Function(int? suggestedParentId)? onCreateTag;

  @override
  ConsumerState<_TagPickerSheet> createState() => _TagPickerSheetState();
}

class _TagPickerSheetState extends ConsumerState<_TagPickerSheet> {
  late final Set<int> _picked = {...widget.initialSelected};
  final TextEditingController _searchCtrl = TextEditingController();
  String _query = '';
  int? _activeTop;
  bool _creating = false;

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  void _toggle(int id) {
    setState(() {
      if (!_picked.remove(id)) _picked.add(id);
    });
  }

  int? _resolveActiveTop(List<Tag> allTags) {
    final idSet = {for (final t in allTags) t.id};
    final tops = allTags
        .where((t) => t.parentId == null || !idSet.contains(t.parentId))
        .toList();
    var active = _activeTop;
    if (active != null && tops.any((t) => t.id == active)) return active;
    final topIdOf = <int, int>{
      for (final top in tops) top.id: top.id,
      for (final top in tops)
        for (final child in allTags.where((t) => t.parentId == top.id))
          child.id: top.id,
    };
    for (final top in tops) {
      if (_picked.any((id) => topIdOf[id] == top.id)) return top.id;
    }
    return tops.isNotEmpty ? tops.first.id : null;
  }

  Future<void> _handleCreate() async {
    final onCreate = widget.onCreateTag;
    if (onCreate == null || _creating) return;
    setState(() => _creating = true);
    int? newId;
    try {
      final currentTags = ref.read(tagsProvider).value ?? const <Tag>[];
      newId = await onCreate(_resolveActiveTop(currentTags));
    } finally {
      if (mounted) setState(() => _creating = false);
    }
    if (newId == null || !mounted) return;
    setState(() {
      _picked.add(newId!);
      _query = '';
      _searchCtrl.clear();
      final tags = ref.read(tagsProvider).value ?? const <Tag>[];
      for (final t in tags) {
        if (t.id == newId) {
          _activeTop = t.parentId ?? t.id;
          break;
        }
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final allTags = ref.watch(tagsProvider).value ?? const <Tag>[];
    final idSet = {for (final t in allTags) t.id};
    final tops = allTags
        .where((t) => t.parentId == null || !idSet.contains(t.parentId))
        .toList();
    final childrenOf = <int, List<Tag>>{
      for (final top in tops)
        top.id: allTags.where((t) => t.parentId == top.id).toList(),
    };
    final topIdOf = <int, int>{
      for (final top in tops) top.id: top.id,
      for (final top in tops)
        for (final child in childrenOf[top.id]!) child.id: top.id,
    };
    final nameOf = {for (final t in allTags) t.id: t.name};

    final activeTop = _resolveActiveTop(allTags);

    final q = _query.trim().toLowerCase();
    final ordered = <Tag>[];
    for (final top in tops) {
      ordered.add(top);
      ordered.addAll(childrenOf[top.id]!);
    }
    final matches = q.isEmpty
        ? const <Tag>[]
        : ordered.where((t) {
            if (t.name.toLowerCase().contains(q)) return true;
            final parentName = t.parentId == null
                ? ''
                : (nameOf[t.parentId] ?? '');
            return parentName.toLowerCase().contains(q);
          }).toList();

    final maxHeight = MediaQuery.sizeOf(context).height * 0.66;
    return ConstrainedBox(
      constraints: BoxConstraints(maxHeight: maxHeight),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  widget.title,
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w800,
                    color: c.text,
                  ),
                ),
              ),
              if (widget.onCreateTag != null)
                GestureDetector(
                  key: ValueKey('${widget.keyPrefix}-create'),
                  behavior: HitTestBehavior.opaque,
                  onTap: _creating ? null : _handleCreate,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 4,
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.add_rounded, size: 14, color: c.pInk),
                        const SizedBox(width: 2),
                        Text(
                          '新建标签',
                          style: TextStyle(
                            fontSize: 10.5,
                            fontWeight: FontWeight.w800,
                            color: c.pInk,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 8),
          TextField(
            key: ValueKey('${widget.keyPrefix}-search'),
            controller: _searchCtrl,
            onChanged: (v) => setState(() => _query = v),
            style: TextStyle(fontSize: 12, color: c.text),
            decoration: InputDecoration(
              hintText: '搜索标签',
              hintStyle: TextStyle(fontSize: 12, color: c.text2),
              prefixIcon: Icon(Icons.search_rounded, size: 18, color: c.text2),
              prefixIconConstraints: const BoxConstraints(
                minWidth: 34,
                minHeight: 34,
              ),
              suffixIcon: _query.isEmpty
                  ? null
                  : GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: () {
                        _searchCtrl.clear();
                        setState(() => _query = '');
                      },
                      child: Icon(
                        Icons.close_rounded,
                        size: 16,
                        color: c.text2,
                      ),
                    ),
              suffixIconConstraints: const BoxConstraints(
                minWidth: 34,
                minHeight: 34,
              ),
              isDense: true,
              filled: true,
              fillColor: c.surface2,
              contentPadding: const EdgeInsets.symmetric(
                horizontal: 10,
                vertical: 9,
              ),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
                borderSide: BorderSide.none,
              ),
              enabledBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
                borderSide: BorderSide.none,
              ),
              focusedBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
                borderSide: BorderSide(color: c.primary, width: 1.2),
              ),
            ),
          ),
          const SizedBox(height: 10),
          Flexible(
            child: SingleChildScrollView(
              child: q.isNotEmpty
                  ? _buildSearchResults(context, matches, nameOf)
                  : tops.isEmpty
                  ? _buildEmpty(context)
                  : Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        SingleChildScrollView(
                          scrollDirection: Axis.horizontal,
                          child: Row(
                            children: [
                              for (final top in tops)
                                _buildGroupTab(
                                  context,
                                  top,
                                  active: activeTop == top.id,
                                  count: _picked
                                      .where((id) => topIdOf[id] == top.id)
                                      .length,
                                  onTap: () =>
                                      setState(() => _activeTop = top.id),
                                ),
                            ],
                          ),
                        ),
                        const SizedBox(height: 10),
                        if (activeTop != null)
                          _buildGroupPanel(
                            context,
                            tops.firstWhere((t) => t.id == activeTop),
                            childrenOf[activeTop] ?? const <Tag>[],
                          ),
                      ],
                    ),
            ),
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: Text(
                  _picked.isEmpty ? '未选择标签' : '已选 ${_picked.length} 个标签',
                  style: TextStyle(
                    fontSize: 10.5,
                    fontWeight: FontWeight.w700,
                    color: c.text2,
                  ),
                ),
              ),
              FilledButton(
                key: ValueKey(widget.confirmKey),
                style: FilledButton.styleFrom(
                  minimumSize: const Size(88, 38),
                  padding: const EdgeInsets.symmetric(horizontal: 18),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12),
                  ),
                ),
                onPressed: _picked.isEmpty && !widget.allowEmptyConfirm
                    ? null
                    : () => Navigator.of(context).pop(Set<int>.from(_picked)),
                child: Text(
                  widget.confirmLabel,
                  style: const TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w800,
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildEmpty(BuildContext context) {
    final c = context.colors;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 22),
      child: Center(
        child: Text(
          widget.onCreateTag != null
              ? '还没有标签，点右上角「新建标签」添加'
              : '还没有标签，可先到「我的 › 标签」新建',
          style: TextStyle(
            fontSize: 11,
            fontWeight: FontWeight.w600,
            color: c.text2,
          ),
        ),
      ),
    );
  }

  Widget _buildSearchResults(
    BuildContext context,
    List<Tag> matches,
    Map<int, String> nameOf,
  ) {
    final c = context.colors;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          matches.isEmpty ? '没有找到匹配的标签' : '找到 ${matches.length} 个标签',
          style: TextStyle(
            fontSize: 10,
            fontWeight: FontWeight.w700,
            color: c.text2,
          ),
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 6,
          runSpacing: 6,
          children: [
            for (final t in matches)
              TagPill(
                key: ValueKey('${widget.keyPrefix}-${t.id}'),
                name: t.name,
                parentName: t.parentId == null ? null : nameOf[t.parentId],
                emoji: t.emoji,
                color: t.color,
                selected: _picked.contains(t.id),
                compact: true,
                onTap: () => _toggle(t.id),
              ),
          ],
        ),
      ],
    );
  }

  Widget _buildGroupTab(
    BuildContext context,
    Tag top, {
    required bool active,
    required int count,
    required VoidCallback onTap,
  }) {
    final c = context.colors;
    return Padding(
      padding: const EdgeInsets.only(right: 6),
      child: Material(
        key: ValueKey('${widget.keyPrefix}-group-${top.id}'),
        color: active ? c.primarySoft : c.surface2,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(
            color: active ? c.primary : Colors.transparent,
            width: 1.4,
          ),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Container(
            height: 32,
            padding: const EdgeInsets.symmetric(horizontal: 9),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  Icons.folder_rounded,
                  size: 13,
                  color: active ? c.pInk : c.text2,
                ),
                const SizedBox(width: 3),
                Text(
                  top.name,
                  style: TextStyle(
                    fontSize: 10.5,
                    fontWeight: active ? FontWeight.w800 : FontWeight.w700,
                    color: active ? c.pInk : c.text,
                    height: 1.2,
                  ),
                ),
                if (count > 0) ...[
                  const SizedBox(width: 4),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 5,
                      vertical: 1,
                    ),
                    decoration: BoxDecoration(
                      color: c.primary,
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Text(
                      '$count',
                      style: TextStyle(
                        fontSize: 9,
                        fontWeight: FontWeight.w800,
                        color: c.onPrimary,
                        height: 1.1,
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildGroupPanel(BuildContext context, Tag top, List<Tag> kids) {
    final c = context.colors;
    return Container(
      key: ValueKey('${widget.keyPrefix}-panel-${top.id}'),
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(10, 10, 10, 11),
      decoration: BoxDecoration(
        color: c.surface2,
        borderRadius: BorderRadius.circular(16),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              _levelBadge(context, '一级'),
              const SizedBox(width: 6),
              Flexible(
                child: TagPill(
                  key: ValueKey('${widget.keyPrefix}-${top.id}'),
                  name: top.name,
                  emoji: top.emoji,
                  color: top.color,
                  selected: _picked.contains(top.id),
                  compact: true,
                  onTap: () => _toggle(top.id),
                ),
              ),
            ],
          ),
          if (kids.isNotEmpty) ...[
            const SizedBox(height: 10),
            Row(
              children: [
                _levelBadge(context, '二级'),
                const SizedBox(width: 6),
                Text(
                  '${kids.length} 个',
                  style: TextStyle(
                    fontSize: 9.5,
                    fontWeight: FontWeight.w700,
                    color: c.text2,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final kid in kids)
                  TagPill(
                    key: ValueKey('${widget.keyPrefix}-${kid.id}'),
                    name: kid.name,
                    parentName: top.name,
                    emoji: kid.emoji,
                    color: kid.color,
                    selected: _picked.contains(kid.id),
                    compact: true,
                    onTap: () => _toggle(kid.id),
                  ),
              ],
            ),
          ] else ...[
            const SizedBox(height: 6),
            Text(
              '这个一级标签下还没有二级标签',
              style: TextStyle(
                fontSize: 10,
                fontWeight: FontWeight.w600,
                color: c.text2,
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _levelBadge(BuildContext context, String text) {
    final c = context.colors;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
      decoration: BoxDecoration(
        color: c.surface,
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: c.border),
      ),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 8.5,
          fontWeight: FontWeight.w800,
          color: c.text2,
          height: 1.1,
        ),
      ),
    );
  }
}
