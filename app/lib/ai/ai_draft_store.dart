import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../data/ledgers/ledger_storage.dart' show aiDraftsFolder;

/// 还没确认的识别结果，连同截图存在本机，重启 App 也不丢。
///
/// 每次识别一个文件夹：`ai_drafts/<key>/draft.json` 加上原图。
class AiDraftStore {
  AiDraftStore(Directory rootDir) : _dir = Directory(p.join(rootDir.path, aiDraftsFolder));

  final Directory _dir;

  Directory _of(String key) => Directory(p.join(_dir.path, key));
  File _json(String key) => File(p.join(_of(key).path, 'draft.json'));

  /// 选图得到的是临时文件，系统会清掉，要另存一份。返回存好的路径，顺序不变。
  Future<List<String>> keepImages(String key, List<String> paths) => addImages(key, 0, paths);

  /// 整批复制完成后再移入草稿。失败时只清理本次新增的文件。
  Future<List<String>> addImages(String key, int from, List<String> paths) async {
    final dir = await _of(key).create(recursive: true);
    final kept = <String>[];
    final parts = <({File file, String dest})>[];
    final copied = <File>[];
    Directory? staging;
    try {
      for (final (i, path) in paths.indexed) {
        final ext = p.extension(path).toLowerCase();
        final name = '${from + i}${ext.length > 5 ? '' : ext}';
        final target = p.join(dir.path, name);
        if (from == 0 && p.equals(p.dirname(path), dir.path)) {
          if (!await File(path).exists()) throw FileSystemException('草稿图片不存在', path);
          kept.add(path);
          continue;
        }
        // 同一文件系统上的独立目录。若进程中断，启动时按未完成草稿清理。
        staging ??= await _dir.createTemp('.copy-');
        final part = await File(path).copy(p.join(staging.path, name));
        // 上次中断或重试时同号图片可能已经存在，不能覆盖旧清单中的图。
        final dest = await File(target).exists()
            ? p.join(dir.path, '${p.basename(staging.path)}-$name')
            : target;
        parts.add((file: part, dest: dest));
        kept.add(dest);
      }
      for (final part in parts) {
        copied.add(await part.file.rename(part.dest));
      }
      return kept;
    } catch (_) {
      for (final file in copied) {
        try {
          await file.delete();
        } on FileSystemException {
          // 清理失败也要保留原始复制错误。
        }
      }
      rethrow;
    } finally {
      if (staging != null) {
        try {
          await staging.delete(recursive: true);
        } on FileSystemException {
          // 整个草稿删除时还会一起清理。
        }
      }
    }
  }

  /// 只去掉草稿，截图留着；撤销时重新 [write]，不撤销的下次 [readAll] 会清掉。
  void forgetDraft(String key) {
    final file = _json(key);
    if (file.existsSync()) file.deleteSync();
  }

  /// 先写临时文件再改名，写到一半被关掉也不会留下坏文件。
  void write(String key, Map<String, dynamic> json) {
    final file = _json(key);
    File('${file.path}.tmp')
      ..writeAsStringSync(jsonEncode(json), flush: true)
      ..renameSync(file.path);
  }

  void delete(String key) {
    final dir = _of(key);
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  }

  /// 按识别的先后读出来；没存完整的（图存到一半被关掉）顺手清掉。
  List<({String key, Map<String, dynamic> json})> readAll() {
    if (!_dir.existsSync()) return const [];
    final out = <({String key, Map<String, dynamic> json})>[];
    final dirs = _dir.listSync(followLinks: false).whereType<Directory>().toList()
      ..sort((a, b) => a.path.compareTo(b.path));
    for (final dir in dirs) {
      final key = p.basename(dir.path);
      try {
        if (!_json(key).existsSync()) {
          dir.deleteSync(recursive: true);
          continue;
        }
        out.add((
          key: key,
          json: jsonDecode(_json(key).readAsStringSync()) as Map<String, dynamic>,
        ));
      } catch (_) {
        // 读不出来的留在原处，不影响其他的。
      }
    }
    return out;
  }

  String imagePath(String key, String name) => p.join(_of(key).path, name);
}
