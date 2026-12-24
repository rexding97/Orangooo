import 'dart:io';

import 'package:chengtuan_ledger/data/ledgers/ledger_storage.dart';
import 'package:drift/drift.dart' show QueryExecutor;
import 'package:drift/native.dart';
import 'package:path/path.dart' as p;

/// 所有文件都在本次测试新建的临时目录里。
class TestStorage implements LedgerStorage {
  TestStorage(this.root);
  final Directory root;
  Directory get docs => Directory(p.join(root.path, 'docs'));
  Directory get support => Directory(p.join(root.path, 'support'));

  Future<void> Function()? beforeDelete;
  Future<void> Function(String mediaRoot)? beforeMedia;
  bool failDelete = false;
  final Set<String> broken = {};

  File dbFile(String name) => File(p.join(docs.path, '$name.sqlite'));

  @override
  QueryExecutor openDatabase(String name) {
    if (broken.contains(name)) throw const FileSystemException('打不开');
    docs.createSync(recursive: true);
    return NativeDatabase(dbFile(name));
  }

  @override
  Future<Directory> mediaParent(String mediaRoot) async {
    await beforeMedia?.call(mediaRoot);
    return Directory(p.join(support.path, mediaRoot));
  }

  @override
  Future<void> deleteDatabase(String name) async {
    await beforeDelete?.call();
    if (failDelete) throw const FileSystemException('删不掉');
    await deleteDatabaseFiles(docs, name);
  }

  @override
  Future<void> deleteMedia(String mediaRoot) => deleteMediaFiles(support, mediaRoot);
}
