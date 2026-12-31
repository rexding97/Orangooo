import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import '../database/app_database.dart';
import '../database/write_marks.dart';
import '../ledgers/ledger_storage.dart' show aiDraftsFolder;
import '../media/media_store.dart';

/// 同机交接专用。调用方须先冻结源账本，验证会话和文件清单，并提供独立的空暂存目录。
/// 不接受用户选择的文件。新库经调用方登记、核验身份后才允许打开同步。
abstract final class HandoffSnapshot {
  // 快照格式定在 v14：旧包只会写这一版，下面每张表的列也按它固定。
  static const _schema = 14;
  // 之后才有的表不在快照里。接收时必须是空的，交出时有内容就拒绝，不能悄悄丢下。
  static const _addedLater = {'moments'};
  // 之后才加的列也不在快照里：接收时取默认值，交出时只要有一行不是默认值就拒绝。右边是「还是默认值」的条件。
  static const _columnsAddedLater = {
    'bills': {'excluded': 'excluded = 0', 'main_uuid': 'main_uuid IS NULL'},
  };
  static const _batchSize = 128;
  static const _sync = 'id uuid created_at updated_at device_id rev deleted_at';
  // 固定每一列的含义与顺序。升级时不能因新增表、列而默认带出新数据。
  static const _columns = {
    'ledgers': '$_sync name currency',
    'members': '$_sync ledger_id name color_slot sort_order is_default',
    'accounts':
        '$_sync ledger_id name kind note member_id initial_balance color_slot sort archived',
    'categories':
        '$_sync ledger_id parent_id kind name icon_type icon_ref color_slot sort hidden',
    'bills':
        '$_sync ledger_id type amount category_id account account_id occurred_at note merchant title'
        ' member_id reimburse_status reimbursed_amount reimbursed_at reimburse_note recurring_rule_id'
        ' recurring_occurrence original_amount discount_amount',
    'tags': '$_sync ledger_id parent_id name emoji color color_slot sort',
    'bill_tags': '$_sync bill_id tag_id',
    'attachments':
        '$_sync owner_type owner_id sha256 original_path thumb_path width height sort_key kind',
    'refunds': '$_sync bill_id amount occurred_at reason',
    'recurring_rules':
        '$_sync ledger_id enabled frequency every_n start_date end_date last_occurrence type amount'
        ' category_id account account_id note merchant title member_id tag_uuids',
    'budgets':
        '$_sync ledger_id category_id period amount name color_slot sort',
    'savings_goals':
        '$_sync ledger_id name target_amount deadline note color_slot sort archived',
    'savings_entries': '$_sync goal_id amount occurred_at note',
    'item_types': '$_sync ledger_id name sort',
    'items':
        '$_sync ledger_id type_id name brand spec unit quantity total_cost purchased_at channel'
        ' location expiry_at tracking_mode used_count target_cost color_slot sort archived',
    'item_logs':
        '$_sync item_id kind delta_quantity amount unit_price note occurred_at',
    'ai_profiles':
        '$_sync ledger_id owner_username level focus_json custom_focus auto_learn',
    'ai_rules':
        '$_sync ledger_id owner_username rule_text kind scope_type scope_value match_json'
        ' actions_json enabled source priority hit_count version',
    'ai_memories':
        '$_sync ledger_id owner_username merchant_key kind value_json confidence hit_count state',
    'ai_rule_versions': 'id rule_uuid version snapshot_json source created_at',
    'ai_action_logs':
        'id message_id action_id name risk args_json args_hash preview_json undo_json status error'
        ' created_at executed_at undone_at',
    'ai_bill_drafts': 'id bill_uuid baseline_json created_at',
    'assistant_messages': 'id body_json',
    'sync_outbox': 'table_name row_uuid',
    'sync_meta': 'key value',
    'sync_tombstones': 'table_name row_uuid deleted_at',
    'row_versions': 'table_name row_uuid cl hlc vv seq',
    'p2p_clock': 'id replica_id wall_ms counter seq',
    'p2p_devices': 'device_id pubkey name member_uuid status last_seen_ms last_sync_ms last_error',
    'p2p_membership_log': 'op_id op_json ts_ms',
    'p2p_cursors': 'device_id replica_id received_seq acked_seq',
    'p2p_deferred': 'table_name row_uuid record_json',
    'conflict_history': 'id table_name row_uuid lost_json kept_json lost_device created_ms state',
  };

  static const _meta = {
    'sync_mode',
    'server_url',
    'user_uuid',
    'username',
    'member_uuid',
    'ledger_uuid',
    'ledger_name',
    'since_seq',
    'server_epoch',
    'deferred_records',
    'blobs_waiting_for_space',
    'thumb_version',
    'thumb_rebuilding',
    'thumb_upload_pending',
    'p2p_member_uuid',
    'p2p_root_device',
    'p2p_moved',
  };

  static Future<Map<String, dynamic>> export(
    AppDatabase db,
    MediaStore media,
    Directory into,
  ) async {
    await into.create(recursive: true);
    if (!await into.list().isEmpty) throw StateError('请使用空的交接目录');
    final data = File(p.join(into.path, 'rows.jsonl'));
    final summary = await db.transaction(() async {
      await _checkSchema(db);
      final out = data.openWrite();
      try {
        await out.addStream(_encode(db, exporting: true));
        await out.flush();
      } finally {
        await out.close();
      }
      final files = await _copyFiles(db, media, into);
      final summary = await _summary(db, files);
      await File(p.join(into.path, 'manifest.json')).writeAsString(
        jsonEncode({
          'version': 2,
          'schema': _schema,
          'rows': await _digest(data),
          'files': files,
          'summary': summary,
        }),
        flush: true,
      );
      return summary;
    });
    return summary;
  }

  static Future<Map<String, dynamic>> restore(
    AppDatabase db,
    MediaStore media,
    Directory from,
  ) async {
    final manifest = await _manifest(from);
    final data = File(p.join(from.path, 'rows.jsonl'));
    if (await _digest(data) != manifest['rows']) {
      throw const FormatException('账本快照不完整');
    }
    final files = Map<String, String>.from(manifest['files'] as Map);
    final written = <File>[];
    try {
      return await db.transaction(() async {
        await _checkSchema(db);
        for (final table in [..._columns.keys, 'sqlite_sequence']) {
          if ((await db.customSelect('SELECT 1 FROM "$table" LIMIT 1').get())
              .isNotEmpty) {
            throw StateError('不能覆盖已有账本');
          }
        }
        await db.applyingRemote(() async {
          await db.customStatement('PRAGMA defer_foreign_keys = ON');
          final lines = data
              .openRead()
              .transform(utf8.decoder)
              .transform(const LineSplitter());
          await for (final line in lines) {
            final page = jsonDecode(line) as List;
            final table = page.first as String;
            if (table == 'sqlite_sequence') {
              // 插入历史主键会重建序列，但可能低于硬删除前的最高值。
              await db.customStatement('DELETE FROM sqlite_sequence');
            }
            final columns = table == 'sqlite_sequence'
                ? 'name seq'
                : _columns[table];
            if (columns == null) throw const FormatException('交接表名无效');
            final fields = columns.split(' ');
            final args = List.filled(fields.length, '?').join(',');
            final sql =
                'INSERT INTO "$table" (${fields.join(',')}) VALUES ($args)';
            await db.batch((batch) {
              for (final row in page[1] as List) {
                if (row is! List ||
                    row.length != fields.length ||
                    (table == 'sync_meta' && !_meta.contains(row.first)) ||
                    (table == 'sqlite_sequence' &&
                        !_columns.containsKey(row.first))) {
                  throw const FormatException('交接字段不匹配');
                }
                batch.customStatement(sql, row);
              }
            });
          }
        });
        final summary = await _verifyRows(db, manifest, files);
        for (final entry in files.entries) {
          final relative = entry.key;
          _checkPath(relative);
          if (!_sha.hasMatch(entry.value)) {
            throw const FormatException('文件摘要无效');
          }
          final target = File(p.join(media.rootDir.path, relative));
          await target.parent.create(recursive: true);
          await target.create(exclusive: true);
          written.add(target);
          await File(p.join(from.path, 'files', entry.value)).copy(target.path);
          if (!await MediaStore.hasDigest(target, entry.value)) {
            throw const FormatException('图片或草稿校验失败');
          }
          if (_isDraft(relative)) {
            final body = await _rewriteDraft(db, target, relative, files);
            await target.writeAsString(body, flush: true);
          }
        }
        return summary;
      });
    } catch (_) {
      // 只清理本次独占创建的文件，旧库及调用方的其他文件不动。
      for (final file in written) {
        try {
          await file.delete();
        } on FileSystemException {
          // 外层还会丢弃未登记的暂存目录。
        }
      }
      rethrow;
    }
  }

  static Future<Map> _manifest(Directory from) async {
    final manifest = jsonDecode(
      await File(p.join(from.path, 'manifest.json')).readAsString(),
    ) as Map;
    if (manifest['version'] != 2 || manifest['schema'] != _schema) {
      throw const FormatException('交接版本不兼容');
    }
    return manifest;
  }

  static Future<String> _rewriteDraft(
    AppDatabase db,
    File original,
    String relative,
    Map<String, String> files,
  ) async {
    final draft = jsonDecode(await original.readAsString()) as Map;
    for (final name in draft['images'] as List) {
      if (name is! String ||
          p.basename(name) != name ||
          !files.containsKey(p.join(p.dirname(relative), name))) {
        throw const FormatException('草稿图片不完整');
      }
    }
    for (final k in [
      'localId',
      'local_id',
      'ledgerLocalId',
      'ledger_local_id',
    ]) {
      if (draft.containsKey(k)) draft[k] = db.localId;
    }
    return jsonEncode(draft);
  }

  static Future<Map<String, dynamic>> _verifyRows(
    AppDatabase db,
    Map manifest,
    Map<String, String> files,
  ) async {
    if ((await sha256.bind(_encode(db, exporting: false)).first).toString() !=
        manifest['rows']) {
      throw const FormatException('写入后的账本内容不一致');
    }
    final summary = await _summary(db, files, restored: true);
    if (jsonEncode(summary) != jsonEncode(manifest['summary'])) {
      throw const FormatException('交接前后的账本统计不一致');
    }
    return summary;
  }

  /// 暂存库关闭后重新打开核验。登记前写入的接管状态和设备映射不属于旧端快照。
  static Future<Map<String, dynamic>> verifyRestored(
    AppDatabase db,
    MediaStore media,
    Directory from,
  ) async {
    final manifest = await _manifest(from);
    final files = Map<String, String>.from(manifest['files'] as Map);
    return db.transaction(() async {
      await _checkSchema(db);
      final summary = await _verifyRows(db, manifest, files);
      for (final entry in files.entries) {
        final relative = entry.key;
        _checkPath(relative);
        if (!_sha.hasMatch(entry.value)) throw const FormatException('文件摘要无效');
        final target = File(p.join(media.rootDir.path, relative));
        var expected = entry.value;
        if (_isDraft(relative)) {
          final original = File(p.join(from.path, 'files', entry.value));
          if (!await MediaStore.hasDigest(original, entry.value)) {
            throw const FormatException('草稿快照校验失败');
          }
          final body = await _rewriteDraft(db, original, relative, files);
          expected = sha256.convert(utf8.encode(body)).toString();
        }
        if (!await MediaStore.hasDigest(target, expected)) {
          throw FormatException('重新打开后文件校验失败（$relative）');
        }
      }
      return summary;
    });
  }

  static Future<void> _checkSchema(AppDatabase db) async {
    final version = (await db.customSelect('PRAGMA user_version').getSingle())
        .read<int>('user_version');
    if (db.schemaVersion < _schema || version != db.schemaVersion) {
      throw const FormatException('账本版本不兼容');
    }
    final tables = await db
        .customSelect("SELECT name FROM sqlite_master WHERE type='table'")
        .get();
    for (final row in tables) {
      final name = row.read<String>('name');
      if (name.startsWith('sqlite_') || name == 'android_metadata' || _columns.containsKey(name)) {
        continue;
      }
      if (!_addedLater.contains(name)) throw const FormatException('有未识别的账本表');
      if ((await db.customSelect('SELECT 1 FROM "$name" LIMIT 1').get()).isNotEmpty) {
        throw const FormatException('账本里有交接带不走的内容');
      }
    }
    for (final entry in _columns.entries) {
      final info = await db
          .customSelect('PRAGMA table_info("${entry.key}")')
          .get();
      final later = _columnsAddedLater[entry.key] ?? const <String, String>{};
      final fields = [...entry.value.split(' '), ...later.keys];
      if (fields.length != info.length ||
          !info.every((r) => fields.contains(r.read<String>('name')))) {
        throw FormatException('账本字段不兼容（${entry.key}）');
      }
      for (final unchanged in later.values) {
        final used = await db.customSelect('SELECT 1 FROM "${entry.key}" WHERE NOT ($unchanged) LIMIT 1').get();
        if (used.isNotEmpty) throw const FormatException('账本里有交接带不走的内容');
      }
    }
  }

  // 每页只保留一小批业务数据。复合主键表按原插入顺序写入，避免 OFFSET 反复扫描。
  static Stream<List<int>> _encode(
    AppDatabase db, {
    required bool exporting,
  }) async* {
    for (final entry in _columns.entries) {
      final table = entry.key;
      final columns = entry.value.split(' ');
      final filter = table == 'sync_meta'
          ? "key IN ('${_meta.join("','")}')"
          : '1';
      int? after;
      while (true) {
        final clause = after == null ? '' : 'AND rowid > $after';
        final page = await db
            .customSelect(
              'SELECT rowid AS _rid, ${columns.join(',')} FROM "$table" '
              'WHERE $filter $clause ORDER BY rowid LIMIT $_batchSize',
            )
            .get();
        if (page.isEmpty) break;
        final values = <List<Object?>>[];
        for (final row in page) {
          final data = Map<String, dynamic>.of(row.data);
          if (exporting && table == 'assistant_messages') _makeHistorical(data);
          values.add([for (final field in columns) data[field]]);
        }
        yield utf8.encode('${jsonEncode([table, values])}\n');
        if (page.length < _batchSize) break;
        after = page.last.read<int>('_rid');
      }
    }
    final seq = await db
        .customSelect('SELECT name, seq FROM sqlite_sequence ORDER BY name')
        .get();
    final values = [
      for (final r in seq)
        if (_columns.containsKey(r.data['name']))
          [r.data['name'], r.data['seq']],
    ];
    yield utf8.encode('${jsonEncode(['sqlite_sequence', values])}\n');
  }

  // 日志保留历史原文。旧确认卡不能继续执行，已完成卡也不能再挂接可撤销操作。
  static void _makeHistorical(Map<String, dynamic> row) {
    final json = jsonDecode(row['body_json'] as String) as Map;
    json.remove('more');
    if (json['status'] == 'pending') json['status'] = 'error';
    for (final action in json['actions'] as List? ?? const []) {
      if (action['status'] == 'pending' || action['status'] == 'executing') {
        action['status'] = 'cancelled';
        action['result'] = '迁移前的操作，仅供查看';
      }
      if (action['preview'] is Map) action['preview']['can_undo'] = false;
    }
    row['body_json'] = jsonEncode(json);
  }

  static final _sha = RegExp(r'^[0-9a-f]{64}$');
  static Future<String> _digest(File file) async =>
      (await sha256.bind(file.openRead()).single).toString();

  static bool _isDraft(String path) =>
      path.startsWith('$aiDraftsFolder/') && p.basename(path) == 'draft.json';

  static void _checkPath(String relative) {
    final parts = relative.split('/');
    if (relative.contains('\\') ||
        relative.contains(':') ||
        relative.contains('\x00') ||
        parts.any((s) => s.isEmpty || s == '.' || s == '..') ||
        !(parts.length == 3 &&
                parts.first == aiDraftsFolder &&
                int.tryParse(parts[1]) != null ||
            parts.length >= 3 &&
                parts.first == 'media' &&
                const {'originals', 'thumbs', 'icons'}.contains(parts[1]))) {
      throw const FormatException('交接文件路径异常');
    }
  }

  static Future<Map<String, String>> _copyFiles(
    AppDatabase db,
    MediaStore media,
    Directory into,
  ) async {
    final files = <String, String>{};
    final dest = await Directory(p.join(into.path, 'files')).create();
    Future<void> copy(String relative, File source, {List<int>? bytes}) async {
      _checkPath(relative);
      if (files.containsKey(relative)) return;
      if (await FileSystemEntity.type(source.path, followLinks: false) !=
              FileSystemEntityType.file ||
          await source.length() == 0) {
        throw FormatException('图片或草稿缺失（$relative）');
      }
      final sha = bytes == null
          ? await _digest(source)
          : sha256.convert(bytes).toString();
      final target = File(p.join(dest.path, sha));
      if (!await target.exists()) {
        if (bytes == null) {
          await source.copy(target.path);
        } else {
          await target.writeAsBytes(bytes, flush: true);
        }
        if (!await MediaStore.hasDigest(target, sha)) {
          throw const FormatException('交接文件写入失败');
        }
      }
      files[relative] = sha;
    }

    final root = media.rootDir.path;
    for (final folder in [
      Directory(p.join(root, 'media')),
      Directory(p.join(root, aiDraftsFolder)),
    ]) {
      final kind = await FileSystemEntity.type(folder.path, followLinks: false);
      if (kind == FileSystemEntityType.notFound) continue;
      if (kind != FileSystemEntityType.directory) {
        throw const FormatException('交接目录异常');
      }
      await for (final entry in folder.list(
        recursive: true,
        followLinks: false,
      )) {
        if (entry is Link) throw const FormatException('交接目录含文件链接');
        if (entry is! File) continue;
        final relative = p.relative(entry.path, from: root);
        if (relative.startsWith('media/')) {
          if (relative.endsWith('.tmp') || relative.endsWith('.part')) continue;
          // 空缩略图可以从原图重建，不能让它挡住整批账本。
          if (relative.startsWith('media/thumbs/') && await entry.length() == 0) continue;
          await copy(relative, entry);
        } else if (_isDraft(relative)) {
          _checkPath(relative);
          final key = p.basename(entry.parent.path);
          final json = jsonDecode(await entry.readAsString()) as Map;
          final names = <String>[];
          for (final image in json['images'] as List) {
            final name = p.basename(image as String);
            if (name == 'draft.json' ||
                (!p.isAbsolute(image) && name != image)) {
              throw const FormatException('草稿图片路径异常');
            }
            await copy(
              p.join(aiDraftsFolder, key, name),
              File(p.join(entry.parent.path, name)),
            );
            names.add(name);
          }
          json['images'] = names;
          if (json['pending'] != true) {
            for (final (i, draft) in (json['drafts'] as List).indexed) {
              // 与 AiImportJob._readJob 的旧草稿兼容逻辑一致，须使用源设备身份。
              draft['id'] ??= const Uuid().v5(
                'b3f0c9a4-5d1e-4c7b-9a62-8e4f1d2c7a90',
                '${db.deviceId}|$key|$i',
              );
            }
          }
          await copy(relative, entry, bytes: utf8.encode(jsonEncode(json)));
        }
      }
    }
    return Map.fromEntries(
      files.entries.toList()..sort((a, b) => a.key.compareTo(b.key)),
    );
  }

  static Future<Map<String, dynamic>> _summary(
    AppDatabase db,
    Map<String, String> files, {
    bool restored = false,
  }) async {
    if ((await db.customSelect('PRAGMA foreign_key_check').get()).isNotEmpty) {
      throw const FormatException('账本关联数据不完整');
    }
    final ledgers = await db
        .customSelect('SELECT uuid FROM ledgers WHERE deleted_at IS NULL')
        .get();
    if (ledgers.length != 1 || ledgers.single.read<String>('uuid').isEmpty) {
      throw const FormatException('缺少唯一的有效账本');
    }
    final meta = {
      for (final row in await db.select(db.syncMeta).get()) row.key: row.value,
    };
    final mode = meta['sync_mode'] ?? 'local';
    if (!const {'local', 'server', 'p2p'}.contains(mode) ||
        const {
          'convert_leftover',
          'convert_snapshot',
          'convert_done',
        }.any(meta.containsKey) ||
        (!restored && meta.containsKey('handoff_pending'))) {
      throw const FormatException('账本已移走或尚未完成转化');
    }
    final url = meta['server_url'] ?? '';
    if (url.isNotEmpty) {
      final uri = Uri.tryParse(url);
      if (uri == null ||
          !const {'http', 'https'}.contains(uri.scheme) ||
          uri.host.isEmpty ||
          uri.userInfo.isNotEmpty ||
          uri.hasQuery ||
          uri.hasFragment) {
        throw const FormatException('同步服务器地址异常');
      }
    }
    if ((int.tryParse(meta['since_seq'] ?? '0') ?? -1) < 0 ||
        jsonDecode(meta['deferred_records'] ?? '[]') is! List) {
      throw const FormatException('账本同步进度异常');
    }
    final counts = <String, int>{};
    final deleted = <String, int>{};
    for (final table in _columns.keys) {
      if (table == 'sync_meta') {
        counts[table] = meta.keys.where(_meta.contains).length;
        continue;
      }
      final business = AppDatabase.syncTables.contains(table);
      final row = await db
          .customSelect(
            'SELECT count(*) n ${business ? ",count(deleted_at) removed" : ""} FROM "$table"',
          )
          .getSingle();
      counts[table] = row.read<int>('n');
      if (business) deleted[table] = row.read<int>('removed');
    }
    // 只核对队列，不调用会移除无对应记录条目的 pendingRecords。
    if (counts['sync_outbox']! > 0) {
      final known = AppDatabase.syncTables
          .map(
            (table) =>
                "WHEN '$table' THEN EXISTS(SELECT 1 FROM $table WHERE uuid=q.row_uuid)",
          )
          .join(' ');
      final invalid = await db.customSelect("""
        SELECT 1 FROM sync_outbox q
        WHERE q.table_name NOT IN ('${AppDatabase.syncTables.join("','")}')
        OR (NOT EXISTS(SELECT 1 FROM sync_tombstones t
          WHERE t.table_name=q.table_name AND t.row_uuid=q.row_uuid)
          AND NOT (CASE q.table_name $known ELSE 0 END))
        LIMIT 1
      """).get();
      if (invalid.isNotEmpty) throw const FormatException('待同步记录缺少对应行或删除记录');
    }
    final missing = <String>{};
    final originals = <String>{};
    int? after;
    while (true) {
      final attachments = await db.customSelect("""
      SELECT a.*, q.row_uuid queued, CASE a.owner_type
        WHEN 'bill' THEN (SELECT id FROM bills WHERE id=a.owner_id)
        WHEN 'refund' THEN (SELECT id FROM refunds WHERE id=a.owner_id)
        WHEN 'item' THEN (SELECT id FROM items WHERE id=a.owner_id)
        WHEN 'savingsGoal' THEN (SELECT id FROM savings_goals WHERE id=a.owner_id)
      END owner FROM attachments a
      LEFT JOIN sync_outbox q ON q.table_name='attachments' AND q.row_uuid=a.uuid
      ${after == null ? '' : 'WHERE a.id > $after'}
      ORDER BY a.id LIMIT $_batchSize
    """).get();
      for (final a in attachments) {
        if (a.data['owner'] == null) throw const FormatException('找不到图片所属记录');
        final path = a.read<String>('original_path');
        final thumb = a.read<String>('thumb_path');
        _checkPath(path);
        if (!path.startsWith('media/originals/')) {
          throw const FormatException('原图路径异常');
        }
        if (thumb.isNotEmpty) {
          _checkPath(thumb);
          if (!thumb.startsWith('media/thumbs/')) {
            throw const FormatException('缩略图路径异常');
          }
        }
        final sha = a.read<String>('sha256').toLowerCase();
        final digest = files[path];
        if (digest != null) {
          if (sha.isNotEmpty && digest != sha) {
            throw FormatException('原图损坏（$path）');
          }
          originals.add(digest);
        } else if (a.data['deleted_at'] == null) {
          if (mode == 'local' ||
              (mode == 'server' && a.data['queued'] != null)) {
            throw FormatException('本机或待上传原图缺失（$path）');
          }
          missing.add(sha.isEmpty ? path : sha);
        }
      }
      if (attachments.length < _batchSize) break;
      after = attachments.last.read<int>('id');
    }
    for (final b
        in jsonDecode(meta['blobs_waiting_for_space'] ?? '[]') as List) {
      final path = b['path'] as String;
      _checkPath(path);
      if (!const {'o', 'i', 't'}.contains(b['kind']) ||
          !files.containsKey(path) ||
          (b['kind'] != 't' &&
              files[path] != (b['sha'] as String).toLowerCase())) {
        throw FormatException('待上传图片缺失或损坏（$path）');
      }
    }
    for (final row
        in await db
            .customSelect(
              "SELECT icon_ref FROM categories WHERE icon_type='custom' AND deleted_at IS NULL",
            )
            .get()) {
      final ref = row.read<String>('icon_ref');
      final sha = p.basenameWithoutExtension(ref);
      if (!_sha.hasMatch(sha) || files['media/icons/$sha.png'] != sha) {
        throw const FormatException('自定义图标缺失或损坏');
      }
    }
    final balance = await db.customSelect("""
      SELECT coalesce(sum((CASE b.type WHEN 'expense' THEN -1 WHEN 'income' THEN 1 ELSE 0 END) *
        max(0,b.amount-coalesce(r.refunded,0)-
          CASE WHEN b.reimburse_status='done' THEN b.reimbursed_amount ELSE 0 END)),0) AS net
      FROM bills b LEFT JOIN (SELECT bill_id,sum(amount) refunded FROM refunds
        WHERE deleted_at IS NULL GROUP BY bill_id) r ON r.bill_id=b.id WHERE b.deleted_at IS NULL
    """).getSingle();
    return {
      'ledgerUuid': ledgers.single.read<String>('uuid'),
      'mode': mode,
      'bills': counts['bills']! - deleted['bills']!,
      'netCents': balance.read<int>('net'),
      'drafts': files.keys.where(_isDraft).length,
      'pending': counts['sync_outbox'],
      'originals': originals.length,
      'missing': missing.length,
      'counts': counts,
      'deleted': deleted,
    };
  }
}
