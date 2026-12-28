// 仅用于同机旧包交接。没有选择外部文件的入口，不复用普通备份的恢复路径。
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart' show OrderingTerm, driftRuntimeOptions;
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import '../database/app_database.dart';
import '../ledgers/ledger_contracts.dart';
import '../ledgers/ledger_preferences.dart';
import '../ledgers/ledger_registry.dart';
import '../ledgers/ledger_storage.dart';
import '../media/media_store.dart';
import 'handoff_snapshot.dart';

class HandoffError implements Exception {
  const HandoffError(this.message);
  final String message;
}

typedef JsonObject = Map<String, dynamic>;

class HandoffTicket {
  HandoffTicket(this.session, this.digest) {
    if (!RegExp(r'^[a-f0-9-]{36}$').hasMatch(session) ||
        !RegExp(r'^[a-f0-9]{64}$').hasMatch(digest)) {
      throw const HandoffError('交接信息不完整，请重新打开旧版。');
    }
  }

  final String session;
  final String digest;
  JsonObject get args => {'session': session, 'digest': digest};
}

/// 运行在旧包的独立启动页。此时尚未创建正常 manager、账号或任何后端。
class HandoffSource {
  HandoffSource(this.storage, this.prefs);
  final LedgerStorage storage;
  final SharedPreferences prefs;

  Future<JsonObject> writeArchive(File file, String session) async {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    final device = prefs.getString('device.id');
    if (device == null || device.isEmpty) throw const HandoffError('请先在旧版打开并核对原有账本。');
    final registry = LedgerRegistry(storage.openDatabase(LedgerRegistry.databaseName));
    try {
      final rows = await (registry.select(registry.localLedgers)
            ..orderBy([(t) => OrderingTerm.asc(t.sort), (t) => OrderingTerm.asc(t.createdAt)]))
          .get();
      if (rows.isEmpty || (await registry.select(registry.pendingRemovals).get()).isNotEmpty ||
          rows.any((r) => !{'ready', 'archived'}.contains(r.state))) {
        throw const HandoffError('请先在旧版完成账本初始化、加入、转化或清理，再重新交接。');
      }
      final books = <JsonObject>[];
      final zip = ZipFileEncoder()..create(file.path);
      try {
        for (final (i, row) in rows.indexed) {
          final dir = await file.parent.createTemp('book-');
          final db = AppDatabase(storage.openDatabase(row.dbName), deviceId: device, localId: row.localId);
          try {
            final meta = await (db.select(db.syncMeta)
                  ..where((m) => m.key.isIn([
                    'sync_mode', 'convert_done', 'handoff_pending',
                    // 跟着家人搬走后归档的旧账本会一直留着这个标记，只有还没搬完的才需要先处理。
                    if (row.state != 'archived') 'p2p_moved',
                  ])))
                .get();
            final mode = meta.where((m) => m.key == 'sync_mode').firstOrNull?.value ?? 'local';
            if (mode != row.mode || meta.any((m) => m.key != 'sync_mode') ||
                !LedgerMode.values.any((m) => m.name == mode)) {
              throw const HandoffError('账本状态发生变化，请先回到旧版核对同步方式。');
            }
            if (mode == 'p2p' && row.state == 'ready') {
              final devices = await (db.select(db.p2pDevices)..where((d) => d.status.equals('active'))).get();
              if (devices.length < 2) {
                throw const HandoffError('直连账本还没有其他可配对设备。请保留旧版，先添加另一台受信设备。');
              }
            }
            final scoped = LedgerPreferences.scope(prefs, row.localId);
            final media = MediaStore(await storage.mediaParent(row.mediaRoot));
            final summary = await HandoffSnapshot.export(db, media, dir);
            if (summary['ledgerUuid'] != row.ledgerUuid) {
              throw const HandoffError('账本编号不一致，请先在旧版核对账本。');
            }
            books.add({
              'sourceId': row.localId, 'name': row.name, 'mode': mode, 'state': row.state,
              'created': row.createdAt, 'opened': row.lastOpenedAt, 'summary': summary,
              'prefs': {
                for (final key in LedgerPreferences.scopedKeys)
                  if (scoped.containsKey(key)) key: scoped.get(key),
              },
            });
            await for (final entry in dir.list(recursive: true, followLinks: false)) {
              if (entry is File) {
                await zip.addFile(entry, 'books/$i/${p.relative(entry.path, from: dir.path)}', ZipFileEncoder.store);
              }
            }
          } on FormatException catch (e) {
            // 整批交接时必须说清是哪一本、什么原因，用户才能回旧版处理。
            throw HandoffError('「${row.name}」没有通过检查：${e.message}。旧版数据没有改动，可以继续使用旧版。');
          } finally {
            await db.close();
            await dir.delete(recursive: true);
          }
        }
        final manifest = <String, dynamic>{
          'version': 2, 'session': session, 'origin': device,
          'active': await registry.activeId() ?? AppDatabase.firstLedgerId, 'books': books,
        };
        zip.addArchiveFile(ArchiveFile.string('handoff.json', jsonEncode(manifest)));
        return manifest;
      } finally {
        await zip.close();
      }
    } finally {
      await registry.close();
    }
  }
}

Future<String> _digest(File file) async => (await sha256.bind(file.openRead()).single).toString();

/// 只有从已验证的提供方读到对应摘要的包，才能得到用于接管的预览。
class HandoffPreview {
  HandoffPreview._(this.ticket, this.manifest, this._dir);
  final HandoffTicket ticket;
  final JsonObject manifest;
  final Directory _dir;
  List<JsonObject> get books => (manifest['books'] as List).cast<JsonObject>();
  Directory bookDir(int i) => Directory('${_dir.path}/books/$i');
  Future<void> dispose() async {
    if (await _dir.exists()) await _dir.delete(recursive: true);
  }

  static Future<HandoffPreview> _read(HandoffTicket ticket, Directory dir, File file) async {
    if (await _digest(file) != ticket.digest) throw const HandoffError('交接文件校验失败，请重试。');
    final input = InputFileStream(file.path);
    try {
      final archive = ZipDecoder().decodeStream(input);
      final header = archive.findFile('handoff.json');
      if (header == null || header.size > 16 << 20) throw const HandoffError('交接清单异常。');
      final json = jsonDecode(utf8.decode(header.readBytes()!)) as JsonObject;
      final preview = HandoffPreview._(ticket, json, dir);
      if (json['version'] != 2 || json['session'] != ticket.session ||
          (json['origin'] as String).isEmpty || preview.books.isEmpty) {
        throw const HandoffError('请更新过渡版和新版后重试。');
      }
      final seen = <String>{};
      final pattern = RegExp(r'^books/([0-9]+)/(manifest\.json|rows\.jsonl|files/[a-f0-9]{64})$');
      for (final entry in archive) {
        if (entry.name == 'handoff.json') continue;
        final match = pattern.firstMatch(entry.name);
        if (match == null || int.parse(match[1]!) >= preview.books.length ||
            !entry.isFile || entry.isSymbolicLink || !seen.add(entry.name)) {
          throw const HandoffError('交接文件结构不符合预期。');
        }
        final dest = File('${dir.path}/${entry.name}');
        await dest.parent.create(recursive: true);
        final out = OutputFileStream(dest.path);
        try {
          entry.writeContent(out);
        } finally {
          await out.close();
        }
      }
      return preview;
    } finally {
      await input.close();
    }
  }
}

class HandoffChannel {
  const HandoffChannel({this.storage = const DeviceLedgerStorage()});
  final LedgerStorage storage;
  static const _channel = MethodChannel('orangooo/handoff');

  Future<bool> isSource() async {
    final role = await _channel.invokeMethod<String>('role');
    if (role != 'source' && role != 'target') throw const HandoffError('无法确认应用版本。');
    return role == 'source';
  }

  Future<JsonObject> status() async => (await _channel.invokeMapMethod<String, dynamic>('status'))!;
  Future<void> openOld() => _channel.invokeMethod('openOld');
  Future<void> openNew() => _channel.invokeMethod('openNew');
  Future<void> cancelHandoff(String session) => _channel.invokeMethod('cancel', {'session': session});

  Future<Directory> _temp() async {
    final dir = await (await storage.mediaParent('handoff')).create(recursive: true);
    return dir.createTemp('transfer-');
  }

  // 只在进程启动、尚未有会话使用缓存时清上次未完成的临时目录。
  Future<void> clearTemp() async {
    final dir = await storage.mediaParent('handoff');
    if (!await dir.exists()) return;
    await for (final entry in dir.list(followLinks: false)) {
      if (entry is Directory && p.basename(entry.path).startsWith('transfer-')) {
        await entry.delete(recursive: true);
      }
    }
  }

  Future<void> publish(SharedPreferences prefs) async {
    final dir = await _temp();
    try {
      final file = File('${dir.path}/export.zip');
      final session = const Uuid().v4();
      await HandoffSource(storage, prefs).writeArchive(file, session);
      final ticket = HandoffTicket(session, await _digest(file));
      await _channel.invokeMethod<void>('publish', {...ticket.args, 'path': file.path});
    } finally {
      await dir.delete(recursive: true);
    }
  }

  Future<HandoffPreview> receive(HandoffTicket ticket, String target) async {
    final dir = await _temp();
    try {
      final file = File('${dir.path}/incoming.zip');
      await _channel.invokeMethod<void>('receive', {...ticket.args, 'target': target, 'path': file.path});
      final preview = await HandoffPreview._read(ticket, dir, file);
      await file.delete();
      return preview;
    } catch (_) {
      await dir.delete(recursive: true);
      rethrow;
    }
  }

  Future<void> commit(HandoffTicket ticket, String target) =>
      _channel.invokeMethod<void>('commit', {...ticket.args, 'target': target});
}
