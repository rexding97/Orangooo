import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/router/app_router.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_tints.dart';
import '../../core/utils/tag_color.dart';
import '../../core/utils/tag_style.dart';
import '../../core/widgets/candy_widgets.dart';
import '../../core/widgets/drag_effects.dart';
import '../../core/widgets/tag_color_picker.dart';
import '../../core/widgets/tag_pill.dart';
import '../../core/widgets/load_failure.dart';
import '../../data/database/app_database.dart';
import '../../data/providers.dart';
import '../../data/repositories/tag_repository.dart';

class _TagDragPayload {
  const _TagDragPayload({required this.tagId, required this.parentId});

  final int tagId;
  final int? parentId;
}

/// 标签管理：一级 / 二级标签树，支持新建、重命名、长按拖动排序、删除。
/// 删除一级标签时可以连同二级标签一起删，或先把二级标签移为一级再删。
class TagManagementPage extends ConsumerStatefulWidget {
  const TagManagementPage({super.key});

  @override
  ConsumerState<TagManagementPage> createState() => _TagManagementPageState();
}

class _TagManagementPageState extends ConsumerState<TagManagementPage> {
  final Set<int> _collapsed = <int>{};
  int? _draggingTagId;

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

  void _back() {
    if (context.canPop()) {
      context.pop();
    } else {
      context.go(AppRoutes.settings);
    }
  }

  Future<({String name, String emoji, String color})?> _promptTag({
    required String title,
    String initialName = '',
    String initialEmoji = '',
    String initialColor = '',
    required String confirmLabel,
    String hint = '标签名称',
    String? parentName,
  }) {
    final nameCtrl = TextEditingController(text: initialName);
    final emojiCtrl = TextEditingController(text: initialEmoji);
    final colorCtrl = TextEditingController(text: initialColor);
    String? colorError;
    return showDialog<({String name, String emoji, String color})>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) {
          final c = ctx.colors;
          final previewName = nameCtrl.text.trim().isEmpty ? '标签预览' : nameCtrl.text.trim();
          void submit() {
            final name = nameCtrl.text.trim();
            if (name.isEmpty) return;
            final colorRaw = colorCtrl.text.trim();
            final color = normalizeTagColorHex(colorRaw);
            if (colorRaw.isNotEmpty && color.isEmpty) {
              setDialogState(() => colorError = '请输入 #RRGGBB 格式的颜色，例如 #FF8A80');
              return;
            }
            Navigator.of(ctx).pop((
              name: name,
              emoji: emojiCtrl.text.trim(),
              color: color,
            ));
          }

          return AlertDialog(
            key: const ValueKey('tag-edit-dialog'),
            backgroundColor: c.surface,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
            title: Text(
              title,
              style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: c.text),
            ),
            content: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  TextField(
                    key: const ValueKey('tag-name-field'),
                    controller: nameCtrl,
                    autofocus: true,
                    maxLength: 16,
                    style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: c.text),
                    decoration: InputDecoration(
                      hintText: hint,
                      hintStyle: TextStyle(fontSize: 12, color: c.text2),
                      counterText: '',
                      focusedBorder: UnderlineInputBorder(
                        borderSide: BorderSide(color: c.primary, width: 2),
                      ),
                    ),
                    onChanged: (_) => setDialogState(() {}),
                    onSubmitted: (_) => submit(),
                  ),
                  const SizedBox(height: 8),
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      Text(
                        '表情',
                        style: TextStyle(fontSize: 12, fontWeight: FontWeight.w800, color: c.text2),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: TextField(
                          key: const ValueKey('tag-emoji-field'),
                          controller: emojiCtrl,
                          maxLength: 8,
                          textAlign: TextAlign.center,
                          style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700, color: c.text),
                          decoration: InputDecoration(
                            hintText: '留空用默认',
                            hintStyle: TextStyle(fontSize: 11, color: c.text2),
                            counterText: '',
                            isDense: true,
                            contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
                            border: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(10),
                              borderSide: BorderSide(color: c.border),
                            ),
                          ),
                          onChanged: (_) => setDialogState(() {}),
                        ),
                      ),
                      if (emojiCtrl.text.trim().isNotEmpty) ...[
                        const SizedBox(width: 4),
                        TextButton(
                          key: const ValueKey('tag-emoji-default'),
                          onPressed: () => setDialogState(() => emojiCtrl.text = ''),
                          child: Text('默认', style: TextStyle(fontSize: 11, color: c.pInk)),
                        ),
                      ],
                    ],
                  ),
                  const SizedBox(height: 6),
                  Center(
                    child: KeyedSubtree(
                      key: const ValueKey('tag-edit-preview'),
                      child: TagPill(
                        name: previewName,
                        parentName: parentName,
                        emoji: emojiCtrl.text,
                        color: normalizeTagColorHex(colorCtrl.text),
                        selected: true,
                        compact: true,
                      ),
                    ),
                  ),
                  const SizedBox(height: 10),
                  TagColorPicker(
                    controller: colorCtrl,
                    onChanged: () => setDialogState(() => colorError = null),
                  ),
                  if (colorError != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: Text(
                        colorError!,
                        style: TextStyle(
                          fontSize: 10.5,
                          fontWeight: FontWeight.w700,
                          color: c.dangerInk,
                        ),
                      ),
                    ),
                  const SizedBox(height: 8),
                  Text(
                    '常用表情（点一下替换，也可以自己输入）',
                    style: TextStyle(fontSize: 10, fontWeight: FontWeight.w700, color: c.text2),
                  ),
                  const SizedBox(height: 4),
                  Wrap(
                    spacing: 4,
                    runSpacing: 4,
                    children: [
                      for (var i = 0; i < tagEmojiChoices.length; i++)
                        GestureDetector(
                          key: ValueKey('tag-emoji-choice-$i'),
                          behavior: HitTestBehavior.opaque,
                          onTap: () => setDialogState(() => emojiCtrl.text = tagEmojiChoices[i]),
                          child: Container(
                            width: 30,
                            height: 30,
                            alignment: Alignment.center,
                            decoration: BoxDecoration(
                              color: emojiCtrl.text.trim() == tagEmojiChoices[i]
                                  ? c.primarySoft
                                  : c.surface2,
                              borderRadius: BorderRadius.circular(8),
                              border: Border.all(
                                color: emojiCtrl.text.trim() == tagEmojiChoices[i]
                                    ? c.primary
                                    : c.border,
                              ),
                            ),
                            child: Text(
                              tagEmojiChoices[i],
                              style: const TextStyle(fontSize: 16, height: 1.1),
                            ),
                          ),
                        ),
                    ],
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(),
                child: Text('取消', style: TextStyle(color: c.text2)),
              ),
              TextButton(
                key: const ValueKey('tag-name-confirm'),
                onPressed: submit,
                child: Text(
                  confirmLabel,
                  style: TextStyle(color: c.pInk, fontWeight: FontWeight.w800),
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  Future<void> _createTopTag() async {
    final res = await _promptTag(
      title: '新建一级标签',
      confirmLabel: '新建',
      hint: '例如：下午茶',
    );
    if (!mounted || res == null || res.name.isEmpty) return;
    try {
      final ledger = await ref.read(ledgerRepositoryProvider).getDefaultLedger();
      await ref.read(tagRepositoryProvider).createTag(
            ledgerId: ledger.id,
            name: res.name,
            emoji: res.emoji,
            color: res.color,
          );
      if (mounted) showAppSnack(context, '已新建标签「${res.name}」');
    } catch (e) {
      if (mounted) showAppSnack(context, '新建标签失败：${_err(e)}');
    }
  }

  Future<void> _createChildTag(Tag parent) async {
    final res = await _promptTag(
      title: '在「${parent.name}」下新建二级标签',
      confirmLabel: '新建',
      hint: '例如：奶茶',
      parentName: parent.name,
    );
    if (!mounted || res == null || res.name.isEmpty) return;
    try {
      await ref.read(tagRepositoryProvider).createTag(
            ledgerId: parent.ledgerId,
            name: res.name,
            parentId: parent.id,
            emoji: res.emoji,
            color: res.color,
          );
      if (!mounted) return;
      setState(() => _collapsed.remove(parent.id));
      showAppSnack(context, '已在「${parent.name}」下新建「${res.name}」');
    } catch (e) {
      if (mounted) showAppSnack(context, '新建二级标签失败：${_err(e)}');
    }
  }

  Future<void> _renameTag(Tag tag) async {
    final all = ref.read(tagsProvider).value ?? const <Tag>[];
    String? parentName;
    if (tag.parentId != null) {
      for (final t in all) {
        if (t.id == tag.parentId) parentName = t.name;
      }
    }
    final initialEmoji =
        tag.emoji.trim().isNotEmpty ? tag.emoji.trim() : tagEmoji(tag.name, parentName: parentName);
    final res = await _promptTag(
      title: '重命名标签',
      initialName: tag.name,
      initialEmoji: initialEmoji,
      initialColor: tag.color,
      confirmLabel: '保存',
      parentName: parentName,
    );
    if (!mounted || res == null || res.name.isEmpty) return;
    if (res.name == tag.name && res.emoji == tag.emoji && res.color == tag.color) return;
    try {
      await ref.read(tagRepositoryProvider).renameTag(
            id: tag.id,
            name: res.name,
            emoji: res.emoji,
            color: res.color,
          );
      if (mounted) showAppSnack(context, '已保存标签「${res.name}」');
    } catch (e) {
      if (mounted) showAppSnack(context, '保存失败：${_err(e)}');
    }
  }

  Future<void> _changeColor(Tag tag) async {
    final all = ref.read(tagsProvider).value ?? const <Tag>[];
    String? parentName;
    if (tag.parentId != null) {
      for (final t in all) {
        if (t.id == tag.parentId) parentName = t.name;
      }
    }
    final colorCtrl = TextEditingController(text: tag.color);
    String? colorError;
    final res = await showDialog<String>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) {
          final c = ctx.colors;
          final normalized = normalizeTagColorHex(colorCtrl.text);
          void submit() {
            final raw = colorCtrl.text.trim();
            if (raw.isNotEmpty && normalized.isEmpty) {
              setDialogState(() => colorError = '请输入 #RRGGBB 格式的颜色');
              return;
            }
            Navigator.of(ctx).pop(normalized);
          }

          return AlertDialog(
            key: const ValueKey('tag-color-dialog'),
            backgroundColor: c.surface,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
            title: Text(
              '换颜色 · ${tag.name}',
              style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: c.text),
            ),
            content: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Center(
                    child: TagPill(
                      name: tag.name,
                      parentName: parentName,
                      emoji: tag.emoji,
                      color: normalized,
                      selected: true,
                      compact: true,
                    ),
                  ),
                  const SizedBox(height: 10),
                  TagColorPicker(
                    controller: colorCtrl,
                    onChanged: () => setDialogState(() => colorError = null),
                  ),
                  if (colorError != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: Text(
                        colorError!,
                        style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w700, color: c.dangerInk),
                      ),
                    ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(),
                child: Text('取消', style: TextStyle(color: c.text2)),
              ),
              TextButton(
                key: const ValueKey('tag-color-confirm'),
                onPressed: submit,
                child: Text('保存', style: TextStyle(color: c.pInk, fontWeight: FontWeight.w800)),
              ),
            ],
          );
        },
      ),
    );
    if (!mounted || res == null) return;
    if (res == tag.color) return;
    try {
      await ref.read(tagRepositoryProvider).renameTag(
            id: tag.id,
            name: tag.name,
            emoji: tag.emoji,
            color: res,
          );
      if (mounted) showAppSnack(context, '已更新「${tag.name}」的颜色');
    } catch (e) {
      if (mounted) showAppSnack(context, '修改颜色失败：${_err(e)}');
    }
  }

  Future<void> _deleteTag(Tag tag) async {
    final all = ref.read(tagsProvider).value ?? const <Tag>[];
    final children = all.where((t) => t.parentId == tag.id).toList();
    var action = TagDeleteAction.cascade;

    if (children.isNotEmpty) {
      final picked = await showDialog<TagDeleteAction>(
        context: context,
        builder: (ctx) {
          final c = ctx.colors;
          return AlertDialog(
            backgroundColor: c.surface,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
            title: Text(
              '删除一级标签「${tag.name}」？',
              style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: c.text),
            ),
            content: Text(
              '它下面还有 ${children.length} 个二级标签，可以一起删除，或先移为一级标签再删除。已记的账不会删除，只移除标签关联。',
              style: TextStyle(fontSize: 12, color: c.text2, height: 1.5),
            ),
            actions: [
              TextButton(
                key: const ValueKey('tag-delete-cancel'),
                onPressed: () => Navigator.of(ctx).pop(),
                child: Text('取消', style: TextStyle(color: c.text2)),
              ),
              TextButton(
                key: const ValueKey('tag-delete-promote'),
                onPressed: () => Navigator.of(ctx).pop(TagDeleteAction.promoteChildren),
                child: Text(
                  '移走二级再删',
                  style: TextStyle(color: c.pInk, fontWeight: FontWeight.w800),
                ),
              ),
              TextButton(
                key: const ValueKey('tag-delete-cascade'),
                onPressed: () => Navigator.of(ctx).pop(TagDeleteAction.cascade),
                child: Text(
                  '一并删除',
                  style: TextStyle(color: c.dangerInk, fontWeight: FontWeight.w800),
                ),
              ),
            ],
          );
        },
      );
      if (!mounted || picked == null) return;
      action = picked;
    } else {
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) {
          final c = ctx.colors;
          return AlertDialog(
            backgroundColor: c.surface,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
            title: Text(
              '删除标签「${tag.name}」？',
              style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: c.text),
            ),
            content: Text(
              '删除后不可恢复；已记的账不会删除，只移除这个标签的关联。',
              style: TextStyle(fontSize: 12, color: c.text2, height: 1.5),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(false),
                child: Text('取消', style: TextStyle(color: c.text2)),
              ),
              TextButton(
                key: const ValueKey('tag-delete-confirm'),
                onPressed: () => Navigator.of(ctx).pop(true),
                child: Text(
                  '删除',
                  style: TextStyle(color: c.dangerInk, fontWeight: FontWeight.w800),
                ),
              ),
            ],
          );
        },
      );
      if (!mounted || ok != true) return;
    }

    try {
      await ref.read(tagRepositoryProvider).deleteTag(tag.id, childAction: action);
      if (!mounted) return;
      if (children.isNotEmpty && action == TagDeleteAction.cascade) {
        showAppSnack(context, '已删除「${tag.name}」及 ${children.length} 个二级标签');
      } else if (children.isNotEmpty) {
        showAppSnack(context, '已删除「${tag.name}」，${children.length} 个二级标签已移为一级');
      } else {
        showAppSnack(context, '已删除标签「${tag.name}」');
      }
    } catch (e) {
      if (mounted) showAppSnack(context, '删除标签失败：${_err(e)}');
    }
  }

  Future<void> _openTagActions(Tag tag, List<Tag> all) async {
    final children = all.where((t) => t.parentId == tag.id).toList();
    final isTop = tag.parentId == null ||
        !all.any((p) => p.id == tag.parentId);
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
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          tag.name,
                          style: TextStyle(fontSize: 13, fontWeight: FontWeight.w800, color: c.text),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          isTop
                              ? '一级标签${children.isEmpty ? '' : ' · ${children.length} 个二级标签'}'
                              : '二级标签',
                          style: TextStyle(fontSize: 9, fontWeight: FontWeight.w600, color: c.text2),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            _ActionRow(
              icon: Icons.edit_outlined,
              label: '重命名',
              onTap: () => Navigator.of(ctx).pop('rename'),
            ),
            _ActionRow(
              key: const ValueKey('tag-color-menu'),
              icon: Icons.palette_outlined,
              label: '换颜色',
              subtitle: '自定义这个标签的颜色',
              onTap: () => Navigator.of(ctx).pop('color'),
            ),
            if (isTop)
              _ActionRow(
                icon: Icons.add_rounded,
                label: '新建二级标签',
                subtitle: '在这个标签下面再加一个细分标签',
                onTap: () => Navigator.of(ctx).pop('addChild'),
              ),
            if (!isTop)
              _ActionRow(
                key: const ValueKey('tag-move-menu'),
                icon: Icons.drive_file_move_outline,
                label: '移动到…',
                subtitle: '改挂到另一个一级标签下，或移为一级标签',
                onTap: () => Navigator.of(ctx).pop('move'),
              ),
            _ActionRow(
              icon: Icons.delete_outline_rounded,
              label: '删除标签',
              subtitle: children.isEmpty ? '已记的账不受影响' : '可选择一并删除二级标签，或先移走它们',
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
    switch (action) {
      case 'rename':
        await _renameTag(tag);
      case 'color':
        await _changeColor(tag);
      case 'addChild':
        await _createChildTag(tag);
      case 'move':
        await _moveTag(tag, all);
      case 'delete':
        await _deleteTag(tag);
    }
  }

  Future<void> _moveTag(Tag tag, List<Tag> all) async {
    final tops = all.where((t) => t.parentId == null && t.id != tag.id).toList();
    final target = await showCandySheet<int>(
      context,
      builder: (ctx) {
        final c = ctx.colors;
        return ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 420),
          child: ListView(
            shrinkWrap: true,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(4, 0, 4, 8),
                child: Text(
                  '把「${tag.name}」移动到…',
                  style: TextStyle(fontSize: 13, fontWeight: FontWeight.w800, color: c.text),
                ),
              ),
              _ActionRow(
                key: const ValueKey('tag-move-to-top'),
                icon: Icons.vertical_align_top_rounded,
                label: '移为一级标签',
                subtitle: '不再挂在原来的标签下',
                onTap: () => Navigator.of(ctx).pop(0),
              ),
              for (final top in tops)
                _ActionRow(
                  key: ValueKey('tag-move-to-${top.id}'),
                  icon: Icons.drive_file_move_outline,
                  label: top.name,
                  subtitle: '成为「${top.name}」下的二级标签',
                  onTap: () => Navigator.of(ctx).pop(top.id),
                ),
              const SizedBox(height: 4),
              _ActionRow(
                icon: Icons.close_rounded,
                label: '取消',
                onTap: () => Navigator.of(ctx).pop(),
              ),
            ],
          ),
        );
      },
    );
    if (target == null || !mounted) return;
    if (target == 0) {
      await _reparentTag(tag.id, null, null);
    } else {
      Tag? top;
      for (final t in tops) {
        if (t.id == target) {
          top = t;
          break;
        }
      }
      if (top != null) await _reparentTag(tag.id, top.id, top.name);
    }
  }

  Future<void> _reparentTag(int tagId, int? parentId, String? parentName) async {
    try {
      await ref.read(tagRepositoryProvider).reparentTag(id: tagId, parentId: parentId);
      if (!mounted) return;
      if (parentId == null) {
        showAppSnack(context, '已移为一级标签');
      } else {
        setState(() => _collapsed.remove(parentId));
        showAppSnack(context, '已移动到「${parentName ?? ''}」下');
      }
    } catch (e) {
      if (mounted) showAppSnack(context, '移动标签失败：${_err(e)}');
    }
  }

  Future<void> _handleDrop(_TagDragPayload dragged, Tag target) async {
    if (dragged.tagId == target.id) return;
    if (dragged.parentId == target.parentId) {
      await _reorderTag(dragged, target);
      return;
    }
    // 二级标签拖到另一个一级标签上：改挂到这个一级标签下。
    if (dragged.parentId != null && target.parentId == null) {
      await _reparentTag(dragged.tagId, target.id, target.name);
    }
  }

  Future<void> _reorderTag(_TagDragPayload dragged, Tag target) async {
    if (dragged.parentId != target.parentId || dragged.tagId == target.id) return;
    final all = ref.read(tagsProvider).value ?? const <Tag>[];
    final siblings = all.where((t) => t.parentId == target.parentId).toList();
    final ids = siblings.map((t) => t.id).toList();
    final oldIndex = ids.indexOf(dragged.tagId);
    final targetIndex = ids.indexOf(target.id);
    if (oldIndex < 0 || targetIndex < 0 || oldIndex == targetIndex) return;
    ids.removeAt(oldIndex);
    ids.insert(targetIndex.clamp(0, ids.length), dragged.tagId);
    try {
      await ref.read(tagRepositoryProvider).reorderSiblings(
            parentId: target.parentId,
            orderedIds: ids,
          );
    } catch (e) {
      if (mounted) showAppSnack(context, '拖动排序失败：${_err(e)}');
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final async = ref.watch(tagsProvider);
    final all = async.value ?? const <Tag>[];
    final idSet = {for (final t in all) t.id};
    final tops = all
        .where((t) => t.parentId == null || !idSet.contains(t.parentId))
        .toList();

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
                          '标签管理',
                          style: TextStyle(
                            fontSize: 17,
                            fontWeight: FontWeight.w800,
                            color: c.text,
                          ),
                        ),
                      ),
                    ),
                    CandyPillButton(
                      label: '完成',
                      height: 30,
                      onTap: _back,
                    ),
                  ],
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 10, 4),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      '一级标签分组，二级标签平铺在下面；点标签看账单，长按拖动可排序或换组。',
                      style: TextStyle(
                        fontSize: 10,
                        fontWeight: FontWeight.w600,
                        color: c.text2,
                        height: 1.4,
                      ),
                    ),
                  ),
                  if (!async.hasError) Tooltip(
                    message: '新建一级标签',
                    child: GestureDetector(
                      key: const ValueKey('add-top-tag'),
                      behavior: HitTestBehavior.opaque,
                      onTap: _createTopTag,
                      // 视觉 30dp，点击区域 42dp。
                      child: Padding(
                        padding: const EdgeInsets.all(6),
                        child: Container(
                          width: 30,
                          height: 30,
                          decoration: BoxDecoration(
                            color: c.primarySoft,
                            shape: BoxShape.circle,
                          ),
                          child: Icon(Icons.add_rounded, size: 18, color: c.text),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            Expanded(
              child: async.hasError
                  ? LoadFailure(
                      message: '标签加载失败',
                      onRetry: () => ref.invalidate(tagsProvider),
                    )
                  : async.isLoading && all.isEmpty
                  ? Center(
                      child: SizedBox(
                        width: 24,
                        height: 24,
                        child: CircularProgressIndicator(strokeWidth: 2.5, color: c.primary),
                      ),
                    )
                  : ListView(
                      padding: const EdgeInsets.fromLTRB(14, 2, 14, 20),
                      children: [
                        if (tops.isEmpty)
                          Container(
                            padding: const EdgeInsets.symmetric(vertical: 36, horizontal: 16),
                            decoration: BoxDecoration(
                              color: c.surface,
                              borderRadius: BorderRadius.circular(18),
                              border: Border.all(color: c.border),
                            ),
                            child: Text(
                              '还没有标签，点下面新建一个\n比如「餐饮」，再在下面加二级「奶茶」',
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                fontSize: 10.5,
                                fontWeight: FontWeight.w600,
                                color: c.text2,
                                height: 1.6,
                              ),
                            ),
                          )
                        else
                          for (final top in tops)
                            _buildTopCard(
                              context,
                              top,
                              all.where((t) => t.parentId == top.id).toList(),
                            ),
                        const SizedBox(height: 6),
                        GestureDetector(
                          key: const ValueKey('add-top-tag-button'),
                          behavior: HitTestBehavior.opaque,
                          onTap: _createTopTag,
                          child: Container(
                            height: 40,
                            decoration: BoxDecoration(
                              color: c.pTint,
                              borderRadius: BorderRadius.circular(12),
                              border: Border.all(color: c.pLine),
                            ),
                            child: Center(
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(Icons.add_rounded, size: 16, color: c.pInk),
                                  const SizedBox(width: 3),
                                  Text(
                                    '新建一级标签',
                                    style: TextStyle(
                                      fontSize: 12,
                                      fontWeight: FontWeight.w800,
                                      color: c.pInk,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(height: 8),
                        Text(
                          '点标签看账单和概览 · 「⋯」重命名 / 移动 / 删除\n'
                          '把二级标签拖到另一个一级标签上即可改挂',
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            fontSize: 9.5,
                            fontWeight: FontWeight.w600,
                            color: c.text2,
                            height: 1.45,
                          ),
                        ),
                      ],
                    ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildTopCard(BuildContext context, Tag top, List<Tag> kids) {
    final c = context.colors;
    final open = !_collapsed.contains(top.id);
    final header = Padding(
      key: ValueKey('tag-row-${top.id}'),
      padding: const EdgeInsets.fromLTRB(2, 0, 2, 0),
      child: SizedBox(
        height: 46,
        child: Row(
          children: [
            GestureDetector(
              key: ValueKey('tag-expand-${top.id}'),
              behavior: HitTestBehavior.opaque,
              onTap: () => setState(() {
                if (!_collapsed.remove(top.id)) _collapsed.add(top.id);
              }),
              child: SizedBox(
                width: 30,
                height: 46,
                child: Icon(
                  open ? Icons.expand_more_rounded : Icons.chevron_right_rounded,
                  size: 20,
                  color: c.text2,
                ),
              ),
            ),
            Container(
              width: 28,
              height: 28,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: tagBackground(c, top.name, selected: true, color: top.color),
                borderRadius: BorderRadius.circular(9),
              ),
              child: Icon(Icons.local_offer_outlined, size: 15, color: tagForeground(c, top.name, color: top.color)),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () => context.push(AppRoutes.tagDetailPath(top.id)),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      tagLabel(top.name, emoji: top.emoji),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w800,
                        color: tagForeground(c, top.name, color: top.color),
                        height: 1.2,
                      ),
                    ),
                    const SizedBox(height: 1),
                    Text(
                      '一级标签 · ${kids.length} 个二级',
                      style: TextStyle(fontSize: 9, fontWeight: FontWeight.w600, color: c.text2, height: 1.2),
                    ),
                  ],
                ),
              ),
            ),
            GestureDetector(
              key: ValueKey('tag-actions-${top.id}'),
              behavior: HitTestBehavior.opaque,
              onTap: () => _openTagActions(top, ref.read(tagsProvider).value ?? const <Tag>[]),
              child: SizedBox(
                width: 36,
                height: 46,
                child: Icon(Icons.more_horiz_rounded, size: 18, color: c.text2),
              ),
            ),
            Icon(Icons.drag_indicator_rounded, size: 14, color: c.text2.withValues(alpha: 0.5)),
          ],
        ),
      ),
    );

    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Container(
        decoration: BoxDecoration(
          color: c.surface,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: c.border),
          boxShadow: c.shadow1,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _wrapDrag(context, top, isTop: true, child: header),
            if (open)
              Padding(
                padding: const EdgeInsets.fromLTRB(8, 0, 8, 8),
                child: LayoutBuilder(
                  builder: (context, constraints) {
                    return Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        for (final child in kids)
                          ConstrainedBox(
                            constraints: BoxConstraints(maxWidth: constraints.maxWidth),
                            child: _wrapDrag(
                              context,
                              child,
                              isTop: false,
                              child: _TagChip(
                                key: ValueKey('tag-row-${child.id}'),
                                tag: child,
                                parentName: top.name,
                                onTap: () => context.push(AppRoutes.tagDetailPath(child.id)),
                                onActions: () => _openTagActions(
                                  child,
                                  ref.read(tagsProvider).value ?? const <Tag>[],
                                ),
                              ),
                            ),
                          ),
                        GestureDetector(
                          key: ValueKey('tag-add-child-${top.id}'),
                          behavior: HitTestBehavior.opaque,
                          onTap: () => _createChildTag(top),
                          child: Container(
                            height: 32,
                            alignment: Alignment.center,
                            padding: const EdgeInsets.symmetric(horizontal: 10),
                            decoration: BoxDecoration(
                              color: c.surface2,
                              borderRadius: BorderRadius.circular(11),
                              border: Border.all(color: c.pLine),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(Icons.add_rounded, size: 13, color: c.pInk),
                                const SizedBox(width: 2),
                                Text(
                                  '添加',
                                  style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w700, color: c.pInk),
                                ),
                              ],
                            ),
                          ),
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

  Widget _wrapDrag(
    BuildContext context,
    Tag tag, {
    required bool isTop,
    required Widget child,
  }) {
    final payload = _TagDragPayload(tagId: tag.id, parentId: isTop ? null : tag.parentId);
    return DragTarget<_TagDragPayload>(
      onWillAcceptWithDetails: (details) {
        final d = details.data;
        if (d.tagId == tag.id) return false;
        if (d.parentId == payload.parentId) return true;
        // 二级标签可以拖到一级标签上（改挂到它下面）。
        return d.parentId != null && payload.parentId == null;
      },
      onAcceptWithDetails: (details) => _handleDrop(details.data, tag),
      builder: (context, candidates, rejected) {
        final hovering = candidates.isNotEmpty;
        final rejectedActive = rejected.isNotEmpty && !hovering;
        final anyDragging = _draggingTagId != null && _draggingTagId != tag.id;
        return LongPressDraggable<_TagDragPayload>(
          data: payload,
          delay: const Duration(milliseconds: 240),
          onDragStarted: () {
            HapticFeedback.selectionClick();
            if (mounted) setState(() => _draggingTagId = tag.id);
          },
          onDragEnd: (_) {
            if (mounted) setState(() => _draggingTagId = null);
          },
          feedback: Material(
            color: Colors.transparent,
            child: DragLiftFeedback(
              radius: 12,
              scale: isTop ? 1.04 : 1.08,
              child: _DragFeedback(tag: tag),
            ),
          ),
          childWhenDragging: Opacity(opacity: 0.28, child: child),
          child: DragTargetShell(
            hovering: hovering,
            rejected: rejectedActive,
            anyDragging: anyDragging,
            radius: 12,
            hoverScale: isTop ? 1.025 : 1.06,
            child: child,
          ),
        );
      },
    );
  }
}

class _TagChip extends StatelessWidget {
  const _TagChip({
    super.key,
    required this.tag,
    required this.onTap,
    required this.onActions,
    this.parentName,
  });

  final Tag tag;
  final String? parentName;
  final VoidCallback onTap;
  final VoidCallback onActions;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return TagPill(
      name: tag.name,
      parentName: parentName,
      emoji: tag.emoji,
      color: tag.color,
      compact: false,
      onTap: onTap,
      trailing: GestureDetector(
        key: ValueKey('tag-actions-${tag.id}'),
        behavior: HitTestBehavior.opaque,
        onTap: onActions,
        child: SizedBox(
          width: 24,
          height: 32,
          child: Icon(Icons.more_horiz_rounded, size: 15, color: tagForeground(c, tag.name, color: tag.color)),
        ),
      ),
    );
  }
}

class _DragFeedback extends StatelessWidget {
  const _DragFeedback({required this.tag});

  final Tag tag;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: Colors.transparent,
      child: TagPill(name: tag.name, emoji: tag.emoji, color: tag.color, selected: true, compact: true),
    );
  }
}

class _ActionRow extends StatelessWidget {
  const _ActionRow({
    super.key,
    required this.icon,
    required this.label,
    this.subtitle,
    this.danger = false,
    this.onTap,
  });

  final IconData icon;
  final String label;
  final String? subtitle;
  final bool danger;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final fg = danger ? c.dangerInk : c.text;
    final enabled = onTap != null;
    return Opacity(
      opacity: enabled ? 1 : 0.45,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(12),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 10),
          child: Row(
            children: [
              Container(
                width: 30,
                height: 30,
                decoration: BoxDecoration(
                  color: danger ? c.dangerTint : c.surface2,
                  borderRadius: BorderRadius.circular(9),
                ),
                child: Icon(icon, size: 17, color: fg),
              ),
              const SizedBox(width: 9),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      label,
                      style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w800, color: fg),
                    ),
                    if (subtitle != null) ...[
                      const SizedBox(height: 1),
                      Text(
                        subtitle!,
                        style: TextStyle(fontSize: 9.5, fontWeight: FontWeight.w600, color: c.text2),
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
