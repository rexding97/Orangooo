import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/services/image_picker_service.dart';
import '../../core/theme/app_colors.dart';
import '../../data/providers.dart';
import '../add_bill/widgets/image_order_grid.dart';
import '../../core/theme/app_tints.dart';
import '../../core/utils/format.dart';
import '../../data/repositories/journal_store.dart';
import '../ledgers/ledger_writable.dart';

class JournalEditor extends ConsumerStatefulWidget {
  const JournalEditor({super.key, required this.day, required this.daily, this.note});

  final DateTime day;
  final bool daily;
  final JournalNote? note;

  @override
  ConsumerState<JournalEditor> createState() => _JournalEditorState();
}

class _JournalEditorState extends ConsumerState<JournalEditor> {
  late final _store = ref.read(journalStoreProvider);
  late DateTime _day = widget.day;
  late final _text = TextEditingController(text: widget.note?.text);
  late String _mood = widget.note?.mood ?? '';
  late final _photos = [
    for (final path in widget.note?.photos ?? const <String>[]) DraftImage.picked(path),
  ];
  List<String> get _paths => [for (final photo in _photos) photo.pickedPath!];
  bool _picking = false;
  bool _saving = false;
  String? _error;

  bool get _changed => _text.text != (widget.note?.text ?? '') ||
      _mood != (widget.note?.mood ?? '') ||
      !listEquals(_paths, widget.note?.photos ?? const []);

  Future<void> _addPhotos() async {
    if (_picking || _saving) return;
    FocusScope.of(context).unfocus();
    setState(() => _picking = true);
    try {
      final room = JournalNote.maxPhotos - _photos.length;
      final picked = await ref.read(imagePickerServiceProvider).pickMultiple(limit: room);
      if (!mounted) return;
      _photos.addAll(picked.take(room).map((file) => DraftImage.picked(file.path)));
    } catch (_) {
      if (mounted) _error = '照片没能打开，请重新选择。';
    } finally {
      if (mounted) setState(() => _picking = false);
    }
  }

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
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
        title: const Text('删除这篇手账？'),
        content: const Text('删除后无法恢复。当天的账单、账单图片和其他手账都会保留。'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialog), child: const Text('取消')),
          TextButton(onPressed: () => Navigator.pop(dialog, true), child: const Text('确认删除')),
        ],
      ),
    );
    if (confirmed == true && mounted) await _save(delete: true);
  }

  Future<void> _save({bool delete = false}) async {
    if (_saving || ref.read(ledgerReadOnlyReasonProvider) != null) return;
    if (!delete && _text.text.trim().isEmpty && _mood.isEmpty && _photos.isEmpty) {
      setState(() => _error = '写点文字、选个心情或添加照片。');
      return;
    }
    setState(() => _saving = true);
    try {
      final store = ref.read(journalStoreProvider);
      if (store == null || !identical(_store, store)) throw JournalConflict();
      if (delete) {
        await store.deleteJournalNote(widget.note!);
      } else {
        await store.saveJournalNote(
          day: _day, text: _text.text, mood: _mood, previous: widget.note,
          daily: widget.daily, photos: _paths,
        );
      }
      if (!mounted) return;
      ref.invalidate(journalMonthProvider(monthRange(_day).$1));
      Navigator.pop(context, _day);
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _error = error is JournalConflict
            ? '这篇手账已经变了。请先复制文字，返回时光重新打开。'
            : delete ? '未能删除，请稍后重试。' : '未能保存，请检查照片和本机存储空间后重试。';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final reason = _store == null || !identical(ref.watch(journalStoreProvider), _store)
        ? '账本已切换，请返回时光重新打开。'
        : ref.watch(ledgerReadOnlyReasonProvider);
    final enabled = !_saving && !_picking && reason == null;
    return PopScope<DateTime>(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _close();
      },
      child: Scaffold(
        backgroundColor: c.bg,
        appBar: AppBar(
          backgroundColor: c.bg,
          leading: BackButton(onPressed: _close),
          title: Text(widget.daily ? '每日手账' : widget.note == null ? '写一篇' : '独立手账'),
          actions: [
            if (widget.note != null && enabled)
              IconButton(onPressed: _delete, tooltip: '删除手账', icon: const Icon(Icons.delete_outline)),
          ],
        ),
        body: SafeArea(
          child: ListView(
            keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
            padding: const EdgeInsets.fromLTRB(20, 8, 20, 24),
            children: [
              if (!widget.daily && widget.note == null)
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton.icon(
                    onPressed: enabled ? _pickDay : null,
                    style: TextButton.styleFrom(foregroundColor: c.pInk),
                    icon: const Icon(Icons.calendar_today_outlined, size: 18),
                    label: Text(fullDateLabel(_day)),
                  ),
                )
              else
                Text(fullDateLabel(_day), style: TextStyle(
                  fontSize: 17, fontWeight: FontWeight.w700, color: c.pInk,
                )),
              const SizedBox(height: 18),
              TextField(
                key: const ValueKey('journal-text'),
                controller: _text,
                readOnly: !enabled,
                minLines: 5, maxLines: 14,
                maxLength: 5000,
                style: TextStyle(color: c.text, height: 1.6),
                decoration: InputDecoration(
                  hintText: '这一天，有什么想留下的？',
                  filled: true, fillColor: c.surface,
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(20), borderSide: BorderSide.none,
                  ),
                ),
              ),
              const SizedBox(height: 8),
              if (_photos.isEmpty && reason == null)
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton.icon(
                    onPressed: enabled ? _addPhotos : null,
                    style: TextButton.styleFrom(foregroundColor: c.pInk),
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
                    maxImages: JournalNote.maxPhotos,
                    columns: 3,
                    onReorder: (from, to) => setState(() {
                      final photo = _photos.removeAt(from);
                      _photos.insert(to.clamp(0, _photos.length), photo);
                    }),
                    onRemove: (i) => setState(() => _photos.removeAt(i)),
                    onAdd: _addPhotos,
                  ),
                ),
              const SizedBox(height: 12),
              Text('心情', style: TextStyle(color: c.text, fontWeight: FontWeight.w700)),
              Wrap(
                spacing: 8,
                children: [
                  for (final mood in ['开心', '平静', '期待', '疲惫', '低落'])
                    ChoiceChip(
                      label: Text(mood),
                      selected: _mood == mood,
                      selectedColor: c.pTint,
                      onSelected: !enabled ? null : (selected) =>
                          setState(() => _mood = selected ? mood : ''),
                    ),
                ],
              ),
              const SizedBox(height: 20),
              Text('仅保存在这台设备的当前账本中，不会共享给家人，也不随账本备份。',
                  style: TextStyle(color: c.text2, height: 1.5)),
              const SizedBox(height: 14),
              if (reason != null || _error != null)
                Semantics(liveRegion: true, child: Text(reason ?? _error!, style: TextStyle(color: c.danger))),
              FilledButton(
                onPressed: enabled ? _save : null,
                style: FilledButton.styleFrom(minimumSize: const Size(0, 50)),
                child: Text(_saving ? '正在保存…' : '保存到本机'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
