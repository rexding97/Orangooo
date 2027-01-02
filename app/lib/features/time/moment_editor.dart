import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../ai/photo_vision.dart';
import '../../core/services/image_picker_service.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_tints.dart';
import '../../core/utils/format.dart';
import '../../data/database/app_database.dart';
import '../../data/database/tables.dart';
import '../../data/providers.dart';
import '../../data/repositories/edit_conflict.dart';
import '../../data/repositories/moment_repository.dart';
import '../add_bill/widgets/image_order_grid.dart';
import '../attachments/attachment_images.dart';
import '../ledgers/ledger_writable.dart';
import 'journal_widgets.dart';

final momentRepositoryProvider = Provider<MomentRepository>(
  (ref) => MomentRepository(ref.watch(appDatabaseProvider)),
);

/// 存好的一条落在哪一天、放进了时光还是收藏，时光页据此翻到对应的地方。
typedef MomentSaved = ({DateTime day, String kind});

/// 写一条时光或收一条收藏：文字、照片、心情至少一样。存进当前账本，账本成员都能看到。
class MomentEditor extends ConsumerStatefulWidget {
  const MomentEditor({
    super.key, required this.day, this.moment, this.initialImages = const [],
    this.kind = MomentRepository.note,
  });

  /// 新写时先选中时光还是收藏，页面上还能换。改已有的不能换。
  final String kind;

  /// 新写时默认记在这一天。
  final DateTime day;
  final MomentWithImages? moment;

  /// 新写时先带上的照片（本机文件路径），比如图记里选的不是账单的图。超出上限的不带。
  final List<String> initialImages;

  @override
  ConsumerState<MomentEditor> createState() => _MomentEditorState();
}

class _MomentEditorState extends ConsumerState<MomentEditor> {
  // 打开时是哪本账就只写那本；中途切了账本不能把这一条写到别的账本里。
  late final _repo = ref.read(momentRepositoryProvider);
  late DateTime _day = DateUtils.dateOnly(widget.moment?.moment.occurredAt ?? widget.day);
  late final _title = TextEditingController(text: widget.moment?.moment.title);
  late final _body = TextEditingController(text: widget.moment?.moment.body);
  late String _mood = widget.moment?.moment.mood ?? '';
  late String _kind = widget.moment?.moment.kind ?? widget.kind;

  bool get _collecting => _kind == MomentRepository.collect;
  late final _photos = [
    for (final image in widget.moment?.images ?? const []) DraftImage.existing(image),
    for (final path in widget.initialImages.take(MomentRepository.maxImages)) DraftImage.picked(path),
  ];
  // 带着照片进来的，什么都没写就返回也要问一句。
  late bool _photosChanged = widget.initialImages.isNotEmpty;
  bool _picking = false;
  bool _saving = false;
  String? _error;

  Moment? get _original => widget.moment?.moment;

  bool get _changed =>
      _title.text != (_original?.title ?? '') ||
      _body.text != (_original?.body ?? '') ||
      _mood != (_original?.mood ?? '') ||
      _photosChanged ||
      (_original != null && _day != DateUtils.dateOnly(_original!.occurredAt));

  @override
  void dispose() {
    _title.dispose();
    _body.dispose();
    super.dispose();
  }

  Future<void> _addPhotos() async {
    if (_picking || _saving) return;
    FocusScope.of(context).unfocus();
    setState(() => _picking = true);
    try {
      final room = MomentRepository.maxImages - _photos.length;
      final picked = await ref.read(imagePickerServiceProvider).pickMultiple(limit: room);
      if (!mounted || picked.isEmpty) return;
      _photos.addAll(picked.take(room).map((file) => DraftImage.picked(file.path)));
      _photosChanged = true;
    } catch (_) {
      if (mounted) _error = '照片没能打开，请重新选择。';
    } finally {
      if (mounted) setState(() => _picking = false);
    }
  }

  Future<void> _close() async {
    if (_saving) return;
    if (_changed) {
      final discard = await showDialog<bool>(
        context: context,
        builder: (dialog) => AlertDialog(
          title: const Text('放弃这次修改？'),
          content: const Text('还没保存的内容会丢失。'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(dialog), child: const Text('继续写')),
            TextButton(onPressed: () => Navigator.pop(dialog, true), child: const Text('放弃修改')),
          ],
        ),
      );
      if (discard != true || !mounted) return;
    }
    Navigator.pop(context);
  }

  Future<void> _pickDay() async {
    final picked = await showDatePicker(
      context: context,
      initialDate: _day,
      firstDate: DateTime(1900),
      lastDate: DateTime.now(),
    );
    if (mounted && picked != null) setState(() => _day = picked);
  }

  Future<void> _delete() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: const Text('删除这条时光？'),
        content: const Text('账本成员那边也会一起删除。当天的账单和账单图片都会保留。'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialog), child: const Text('取消')),
          TextButton(onPressed: () => Navigator.pop(dialog, true), child: const Text('确认删除')),
        ],
      ),
    );
    if (confirmed == true && mounted) await _save(delete: true);
  }

  /// 保留原来的时刻，只换日期；新写的落在当天此刻，同一天的几条才有先后。
  DateTime get _occurredAt {
    final at = _original?.occurredAt ?? DateTime.now();
    return DateTime(_day.year, _day.month, _day.day, at.hour, at.minute, at.second);
  }

  Future<void> _save({bool delete = false}) async {
    if (_saving || ref.read(ledgerReadOnlyReasonProvider) != null) return;
    if (!delete && _title.text.trim().isEmpty && _body.text.trim().isEmpty && _mood.isEmpty && _photos.isEmpty) {
      setState(() => _error = '写点文字、选个心情或添加照片。');
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      if (!identical(ref.read(momentRepositoryProvider), _repo)) throw const EditConflict('账本');
      final db = _repo.db;
      final media = ref.read(mediaStoreProvider);
      final images = ref.read(attachmentRepositoryProvider);
      final vision = ref.read(photoVisionProvider);
      final existing = widget.moment;
      if (delete) {
        await _repo.deleteMoment(existing!.moment.id, expected: existing);
      } else {
        // 图片文件先存进图库，再在一个事务里写记录和图片关联。
        final imported = await importDraftImages(mediaStore: media, drafts: _photos, kind: 'moment');
        final members = ref.read(membersProvider).value ?? const <Member>[];
        final ledger = await ref.read(ledgerRepositoryProvider).getDefaultLedger();
        await db.transaction(() async {
          if (existing == null) {
            // 新写的没有旧图，导入的顺序就是草稿的顺序。
            await _repo.createMoment(
              ledgerId: ledger.id,
              memberId: (members.where((m) => m.isDefault).firstOrNull ?? members.firstOrNull)?.id,
              occurredAt: _occurredAt,
              title: _title.text,
              body: _body.text,
              mood: _collecting ? '' : _mood,
              kind: _kind,
              images: imported,
            );
            return;
          }
          await _repo.updateMoment(
            id: existing.moment.id,
            expected: existing,
            occurredAt: _occurredAt,
            title: _title.text,
            body: _body.text,
            mood: _mood,
            imageCount: _photos.length,
          );
          await syncDraftAttachments(
            repo: images,
            mediaStore: media,
            ownerType: AttachmentOwnerType.moment,
            ownerId: existing.moment.id,
            originals: existing.images,
            drafts: _photos,
            kind: 'moment',
            imported: imported,
          );
        });
        // 存好了再在后台看照片，不让保存等它。看完时光页会自己换上贴纸。
        for (final image in imported) {
          unawaited(vision.analyze(media.originalFile(image.originalPath), image.sha256));
        }
      }
      if (!mounted) return;
      Navigator.pop<MomentSaved>(context, (day: _day, kind: _kind));
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _error = error is EditConflict
            ? '${error.message}。请先复制文字，返回时光重新打开。'
            : delete
            ? '未能删除，请稍后重试。'
            : '未能保存，请检查照片和存储空间后重试。';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final reason = !identical(ref.watch(momentRepositoryProvider), _repo)
        ? '账本已切换，请返回时光重新打开。'
        : ref.watch(ledgerReadOnlyReasonProvider);
    final enabled = !_saving && !_picking && reason == null;
    return PopScope<MomentSaved>(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _close();
      },
      child: Scaffold(
        backgroundColor: c.bg,
        appBar: AppBar(
          backgroundColor: c.bg,
          leading: BackButton(onPressed: _close),
          title: Text(widget.moment == null ? (_collecting ? '收一条' : '写一篇') : (_collecting ? '修改收藏' : '修改时光')),
          actions: [
            if (widget.moment != null && enabled)
              IconButton(onPressed: _delete, tooltip: '删除这条时光', icon: const Icon(Icons.delete_outline)),
            // 键盘弹起时底部的保存按钮在屏幕外，右上角这个一直看得到。
            TextButton(
              key: const ValueKey('moment-save-top'),
              onPressed: enabled ? _save : null,
              style: TextButton.styleFrom(foregroundColor: c.pInk),
              child: const Text('保存'),
            ),
            const SizedBox(width: 4),
          ],
        ),
        body: SafeArea(
          child: ListView(
            keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
            children: [
              if (widget.moment == null)
                Padding(
                  padding: const EdgeInsets.only(bottom: 16),
                  child: Row(
                    children: [
                      for (final (kind, label) in const [
                        (MomentRepository.note, '写进时光'),
                        (MomentRepository.collect, '放进收藏'),
                      ])
                        Padding(
                          padding: const EdgeInsets.only(right: 8),
                          child: ChoiceChip(
                            key: ValueKey('moment-kind-$kind'),
                            label: Text(label),
                            selected: _kind == kind,
                            selectedColor: c.pTint2,
                            onSelected: !enabled ? null : (_) => setState(() => _kind = kind),
                          ),
                        ),
                    ],
                  ),
                ),
              // 整页就是一张方格纸，标题和正文直接写在纸上。
              Stack(
                clipBehavior: Clip.none,
                alignment: Alignment.topCenter,
                children: [
                  PaperPage(
                    padding: const EdgeInsets.fromLTRB(16, 20, 16, 16),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Align(
                          alignment: Alignment.centerLeft,
                          child: Material(
                            color: c.pTint,
                            borderRadius: BorderRadius.circular(999),
                            child: InkWell(
                              borderRadius: BorderRadius.circular(999),
                              onTap: enabled ? _pickDay : null,
                              child: Padding(
                                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(Icons.calendar_today_rounded, size: 15, color: c.pInk),
                                    const SizedBox(width: 6),
                                    Flexible(
                                      child: Text(fullDateLabel(_day), style: TextStyle(
                                        color: c.pInk, fontWeight: FontWeight.w800, fontSize: 13.5,
                                      )),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ),
                        TextField(
                          key: const ValueKey('moment-title'),
                          controller: _title,
                          readOnly: !enabled,
                          maxLength: 40,
                          style: TextStyle(color: c.text, fontSize: 19, fontWeight: FontWeight.w900),
                          decoration: InputDecoration(
                            hintText: _collecting ? '这是什么（比如：成都三日攻略）' : '标题（可以不写）',
                            hintStyle: TextStyle(color: c.text2.withValues(alpha: 0.55), fontWeight: FontWeight.w700),
                            counterText: '',
                            border: InputBorder.none,
                            contentPadding: const EdgeInsets.only(top: 14, bottom: 8),
                            isDense: true,
                          ),
                        ),
                        DashedRule(color: c.pLine),
                        TextField(
                          key: const ValueKey('moment-body'),
                          controller: _body,
                          readOnly: !enabled,
                          minLines: 6, maxLines: 16,
                          maxLength: MomentRepository.maxBody,
                          style: TextStyle(color: c.text, fontSize: 15.5, height: 1.7),
                          decoration: InputDecoration(
                            hintText: _collecting ? '记下要点、出处或者当时的想法' : '这一天，有什么想留下的？',
                            hintStyle: TextStyle(color: c.text2.withValues(alpha: 0.55)),
                            border: InputBorder.none,
                            contentPadding: const EdgeInsets.only(top: 10),
                            isDense: true,
                          ),
                        ),
                        const SizedBox(height: 4),
                        if (_photos.isEmpty && reason == null)
                          Align(
                            alignment: Alignment.centerLeft,
                            child: TextButton.icon(
                              onPressed: enabled ? _addPhotos : null,
                              style: TextButton.styleFrom(
                                foregroundColor: c.pInk,
                                padding: const EdgeInsets.symmetric(horizontal: 4),
                              ),
                              icon: const Icon(Icons.add_photo_alternate_outlined),
                              label: const Text('添加照片'),
                            ),
                          )
                        else if (_photos.isNotEmpty)
                          AbsorbPointer(
                            absorbing: !enabled,
                            child: ImageReorderGrid(
                              images: _photos,
                              mediaStore: ref.watch(mediaStoreProvider),
                              maxImages: MomentRepository.maxImages,
                              columns: 3,
                              onReorder: (from, to) => setState(() {
                                final photo = _photos.removeAt(from);
                                _photos.insert(to.clamp(0, _photos.length), photo);
                                _photosChanged = true;
                              }),
                              onRemove: (i) => setState(() {
                                _photos.removeAt(i);
                                _photosChanged = true;
                              }),
                              onAdd: _addPhotos,
                            ),
                          ),
                        if (_photos.length > 1)
                          Padding(
                            padding: const EdgeInsets.only(top: 6),
                            child: Text('第一张会贴在最上面，长按可以调整顺序。',
                                style: TextStyle(color: c.text2, fontSize: 12)),
                          ),
                        if (!_collecting) ...[
                        const SizedBox(height: 14),
                        DashedRule(color: c.pLine),
                        const SizedBox(height: 12),
                        Text('贴一张心情', style: TextStyle(color: c.text2, fontSize: 12.5, fontWeight: FontWeight.w700)),
                        const SizedBox(height: 10),
                        Wrap(
                          spacing: 10,
                          runSpacing: 12,
                          children: [
                            for (final mood in const ['开心', '平静', '期待', '疲惫', '低落'])
                              Semantics(
                                button: true,
                                selected: _mood == mood,
                                child: GestureDetector(
                                  behavior: HitTestBehavior.opaque,
                                  onTap: !enabled ? null : () => setState(() => _mood = _mood == mood ? '' : mood),
                                  // 没选中的淡一些，像还没撕下来的贴纸。
                                  child: AnimatedOpacity(
                                    duration: const Duration(milliseconds: 120),
                                    opacity: _mood == mood ? 1 : 0.45,
                                    child: MoodSticker(mood),
                                  ),
                                ),
                              ),
                          ],
                        ),
                        ],
                      ],
                    ),
                  ),
                  Positioned(top: -8, child: IgnorePointer(child: WashiTape(color: c.candy1))),
                ],
              ),
              const SizedBox(height: 20),
              Text('保存在当前账本里，和账单一样同步、备份，账本成员都能看到。',
                  style: TextStyle(color: c.text2, height: 1.5)),
              const SizedBox(height: 14),
              if (reason != null || _error != null)
                Semantics(liveRegion: true, child: Text(reason ?? _error!, style: TextStyle(color: c.danger))),
              FilledButton(
                key: const ValueKey('moment-save'),
                onPressed: enabled ? _save : null,
                style: FilledButton.styleFrom(minimumSize: const Size(0, 50)),
                child: Text(_saving ? '正在保存…' : '保存'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
