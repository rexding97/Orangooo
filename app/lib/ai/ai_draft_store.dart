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
  Future<List<String>> keepImages(String key, List<String> paths) async {
    final dir = await _of(key).create(recursive: true);
    final kept = <String>[];
    for (final (i, path) in paths.indexed) {
      final ext = p.extension(path).toLowerCase();
      final target = p.join(dir.path, '$i${ext.length > 5 ? '' : ext}');
      if (!p.equals(path, target)) await File(path).copy(target);
      kept.add(target);
    }
    return kept;
  }

  /// 已经存好的一次识别再加几张图，接着编号。
  Future<List<String>> addImages(String key, int from, List<String> paths) async {
    final dir = await _of(key).create(recursive: true);
    return [
      for (final (i, path) in paths.indexed)
        (await File(path).copy(
          p.join(dir.path, '${from + i}${p.extension(path).length > 5 ? '' : p.extension(path).toLowerCase()}'),
        )).path,
    ];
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
    final dirs = _dir.listSync().whereType<Directory>().toList()
      ..sort((a, b) => a.path.compareTo(b.path));
    for (final dir in dirs) {
      final key = p.basename(dir.path);
      if (!_json(key).existsSync()) {
        dir.deleteSync(recursive: true);
        continue;
      }
      try {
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
