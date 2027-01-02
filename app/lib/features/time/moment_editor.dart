import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../ai/photo_vision.dart';
import '../../core/services/image_picker_service.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_tints.dart';
import '../../core/utils/format.dart';
import '../../data/database/app_database.dart';
import '../../data/database/tables.dart';
import '../../data/media/media_store.dart';
import '../../data/providers.dart';
import '../../data/repositories/attachment_repository.dart';
import '../../data/repositories/edit_conflict.dart';
import '../../data/repositories/moment_repository.dart';
import '../add_bill/widgets/image_order_grid.dart';
import '../attachments/attachment_images.dart';
import '../image_viewer/fullscreen_image_viewer.dart';
import '../ledgers/ledger_writable.dart';
import 'journal_widgets.dart';
import 'photo_editor_page.dart';
import 'sticker_store.dart';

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

/// 写的时候一张照片在时光里会是什么样。点「保存」才落下来。
class _Look {
  PhotoInsight? insight;

  /// 改过的贴纸：以前存下的，或这次刚改、还没存的（[stickerChanged]）。
  EditedSticker? edited;
  bool stickerChanged = false;

  /// 这次选了显示照片还是贴纸；没选过是 null。
  bool? asPhoto;

  /// 正在识别；没有识别组件时一直是 null。
  Future<void>? running;

  File? get sticker => edited?.sticker ?? insight?.sticker;
}

class _MomentEditorState extends ConsumerState<MomentEditor> {
  final _looks = Map<DraftImage, _Look>.identity();

  /// 编辑照片的中间文件，离开这一页就清掉。
  Directory? _workDir;
  String? _notice;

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
  void initState() {
    super.initState();
    _photos.forEach(_look);
  }

  @override
  void dispose() {
    _title.dispose();
    _body.dispose();
    unawaited(_workDir?.delete(recursive: true).then((_) {}, onError: (Object _) {}));
    super.dispose();
  }

  /// 照片一加进来就识别，保存前就能看到抠得对不对。
  void _look(DraftImage photo) {
    final look = _looks[photo] ??= _Look();
    void done() {
      look.running = null;
      if (mounted) setState(() {});
    }

    // 识别只是锦上添花，出什么错都照常显示照片、照常能保存。
    look.running = _recognize(photo, look).then((_) => done(), onError: (Object _) => done());
  }

  Future<void> _recognize(DraftImage photo, _Look look) async {
    final vision = ref.read(photoVisionProvider);
    final media = ref.read(mediaStoreProvider);
    final store = ref.read(stickerStoreProvider);
    if (!await vision.available) return;
    final existing = photo.existing;
    // 按存进账本后的内容认，保存后直接用这次的结果。
    final sha = existing?.sha256 ?? await media.storedSha256(photo.pickedPath!);
    if (sha == null) return;
    if (!look.stickerChanged) look.edited = await store.read(sha);
    look.insight = await vision.analyze(_fileOf(photo, media), sha);
    if (mounted) look.asPhoto ??= ref.read(keepPhotoProvider).contains(sha) ? true : null;
  }

  File _fileOf(DraftImage photo, MediaStore media) =>
      photo.existing == null ? File(photo.pickedPath!) : media.originalFile(photo.existing!.originalPath);

  Future<void> _openPhoto(int index) async {
    final photo = _photos[index];
    final media = ref.read(mediaStoreProvider);
    final file = _fileOf(photo, media);
    if (!file.existsSync()) {
      // 别的手机同步来的照片，原图还没下载；大图页会去取。
      await openImageViewer(context, attachments: [photo.existing!], mediaStore: media);
      if (mounted) setState(() => _look(photo));
      return;
    }
    FocusScope.of(context).unfocus();
    final look = _looks[photo]!;
    final vision = ref.read(photoVisionProvider);
    await look.running;
    final stickers = await vision.available;
    final work = _workDir ??= await Directory.systemTemp.createTemp('moment-photos-');
    if (!mounted) return;
    final result = await Navigator.push<PhotoEditResult>(context, MaterialPageRoute(
      fullscreenDialog: true,
      builder: (_) => PhotoEditorPage(
        photo: file,
        workDir: work,
        stickers: stickers,
        label: look.insight?.label,
        mask: look.edited?.mask ?? look.insight?.mask,
        sticker: look.sticker,
        style: look.edited?.style ?? ref.read(stickerStyleProvider),
        asPhoto: look.asPhoto ?? false,
      ),
    ));
    if (!mounted || result == null) return;
    final at = _photos.indexOf(photo);
    if (at < 0) return;
    setState(() {
      _photosChanged = true;
      var now = look;
      if (result.photo case final changed?) {
        final next = DraftImage.picked(changed.path);
        _photos[at] = next;
        _looks.remove(photo);
        now = _looks[next] = _Look();
      }
      now.asPhoto = result.asPhoto;
      if (result.sticker case final sticker?) {
        now
          ..edited = sticker
          ..stickerChanged = true;
        ref.read(stickerStyleProvider.notifier).set(sticker.style);
      }
      if (now != look) _look(_photos[at]);
    });
  }

  /// 还在识别就等一等。等出了没见过的贴纸，先停下来让人看一眼，返回 false。
  Future<bool> _reviewed() async {
    final running = [for (final p in _photos) if (_looks[p]?.running != null) _looks[p]!];
    if (running.isEmpty || !await ref.read(photoVisionProvider).available) return true;
    // 识别特别慢或卡住时不拦着保存。
    await Future.wait([for (final look in running) ?look.running])
        .timeout(const Duration(seconds: 10), onTimeout: () => const []);
    return !running.any((look) => look.sticker != null && look.asPhoto != true);
  }

  Future<void> _addPhotos() async {
    if (_picking || _saving) return;
    FocusScope.of(context).unfocus();
    setState(() => _picking = true);
    try {
      final room = MomentRepository.maxImages - _photos.length;
      final picked = await ref.read(imagePickerServiceProvider).pickMultiple(limit: room);
      if (!mounted || picked.isEmpty) return;
      final added = [for (final file in picked.take(room)) DraftImage.picked(file.path)];
      _photos.addAll(added);
      added.forEach(_look);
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
      _notice = null;
    });
    try {
      if (!delete && !await _reviewed()) {
        if (mounted) {
          setState(() {
            _saving = false;
            _notice = '照片抠好了。看一眼合不合适，再点保存。';
          });
        }
        return;
      }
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
        await _keepLooks(imported);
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

  /// 先存贴纸再写记录：贴纸没存下来时整条都不算保存，不会丢掉改好的。
  Future<void> _keepLooks(List<NewAttachment> imported) async {
    final store = ref.read(stickerStoreProvider);
    final keep = ref.read(keepPhotoProvider.notifier);
    var next = 0;
    for (final photo in _photos) {
      final sha = photo.existing?.sha256 ?? imported[next++].sha256;
      final look = _looks[photo];
      if (look == null) continue;
      if (look.stickerChanged) await store.save(sha, look.edited!);
      if (look.asPhoto case final asPhoto?) keep.set(sha, keep: asPhoto);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final reason = !identical(ref.watch(momentRepositoryProvider), _repo)
        ? '账本已切换，请返回时光重新打开。'
        : ref.watch(ledgerReadOnlyReasonProvider);
    final enabled = !_saving && !_picking && reason == null;
    final hasVision = ref.watch(hasVisionProvider);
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
                              onOpen: _openPhoto,
                              stickerOf: (photo) => _looks[photo]?.asPhoto == true ? null : _looks[photo]?.sticker,
                              busyOf: (photo) => hasVision && _looks[photo]?.running != null,
                              onReorder: (from, to) => setState(() {
                                final photo = _photos.removeAt(from);
                                _photos.insert(to.clamp(0, _photos.length), photo);
                                _photosChanged = true;
                              }),
                              onRemove: (i) => setState(() {
                                _looks.remove(_photos.removeAt(i));
                                _photosChanged = true;
                              }),
                              onAdd: _addPhotos,
                            ),
                          ),
                        if (_photos.isNotEmpty)
                          Padding(
                            padding: const EdgeInsets.only(top: 6),
                            child: Text(
                                '${hasVision ? '点照片可以修抠图、改边框、裁剪和调色。' : '点照片可以裁剪和调色。'}'
                                '${_photos.length > 1 ? '第一张会贴在最上面，长按可以调整顺序。' : ''}',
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
              if (_notice != null)
                Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: Semantics(liveRegion: true, child: Text(
                    _notice!, style: TextStyle(color: c.pInk, fontWeight: FontWeight.w700))),
                ),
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
