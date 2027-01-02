import 'dart:io';

import 'package:drift/drift.dart';
import 'package:drift_flutter/drift_flutter.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// 账本文件放在哪、怎么打开和删除；测试里换成临时目录。
abstract interface class LedgerStorage {
  QueryExecutor openDatabase(String name);

  /// 图片目录的上一级，[mediaRoot] 是登记库里的相对路径。
  Future<Directory> mediaParent(String mediaRoot);
  Future<void> deleteDatabase(String name);
  Future<void> deleteMedia(String mediaRoot);
}

/// 手机上的位置：数据库在文档目录，图片在应用私有目录。
class DeviceLedgerStorage implements LedgerStorage {
  const DeviceLedgerStorage();

  @override
  QueryExecutor openDatabase(String name) => driftDatabase(name: name);

  @override
  Future<Directory> mediaParent(String mediaRoot) async =>
      Directory(p.join((await getApplicationSupportDirectory()).path, mediaRoot));

  @override
  Future<void> deleteDatabase(String name) async =>
      deleteDatabaseFiles(await getApplicationDocumentsDirectory(), name);

  @override
  Future<void> deleteMedia(String mediaRoot) async =>
      deleteMediaFiles(await getApplicationSupportDirectory(), mediaRoot);
}

final _dbName = RegExp(r'^(tuantuan_ledger|ledger_[0-9a-f]{32})$');
final _mediaRoot = RegExp(r'^(|ledgers/[0-9a-f]{32})$');

/// 这个库自己的几个文件；名字不认识就拒绝，避免登记出错时误删。只算路径，不碰文件。
List<File> databaseFiles(Directory dir, String name) {
  if (!_dbName.hasMatch(name)) throw ArgumentError.value(name, 'name');
  return [
    for (final suffix in ['', '-wal', '-shm', '-journal'])
      File(p.join(dir.path, '$name.sqlite$suffix')),
  ];
}

/// 这本账自己的图片目录，一定在 [support] 里面。只算路径，不碰文件。
/// 第一本账只是 `media/`：同一目录下还有别的账本和其他数据。
Directory mediaDirectory(Directory support, String mediaRoot) {
  if (!_mediaRoot.hasMatch(mediaRoot)) throw ArgumentError.value(mediaRoot, 'mediaRoot');
  final path = p.join(support.path, mediaRoot.isEmpty ? 'media' : mediaRoot);
  if (!p.isWithin(support.path, path)) throw ArgumentError.value(mediaRoot, 'mediaRoot');
  return Directory(path);
}

Future<void> deleteDatabaseFiles(Directory dir, String name) async {
  for (final file in databaseFiles(dir, name)) {
    if (await file.exists()) await file.delete();
  }
}

/// 转化、并入前的自动备份放在账本图片目录的上一级；删除账本时要一起删掉。
const String autoBackupFolder = 'auto-backups';

/// 还没确认的识别草稿和截图，同样放在账本图片目录的上一级。
const String aiDraftsFolder = 'ai_drafts';

/// 用户不要了的识别草稿，留几天再清，放在草稿目录旁边。
const String aiDraftsTrashFolder = 'ai_drafts_trash';

/// 手动改过的时光贴纸，同样放在账本图片目录的上一级：放进 `media/` 会被换机交接当成不认识的图片拒收。
const String stickersFolder = 'stickers';

Future<void> deleteMediaFiles(Directory support, String mediaRoot) async {
  final dir = mediaDirectory(support, mediaRoot);
  if (await dir.exists()) await dir.delete(recursive: true);
  // 其他账本的备份和草稿在自己的目录里，上面已经删了；第一本的单独在外面。
  if (mediaRoot.isEmpty) {
    for (final folder in [autoBackupFolder, aiDraftsFolder, aiDraftsTrashFolder, stickersFolder]) {
      final outside = Directory(p.join(support.path, folder));
      if (await outside.exists()) await outside.delete(recursive: true);
    }
    // 自动备份开没开、传过哪些图也记在外面，留着会让以后用这个位置的账本误以为已经备份过。
    final backupState = File(p.join(support.path, 'cloud_backup.json'));
    if (await backupState.exists()) await backupState.delete();
  }
}
