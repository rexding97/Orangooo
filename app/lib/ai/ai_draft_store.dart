import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../data/ledgers/ledger_storage.dart' show aiDraftsFolder, aiDraftsTrashFolder;
import '../data/repositories/models.dart' show recycleBinKeep;

/// 回收站里的一次识别：[key] 是它在回收站里的名字，[json] 和没丢之前的 `draft.json` 一样。
typedef TrashedDraft = ({String key, DateTime at, Map<String, dynamic> json, List<String> images});

/// 还没确认的识别结果，连同截图存在本机，重启 App 也不丢。
///
/// 每次识别一个文件夹：`ai_drafts/<key>/draft.json` 加上原图。
/// 用户不要了的先挪进 `ai_drafts_trash/`，留 [trashKeep] 这么久，期间能原样放回来。
class AiDraftStore {
  AiDraftStore(Directory rootDir)
    : _dir = Directory(p.join(rootDir.path, aiDraftsFolder)),
      _trash = Directory(p.join(rootDir.path, aiDraftsTrashFolder));

  /// 回收站里留多久，和删掉的账单一样。
  static const trashKeep = recycleBinKeep;

  final Directory _dir;
  final Directory _trash;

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

  // ---------------------------------------------------------------------------
  // 回收站
  // ---------------------------------------------------------------------------

  File _trashedAt(Directory dir) => File(p.join(dir.path, 'trashed_at'));

  /// 用户不要了：整个文件夹挪进回收站。没存完整的（没有 draft.json）没什么可找回的，直接删。
  /// 挪不动（磁盘出错）也直接删，不能让丢掉的东西下次打开又冒出来。
  void trash(String key, {DateTime? now}) {
    final dir = _of(key);
    if (!dir.existsSync()) return;
    if (!_json(key).existsSync()) return dir.deleteSync(recursive: true);
    try {
      _trash.createSync(recursive: true);
      final to = Directory(p.join(_trash.path, key));
      if (to.existsSync()) to.deleteSync(recursive: true);
      final moved = dir.renameSync(to.path);
      _trashedAt(moved).writeAsStringSync('${(now ?? DateTime.now()).millisecondsSinceEpoch}', flush: true);
    } on FileSystemException {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    }
  }

  /// 把一次识别里不记的那几条单独放进回收站：[json] 只含这几条，截图从 [from] 这次识别里复制一份。
  /// 返回它在回收站里的名字；没放成返回 null。
  String? trashCopy(String from, Map<String, dynamic> json, {DateTime? now}) {
    final source = _of(from);
    if (!source.existsSync()) return null;
    final at = now ?? DateTime.now();
    final key = '$from-${at.microsecondsSinceEpoch}';
    final to = Directory(p.join(_trash.path, key));
    try {
      to.createSync(recursive: true);
      for (final file in source.listSync(followLinks: false).whereType<File>()) {
        final name = p.basename(file.path);
        if (name == 'draft.json' || name.endsWith('.tmp')) continue;
        file.copySync(p.join(to.path, name));
      }
      File(p.join(to.path, 'draft.json')).writeAsStringSync(jsonEncode(json), flush: true);
      _trashedAt(to).writeAsStringSync('${at.millisecondsSinceEpoch}', flush: true);
      return key;
    } on FileSystemException {
      if (to.existsSync()) to.deleteSync(recursive: true);
      return null;
    }
  }

  /// 加载账本时也清理过期的截图。只读丢弃时间，不加载草稿内容。
  void purgeExpiredTrash() {
    try {
      _readTrash(purgeOnly: true);
    } on FileSystemException {
      // 回收站不可读不能影响待核对草稿的恢复。
    }
  }

  /// 回收站里现在有什么，最近丢的在前。过期的、读不出来的顺手清掉。
  List<TrashedDraft> readTrash({DateTime? now}) => _readTrash(now: now, purgeOnly: false);

  List<TrashedDraft> _readTrash({DateTime? now, required bool purgeOnly}) {
    if (!_trash.existsSync()) return const [];
    final cutoff = (now ?? DateTime.now()).subtract(trashKeep);
    final out = <TrashedDraft>[];
    for (final dir in _trash.listSync(followLinks: false).whereType<Directory>()) {
      try {
        final at = DateTime.fromMillisecondsSinceEpoch(int.parse(_trashedAt(dir).readAsStringSync().trim()));
        if (at.isBefore(cutoff)) {
          dir.deleteSync(recursive: true);
          continue;
        }
        if (purgeOnly) continue;
        final json = jsonDecode(File(p.join(dir.path, 'draft.json')).readAsStringSync()) as Map<String, dynamic>;
        out.add((
          key: p.basename(dir.path),
          at: at,
          json: json,
          images: [for (final n in json['images'] as List? ?? const []) p.join(dir.path, '$n')],
        ));
      } catch (_) {
        if (purgeOnly) continue; // 自动清理只删除能确定已过期的草稿。
        // 没有时间、没有内容的认不出是什么，留着也找不回来。
        try {
          dir.deleteSync(recursive: true);
        } on FileSystemException {
          // 删不掉的下次再试。
        }
      }
    }
    return out..sort((a, b) => b.at.compareTo(a.at));
  }

  /// 从回收站放回去，变回一份待确认的草稿。返回放回去以后的名字；已经不在了返回 null。
  String? restoreTrashed(String key) {
    final dir = Directory(p.join(_trash.path, key));
    if (!File(p.join(dir.path, 'draft.json')).existsSync()) return null;
    // 单独放进来的几条用的是新名字；整份丢的用回原来的名字。撞上了就换一个，不盖掉现有的草稿。
    var name = key.contains('-') ? key.split('-').last : key;
    while (_of(name).existsSync()) {
      name = '${int.parse(name) + 1}';
    }
    _dir.createSync(recursive: true);
    final file = _trashedAt(dir);
    if (file.existsSync()) file.deleteSync();
    dir.renameSync(_of(name).path);
    return name;
  }

  /// 从回收站里彻底删掉。
  void deleteTrashed(String key) {
    final dir = Directory(p.join(_trash.path, key));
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
