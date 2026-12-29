import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import '../ledgers/ledger_storage.dart';
import '../providers.dart';

final journalStoreProvider = Provider<JournalStore?>((ref) {
  final uuid = ref.watch(defaultLedgerProvider.select((v) => v.asData?.value?.uuid));
  if (uuid == null || uuid.isEmpty) return null;
  return JournalStore(ref.watch(mediaStoreProvider).rootDir, uuid);
});

final journalMonthProvider = FutureProvider.autoDispose.family<List<JournalNote>, DateTime>(
  (ref, month) async {
    final store = ref.watch(journalStoreProvider);
    if (store == null) return const [];
    return store.readMonth(month);
  },
);

/// 只保存主动写下的内容。账单、退款和原图仍由账本提供。
class JournalNote {
  JournalNote({
    required this.day,
    required this.text,
    required this.mood,
    required this.id,
    required this.photos,
  });

  final DateTime day;
  final String text;
  final String mood;
  final String id;
  final List<String> photos;

  static const maxPhotos = 9;

  bool get daily => id.startsWith('day-');

  static String dailyId(DateTime day) => 'day-${day.day}';

  Map<String, Object> toJson() => {
    'id': id, 'day': day.day, 'text': text, 'mood': mood,
    'photos': photos.map(p.basename).toList(),
  };
}

class JournalConflict implements Exception {}

/// 每个账本独立目录，按自然月读取。写入临时文件成功后才替换上一次保存。
class JournalStore {
  // 覆盖恢复可能复用目录。额外按账本身份隔离，外部提供的标识不直接用作路径。
  JournalStore(Directory root, String uuid)
      : _dir = Directory(p.join(root.path, journalFolder, sha256.convert(utf8.encode(uuid)).toString()));

  final Directory _dir;
  bool _writing = false;

  File _file(DateTime month) => File(p.join(_dir.path, '${month.year}-${month.month}.json'));

  Future<List<JournalNote>> readMonth(DateTime month) async {
    final file = _file(month);
    final String raw;
    try {
      raw = await file.readAsString();
    } on PathNotFoundException {
      return const [];
    }
    final data = jsonDecode(raw) as Map;
    if (data['version'] != 1) throw const FormatException();
    final ids = <String>{};
    final names = <String>{};
    return [
      for (final row in data['notes'] as List)
        _decode(month, row as Map, ids, names),
    ];
  }

  static final _photoName = RegExp(r'^[0-9a-f-]{36}\.photo$');

  JournalNote _decode(DateTime month, Map row, Set<String> ids, Set<String> names) {
    final day = DateTime(month.year, month.month, row['day'] as int);
    final id = row['id'] as String;
    if (day.month != month.month || day.year != month.year || !ids.add(id) ||
        (id.startsWith('day-') && id != JournalNote.dailyId(day))) {
      throw const FormatException();
    }
    final photos = <String>[];
    for (final name in (row['photos'] as List? ?? const []).cast<String>()) {
      if (!_photoName.hasMatch(name) || !names.add(name)) throw const FormatException();
      photos.add(p.join(_dir.path, name));
    }
    return JournalNote(
      day: day, text: row['text'] as String, mood: row['mood'] as String, id: id,
      photos: List.unmodifiable(photos),
    );
  }

  Future<void> saveJournalNote({
    required DateTime day,
    required String text,
    required String mood,
    required JournalNote? previous,
    required bool daily,
    required List<String> photos,
  }) async {
    if (photos.length > JournalNote.maxPhotos) throw ArgumentError('照片太多');
    if (text.trim().isEmpty && mood.isEmpty && photos.isEmpty) throw ArgumentError('手账不能为空');
    if (previous != null && (previous.daily != daily || previous.day != day)) {
      throw JournalConflict();
    }
    final note = JournalNote(
      day: day, text: text.trim(), mood: mood, photos: photos,
      id: previous?.id ?? (daily ? JournalNote.dailyId(day) : const Uuid().v4()),
    );
    await _change(note, previous);
  }

  Future<void> deleteJournalNote(JournalNote note) => _change(note, note, delete: true);

  Future<void> _change(JournalNote note, JournalNote? previous, {bool delete = false}) async {
    if (_writing) throw JournalConflict();
    _writing = true;
    final created = <String>[];
    final retired = <String>[];
    final file = _file(note.day);
    final tmp = File('${file.path}.tmp');
    var committed = false;
    try {
      final notes = [...await readMonth(note.day)];
      final index = notes.indexWhere((n) => n.id == note.id);
      final current = index < 0 ? null : notes[index];
      if (previous?.day != current?.day || previous?.text != current?.text ||
          previous?.mood != current?.mood || !listEquals(previous?.photos, current?.photos)) {
        throw JournalConflict();
      }
      await _dir.create(recursive: true);
      // 选图器给的是临时文件。先复制到独立目录，清单替换前不移除旧照片。
      retired.addAll(current?.photos ?? const []);
      if (delete) {
        notes.removeAt(index);
      } else {
        final paths = <String>[];
        for (final src in note.photos) {
          if (retired.remove(src)) {
            paths.add(src);
            continue;
          }
          final dest = p.join(_dir.path, '${const Uuid().v4()}.photo');
          created.add(dest);
          final copy = await File(src).copy(dest);
          if (await copy.length() == 0) throw const FileSystemException('照片为空');
          paths.add(dest);
        }
        final saved = JournalNote(
          day: note.day, text: note.text, mood: note.mood, id: note.id, photos: paths,
        );
        if (index >= 0) {
          notes[index] = saved;
        } else {
          notes.insert(0, saved);
        }
      }
      await tmp.writeAsString(jsonEncode({'version': 1, 'notes': notes}), flush: true);
      await tmp.rename(file.path);
      committed = true;
    } finally {
      for (final path in committed ? retired : [...created, tmp.path]) {
        try {
          await File(path).delete();
        } on FileSystemException {
          // 清理失败不改变保存结果，删除本机账本时整目录清理。
        }
      }
      _writing = false;
    }
  }
}
