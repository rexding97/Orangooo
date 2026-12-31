import 'dart:convert';
import 'dart:math' as math;

import 'package:drift/drift.dart';
import 'package:path/path.dart' as p;

import '../data/database/app_database.dart';
import '../data/database/tables.dart';
import '../data/database/write_marks.dart';
import '../data/media/media_store.dart';
import 'item_recount.dart';
import 'sync_models.dart';
import 'sync_time.dart';

class BlobDownloadTask {
  const BlobDownloadTask({
    required this.sha256,
    required this.thumb,
    required this.relativePath,
    this.isIcon = false,
  });

  final String sha256;

  /// true 表示 `/v1/blobs/<sha>/thumb`，false 表示 `/v1/blobs/<sha>`。
  final bool thumb;
  final String relativePath;
  final bool isIcon;
}

class MergeOutcome {
  const MergeOutcome({
    required this.matchedCategories,
    required this.matchedTags,
    required this.otherMemberMissing,
    required this.uploadCount,
  });

  final int matchedCategories;
  final int matchedTags;
  final bool otherMemberMissing;
  final int uploadCount;

  String? get notice => otherMemberMissing
      ? '对方的成员还没建好，本机「她」记的账先挂到了你自己的成员名下'
      : null;
}

class _IdMaps {
  const _IdMaps({
    required this.ledgers,
    required this.members,
    required this.categories,
    required this.tags,
    required this.bills,
    required this.refunds,
    required this.recurringRules,
    required this.accounts,
    required this.savingsGoals,
    required this.items,
    required this.itemTypes,
    required this.moments,
  });

  final Map<int, String> ledgers;
  final Map<int, String> members;
  final Map<int, String> categories;
  final Map<int, String> tags;
  final Map<int, String> bills;
  final Map<int, String> refunds;
  final Map<int, String> accounts;
  final Map<int, String> recurringRules;
  final Map<int, String> savingsGoals;
  final Map<int, String> items;
  final Map<int, String> itemTypes;
  final Map<int, String> moments;
}

/// 同步的数据层核心：直接用 SQL 读写 8 张业务表，保证与 Drift 的存储类型一致。
class SyncEngine {
  SyncEngine({required this.db, required this.mediaStore, this.handoffDeviceId});

  /// 仅冻结的交接队列沿用旧设备发出操作时的版本。
  final String? handoffDeviceId;
  String get _pushDeviceId => handoffDeviceId ?? db.deviceId;

  final AppDatabase db;
  final MediaStore mediaStore;

  /// 推送 / 应用依赖顺序。
  static const List<String> tableOrder = [
    'ledgers',
    'members',
    'accounts',
    'categories',
    'tags',
    'ai_profiles',
    'ai_rules',
    'ai_memories',
    'recurring_rules',
    'budgets',
    'savings_goals',
    'savings_entries',
    'item_types',
    'items',
    'item_logs',
    'bills',
    'bill_tags',
    'refunds',
    'moments',
    'attachments',
  ];

  static const Map<String, int> _rank = {
    'ledgers': 0,
    'members': 1,
    'accounts': 2,
    'categories': 3,
    'tags': 4,
    'ai_profiles': 5,
    'ai_rules': 6,
    'ai_memories': 7,
    'recurring_rules': 8,
    'budgets': 9,
    'savings_goals': 10,
    'savings_entries': 11,
    'item_types': 12,
    'items': 13,
    'item_logs': 14,
    'bills': 15,
    'bill_tags': 16,
    'refunds': 17,
    'moments': 18,
    'attachments': 19,
  };

  int _nowSec() => DateTime.now().millisecondsSinceEpoch ~/ 1000;

  Variable<Object> _var(Object? value) {
    if (value == null) return const Variable<Object>(null);
    if (value is int) return Variable<int>(value);
    if (value is double) return Variable<double>(value);
    if (value is String) return Variable<String>(value);
    if (value is bool) return Variable<bool>(value);
    return Variable<Object>(value);
  }

  List<Variable> _vars(List<Object?> args) => [for (final a in args) _var(a)];

  Future<List<Map<String, dynamic>>> _query(
    String sql, [
    List<Object?> args = const [],
  ]) async {
    final rows =
        await db.customSelect(sql, variables: _vars(args)).get();
    return [for (final r in rows) Map<String, dynamic>.from(r.data)];
  }

  Future<void> _run(String sql, [List<Object?> args = const []]) =>
      db.customStatement(sql, args);

  TableInfo _tableInfo(String table) {
    switch (table) {
      case 'ledgers':
        return db.ledgers;
      case 'members':
        return db.members;
      case 'categories':
        return db.categories;
      case 'tags':
        return db.tags;
      case 'bills':
        return db.bills;
      case 'bill_tags':
        return db.billTags;
      case 'refunds':
        return db.refunds;
      case 'attachments':
        return db.attachments;
      case 'recurring_rules':
        return db.recurringRules;
      case 'accounts':
        return db.accounts;
      case 'budgets':
        return db.budgets;
      case 'savings_goals':
        return db.savingsGoals;
      case 'savings_entries':
        return db.savingsEntries;
      case 'item_types':
        return db.itemTypes;
      case 'items':
        return db.items;
      case 'item_logs':
        return db.itemLogs;
      case 'ai_profiles':
        return db.aiProfiles;
      case 'ai_rules':
        return db.aiRules;
      case 'ai_memories':
        return db.aiMemories;
      case 'moments':
        return db.moments;
      default:
        throw ArgumentError.value(table, 'table');
    }
  }

  void _markDirty(Set<String> tables) {
    if (tables.isEmpty) return;
    db.markTablesUpdated([
      for (final t in tables)
        if (_rank.containsKey(t)) _tableInfo(t),
    ]);
  }

  Future<Map<String, dynamic>?> _row(String table, String uuid) async {
    final rows = await _query('SELECT * FROM $table WHERE uuid = ? LIMIT 1', [uuid]);
    return rows.isEmpty ? null : rows.first;
  }

  Future<int?> _idForUuid(String table, String? uuid) async {
    if (uuid == null || uuid.isEmpty) return null;
    final rows = await _query('SELECT id FROM $table WHERE uuid = ? LIMIT 1', [uuid]);
    return rows.isEmpty ? null : (rows.first['id'] as num).toInt();
  }

  /// 账单 / 周期规则的账户：优先按 `account_uuid`；老客户端没有这个字段时按账户名在本账本里匹配。
  Future<int?> _resolveAccountId(
    int ledgerId,
    Map<String, dynamic> data, {
    required bool exact,
  }) async {
    final byUuid = await _idForUuid('accounts', _str(data, 'account_uuid'));
    if (byUuid != null || exact) return byUuid;
    final name = (_str(data, 'account') ?? '').trim();
    if (name.isEmpty) return null;
    final rows = await _query(
      'SELECT id FROM accounts WHERE ledger_id = ? AND name = ? AND deleted_at IS NULL ORDER BY id LIMIT 1',
      [ledgerId, name],
    );
    return rows.isEmpty ? null : (rows.first['id'] as num).toInt();
  }

  Future<Map<String, dynamic>?> attachmentRowByUuid(String uuid) =>
      _row('attachments', uuid);

  Future<String?> metaGet(String key) async {
    final rows = await _query('SELECT value FROM sync_meta WHERE key = ? LIMIT 1', [key]);
    return rows.isEmpty ? null : rows.first['value'] as String?;
  }

  Future<void> metaSet(String key, String value) =>
      _run('INSERT OR REPLACE INTO sync_meta (key, value) VALUES (?, ?)', [key, value]);

  Future<void> metaDelete(String key) =>
      _run('DELETE FROM sync_meta WHERE key = ?', [key]);

  Future<int?> _localLedgerId(String? ledgerUuid) async {
    final direct = await _idForUuid('ledgers', ledgerUuid);
    if (direct != null) return direct;
    final rows = await _query('SELECT id FROM ledgers ORDER BY id LIMIT 1');
    return rows.isEmpty ? null : (rows.first['id'] as num).toInt();
  }

  // ---------------------------------------------------------------------------
  // 编码：本地行 → 协议记录
  // ---------------------------------------------------------------------------

  /// [only] 给出时只查用得到的编号（表名 → id），大账本分批导出时不必每批都读整表。
  Future<_IdMaps> _loadIdMaps([Map<String, Set<int>>? only]) async {
    Future<Map<int, String>> load(String table) async {
      final ids = only?[table];
      if (only != null && ids == null) return const {};
      final rows = await _query(
        'SELECT id, uuid FROM $table${ids == null ? '' : ' WHERE id IN (${ids.join(', ')})'}',
      );
      return {
        for (final r in rows) (r['id'] as num).toInt(): r['uuid'] as String,
      };
    }

    return _IdMaps(
      ledgers: await load('ledgers'),
      members: await load('members'),
      categories: await load('categories'),
      tags: await load('tags'),
      bills: await load('bills'),
      refunds: await load('refunds'),
      recurringRules: await load('recurring_rules'),
      accounts: await load('accounts'),
      savingsGoals: await load('savings_goals'),
      items: await load('items'),
      itemTypes: await load('item_types'),
      moments: await load('moments'),
    );
  }

  String _iconShaFromRef(String ref) {
    final base = p.basenameWithoutExtension(ref.trim());
    return base;
  }

  String _encodeIconRef(String iconType, String ref) =>
      iconType == 'custom' ? _iconShaFromRef(ref) : ref;

  String _decodeIconRef(String iconType, String ref) {
    if (iconType != 'custom') return ref;
    if (ref.contains('/')) return ref;
    if (ref.isEmpty) return ref;
    return 'media/icons/$ref.png';
  }

  bool _asBool(Object? value) {
    if (value is bool) return value;
    if (value is num) return value != 0;
    return false;
  }

  String _isoFromSec(Object? value) {
    final sec = (value as num?)?.toInt() ?? 0;
    return isoFromEpochSeconds(sec);
  }

  String? _isoOrNull(Object? value) {
    final sec = (value as num?)?.toInt();
    return sec == null ? null : isoFromEpochSeconds(sec);
  }

  List<String> _decodeTagUuids(Object? raw) {
    if (raw is List) return [for (final item in raw) item.toString()];
    if (raw is String && raw.trim().isNotEmpty) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is List) {
          return [for (final item in decoded) item.toString()];
        }
      } catch (_) {}
    }
    return const [];
  }

  String _encodeTagUuids(Object? raw) {
    if (raw == null) return '[]';
    if (raw is List) {
      return jsonEncode([for (final item in raw) item.toString()]);
    }
    final s = raw.toString().trim();
    if (s.isEmpty) return '[]';
    if (s.startsWith('[')) {
      try {
        final decoded = jsonDecode(s);
        if (decoded is List) {
          return jsonEncode([for (final item in decoded) item.toString()]);
        }
      } catch (_) {}
    }
    return jsonEncode([s]);
  }

  Map<String, dynamic> _encodeData(
    String table,
    Map<String, dynamic> row,
    _IdMaps maps,
  ) {
    final data = <String, dynamic>{};
    final created = row['created_at'];
    if (created is num) data['created_at'] = isoFromEpochSeconds(created.toInt());
    switch (table) {
      case 'ledgers':
        data['name'] = row['name'];
        data['currency'] = row['currency'];
      case 'members':
        data['ledger_uuid'] = maps.ledgers[row['ledger_id']] ?? '';
        data['name'] = row['name'];
        data['color_slot'] = row['color_slot'];
        data['sort_order'] = row['sort_order'];
        data['is_default'] = _asBool(row['is_default']);
      case 'accounts':
        data['ledger_uuid'] = maps.ledgers[row['ledger_id']] ?? '';
        data['name'] = row['name'];
        data['kind'] = row['kind'];
        data['note'] = row['note'];
        data['member_uuid'] =
            row['member_id'] == null ? null : maps.members[row['member_id']];
        data['initial_balance'] = row['initial_balance'] ?? 0;
        data['color_slot'] = row['color_slot'];
        data['sort'] = row['sort'];
        data['archived'] = _asBool(row['archived']);
      case 'categories':
        data['ledger_uuid'] = maps.ledgers[row['ledger_id']] ?? '';
        data['parent_uuid'] = row['parent_id'] == null
            ? null
            : maps.categories[row['parent_id']];
        data['kind'] = row['kind'];
        data['name'] = row['name'];
        data['icon_type'] = row['icon_type'];
        data['icon_ref'] = _encodeIconRef(
          row['icon_type'] as String? ?? 'builtin',
          row['icon_ref'] as String? ?? 'other',
        );
        data['color_slot'] = row['color_slot'];
        data['sort'] = row['sort'];
        data['hidden'] = _asBool(row['hidden']);
      case 'tags':
        data['ledger_uuid'] = maps.ledgers[row['ledger_id']] ?? '';
        data['parent_uuid'] = row['parent_id'] == null
            ? null
            : maps.tags[row['parent_id']];
        data['name'] = row['name'];
        data['emoji'] = row['emoji'] ?? '';
        data['color'] = row['color'] ?? '';
        data['color_slot'] = row['color_slot'];
        data['sort'] = row['sort'];
      case 'bills':
        data['ledger_uuid'] = maps.ledgers[row['ledger_id']] ?? '';
        data['type'] = row['type'];
        data['amount'] = row['amount'];
        data['category_uuid'] = row['category_id'] == null
            ? null
            : maps.categories[row['category_id']];
        data['account'] = row['account'];
        data['account_uuid'] =
            row['account_id'] == null ? null : maps.accounts[row['account_id']];
        data['occurred_at'] = _isoFromSec(row['occurred_at']);
        data['note'] = row['note'];
        data['merchant'] = row['merchant'];
        data['title'] = row['title'] ?? '';
        data['member_uuid'] =
            row['member_id'] == null ? null : maps.members[row['member_id']];
        data['reimburse_status'] = row['reimburse_status'] ?? 'none';
        data['reimbursed_amount'] = row['reimbursed_amount'] ?? 0;
        data['reimbursed_at'] = _isoOrNull(row['reimbursed_at']);
        data['reimburse_note'] = row['reimburse_note'] ?? '';
        data['recurring_rule_uuid'] = row['recurring_rule_id'] == null
            ? null
            : maps.recurringRules[row['recurring_rule_id']];
        data['recurring_occurrence'] = row['recurring_occurrence'];
        data['original_amount'] = row['original_amount'] ?? 0;
        data['discount_amount'] = row['discount_amount'] ?? 0;
        data['excluded'] = _asBool(row['excluded']);
        data['main_uuid'] = row['main_uuid'];
      case 'recurring_rules':
        data['ledger_uuid'] = maps.ledgers[row['ledger_id']] ?? '';
        data['enabled'] = _asBool(row['enabled']);
        data['frequency'] = row['frequency'];
        data['every_n'] = row['every_n'];
        data['start_date'] = _isoFromSec(row['start_date']);
        data['end_date'] = _isoOrNull(row['end_date']);
        data['last_occurrence'] = row['last_occurrence'];
        data['type'] = row['type'];
        data['amount'] = row['amount'];
        data['category_uuid'] = row['category_id'] == null
            ? null
            : maps.categories[row['category_id']];
        data['account'] = row['account'];
        data['account_uuid'] =
            row['account_id'] == null ? null : maps.accounts[row['account_id']];
        data['note'] = row['note'];
        data['merchant'] = row['merchant'];
        data['title'] = row['title'] ?? '';
        data['member_uuid'] =
            row['member_id'] == null ? null : maps.members[row['member_id']];
        data['tag_uuids'] = _decodeTagUuids(row['tag_uuids']);
      case 'budgets':
        data['ledger_uuid'] = maps.ledgers[row['ledger_id']] ?? '';
        data['category_uuid'] = row['category_id'] == null
            ? null
            : maps.categories[row['category_id']];
        data['period'] = row['period'];
        data['amount'] = row['amount'];
        data['name'] = row['name'] ?? '';
        data['color_slot'] = row['color_slot'];
        data['sort'] = row['sort'];
      case 'savings_goals':
        data['ledger_uuid'] = maps.ledgers[row['ledger_id']] ?? '';
        data['name'] = row['name'];
        data['target_amount'] = row['target_amount'];
        data['deadline'] = _isoOrNull(row['deadline']);
        data['note'] = row['note'] ?? '';
        data['color_slot'] = row['color_slot'];
        data['sort'] = row['sort'];
        data['archived'] = _asBool(row['archived']);
      case 'savings_entries':
        data['goal_uuid'] = maps.savingsGoals[row['goal_id']] ?? '';
        data['amount'] = row['amount'];
        data['occurred_at'] = _isoFromSec(row['occurred_at']);
        data['note'] = row['note'] ?? '';
      case 'item_types':
        data['ledger_uuid'] = maps.ledgers[row['ledger_id']] ?? '';
        data['name'] = row['name'];
        data['sort'] = row['sort'];
      case 'items':
        data['ledger_uuid'] = maps.ledgers[row['ledger_id']] ?? '';
        data['type_uuid'] = row['type_id'] == null
            ? null
            : maps.itemTypes[row['type_id']];
        data['name'] = row['name'];
        data['brand'] = row['brand'] ?? '';
        data['spec'] = row['spec'] ?? '';
        data['unit'] = row['unit'] ?? '件';
        data['quantity'] = row['quantity'];
        data['total_cost'] = row['total_cost'];
        data['purchased_at'] = _isoFromSec(row['purchased_at']);
        data['channel'] = row['channel'] ?? '';
        data['location'] = row['location'] ?? '';
        data['expiry_at'] = _isoOrNull(row['expiry_at']);
        data['tracking_mode'] = row['tracking_mode'];
        data['used_count'] = row['used_count'];
        data['target_cost'] = row['target_cost'];
        data['color_slot'] = row['color_slot'];
        data['sort'] = row['sort'];
        data['archived'] = _asBool(row['archived']);
      case 'item_logs':
        data['item_uuid'] = maps.items[row['item_id']] ?? '';
        data['kind'] = row['kind'];
        data['delta_quantity'] = row['delta_quantity'];
        data['amount'] = row['amount'];
        data['unit_price'] = row['unit_price'];
        data['note'] = row['note'] ?? '';
        data['occurred_at'] = _isoFromSec(row['occurred_at']);
      case 'ai_profiles':
        data['ledger_uuid'] = maps.ledgers[row['ledger_id']] ?? '';
        data['owner_username'] = row['owner_username'] ?? '';
        data['level'] = row['level'] ?? 'standard';
        data['focus_json'] = row['focus_json'] ?? '[]';
        data['custom_focus'] = row['custom_focus'] ?? '';
        data['auto_learn'] = _asBool(row['auto_learn']);
      case 'ai_rules':
        data['ledger_uuid'] = maps.ledgers[row['ledger_id']] ?? '';
        data['owner_username'] = row['owner_username'] ?? '';
        data['text'] = row['rule_text'] ?? '';
        data['kind'] = row['kind'] ?? 'general';
        data['scope_type'] = row['scope_type'] ?? 'personal';
        data['scope_value'] = row['scope_value'] ?? '';
        data['match_json'] = row['match_json'] ?? '{}';
        data['actions_json'] = row['actions_json'] ?? '{}';
        data['enabled'] = _asBool(row['enabled']);
        data['source'] = row['source'] ?? 'user';
        data['priority'] = row['priority'] ?? 100;
        data['hit_count'] = row['hit_count'] ?? 0;
        data['version'] = row['version'] ?? 1;
      case 'ai_memories':
        data['ledger_uuid'] = maps.ledgers[row['ledger_id']] ?? '';
        data['owner_username'] = row['owner_username'] ?? '';
        data['merchant_key'] = row['merchant_key'] ?? '';
        data['kind'] = row['kind'] ?? 'merchant';
        data['value_json'] = row['value_json'] ?? '{}';
        data['confidence'] = (row['confidence'] as num?)?.toDouble() ?? 0.5;
        data['hit_count'] = row['hit_count'] ?? 0;
        data['state'] = row['state'] ?? 'active';
      case 'moments':
        data['ledger_uuid'] = maps.ledgers[row['ledger_id']] ?? '';
        data['member_uuid'] =
            row['member_id'] == null ? null : maps.members[row['member_id']];
        data['occurred_at'] = _isoFromSec(row['occurred_at']);
        data['kind'] = row['kind'] ?? 'note';
        data['title'] = row['title'] ?? '';
        data['body'] = row['body'] ?? '';
        data['mood'] = row['mood'] ?? '';
        data['source'] = row['source'] ?? '';
        data['extra_json'] = row['extra_json'] ?? '{}';
      case 'bill_tags':
        data['bill_uuid'] = maps.bills[row['bill_id']] ?? '';
        data['tag_uuid'] = maps.tags[row['tag_id']] ?? '';
      case 'refunds':
        data['bill_uuid'] = maps.bills[row['bill_id']] ?? '';
        data['amount'] = row['amount'];
        data['occurred_at'] = _isoFromSec(row['occurred_at']);
        data['reason'] = row['reason'];
      case 'attachments':
        final ownerType = row['owner_type'] as String? ?? 'bill';
        data['owner_type'] = ownerType;
        data['owner_uuid'] = switch (ownerType) {
          'refund' => maps.refunds[row['owner_id']] ?? '',
          'item' => maps.items[row['owner_id']] ?? '',
          'savingsGoal' => maps.savingsGoals[row['owner_id']] ?? '',
          'moment' => maps.moments[row['owner_id']] ?? '',
          _ => maps.bills[row['owner_id']] ?? '',
        };
        data['sha256'] = row['sha256'];
        data['width'] = row['width'];
        data['height'] = row['height'];
        data['sort_key'] = (row['sort_key'] as num?)?.toDouble();
        data['kind'] = row['kind'];
    }
    return data;
  }

  /// 本地时间戳统一是秒；个别旧版本误写过毫秒（约 13 位），这里兜底折算成秒，
  /// 避免生成 5 位年份的 ISO 时间被服务端判为 invalid_record。
  int? _normalizeSec(num? value) {
    if (value == null) return null;
    final v = value.toInt();
    if (v > 100000000000) return v ~/ 1000;
    return v;
  }

  SyncRecord _recordFromRow(
    String table,
    Map<String, dynamic> row,
    _IdMaps maps,
  ) {
    final rev = (row['rev'] as num?)?.toInt() ?? 1;
    final deleted = _normalizeSec(row['deleted_at'] as num?);
    final effectiveUpdated = _pushedUpdatedSec(row);
    return SyncRecord(
      table: table,
      uuid: row['uuid'] as String,
      rev: rev,
      updatedAt: isoFromEpochSeconds(effectiveUpdated),
      deviceId: _pushDeviceId,
      deletedAt: deleted == null ? null : isoFromEpochSeconds(deleted),
      data: _encodeData(table, row, maps),
    );
  }

  /// 推给服务器的更新时间。数据库里只精确到秒：同一秒内对同一行多次修改时，
  /// 用 rev 把它推到递增，避免被当成重复记录。
  int _pushedUpdatedSec(Map<String, dynamic> row) {
    final created = _normalizeSec(row['created_at'] as num?);
    final rev = (row['rev'] as num?)?.toInt() ?? 1;
    var updated = _normalizeSec(row['updated_at'] as num?) ?? _nowSec();
    if (created != null && rev > 1) updated = math.max(updated, created + rev - 1);
    return updated;
  }

  /// 业务表里指向别的表的列（附件的 owner_id 另算）。
  static const Map<String, String> _refColumns = {
    'ledger_id': 'ledgers',
    'member_id': 'members',
    'account_id': 'accounts',
    'category_id': 'categories',
    'recurring_rule_id': 'recurring_rules',
    'bill_id': 'bills',
    'tag_id': 'tags',
    'goal_id': 'savings_goals',
    'item_id': 'items',
    'type_id': 'item_types',
  };

  /// 设备直连用：导出指定的行，结果只含本机有内容的。
  /// 和服务器同步不同，device_id、rev 和时间都取该行自己的值，接力转发时不变。
  Future<Map<(String, String), SyncRecord>> exportRows(Iterable<(String, String)> keys) async {
    final byTable = <String, List<String>>{};
    for (final (table, uuid) in keys) {
      byTable.putIfAbsent(table, () => []).add(uuid);
    }
    return _encodeSelected(byTable, forServer: false);
  }

  // 两种同步共用按需读取的外键映射，服务端仍用本机设备号和递增时间。
  Future<Map<(String, String), SyncRecord>> _encodeSelected(
    Map<String, List<String>> byTable, {
    required bool forServer,
  }) async {
    final rows = <(String, Map<String, dynamic>)>[];
    final ids = <String, Set<int>>{};
    void need(String table, Object? id) {
      if (id is num) ids.putIfAbsent(table, () => {}).add(id.toInt());
    }

    for (final MapEntry(key: table, value: uuids) in byTable.entries) {
      _tableInfo(table); // 不认识的表名直接抛错，不拼进 SQL。
      for (final row in await _query(
        'SELECT * FROM $table WHERE uuid IN (SELECT value FROM json_each(?))',
        [jsonEncode(uuids)],
      )) {
        rows.add((table, row));
        for (final MapEntry(key: column, value: target) in _refColumns.entries) {
          need(target, row[column]);
        }
        need(table, row['parent_id']);
        if (table == 'attachments') {
          need(attachmentOwnerTable(row['owner_type'] as String? ?? 'bill'), row['owner_id']);
        }
      }
    }
    final maps = await _loadIdMaps(ids);
    return {
      for (final (table, row) in rows)
        (table, row['uuid'] as String): forServer ? _recordFromRow(table, row, maps) : SyncRecord(
          table: table,
          uuid: row['uuid'] as String,
          rev: (row['rev'] as num?)?.toInt() ?? 1,
          updatedAt: isoFromEpochSeconds(_normalizeSec(row['updated_at'] as num?) ?? 0),
          deviceId: row['device_id'] as String? ?? '',
          deletedAt: row['deleted_at'] == null
              ? null
              : isoFromEpochSeconds(_normalizeSec(row['deleted_at'] as num?)!),
          data: _encodeData(table, row, maps)
            ..['created_at'] =
                isoFromEpochSeconds(_normalizeSec(row['created_at'] as num?) ?? 0),
        ),
    };
  }

  /// 设备直连用：把一条记录原样写进库（软删除的连同内容一起写）。
  ///
  /// 调用方负责事务和 applying_remote 标记，并保证格式校验过、引用的记录都已存在。
  Future<void> applyExact(SyncRecord record) => _applyOne(record, <String>{}, exact: true);

  /// 直接写表之后通知界面刷新。
  void notifyTables(Set<String> tables) => _markDirty(tables);

  static String attachmentOwnerTable(String ownerType) => switch (ownerType) {
    'refund' => 'refunds',
    'item' => 'items',
    'savingsGoal' => 'savings_goals',
    'moment' => 'moments',
    _ => 'bills',
  };

  Future<int> pendingCount() async {
    final rows = await _query('SELECT COUNT(*) AS c FROM sync_outbox');
    return (rows.first['c'] as num?)?.toInt() ?? 0;
  }

  /// 导出当前所有未删除业务记录（按同步协议格式），用于客户端整库备份。
  Future<List<SyncRecord>> exportAllRecords() async {
    final maps = await _loadIdMaps();
    final records = <SyncRecord>[];
    for (final table in tableOrder) {
      final rows = await _query('SELECT * FROM $table WHERE deleted_at IS NULL');
      for (final row in rows) {
        records.add(_recordFromRow(table, row, maps));
      }
    }
    return records;
  }

  // 首次同步可能整库排队。限制同时物化的原始行和外键映射数量。
  Iterable<List<T>> _batches<T>(Iterable<T> values) sync* {
    var batch = <T>[];
    for (final value in values) {
      batch.add(value);
      if (batch.length == 512) {
        yield batch;
        batch = <T>[];
      }
    }
    if (batch.isNotEmpty) yield batch;
  }

  /// 把 outbox 展开成待推送记录（按表依赖顺序）；硬删除用墓碑记录。
  Future<List<SyncRecord>> pendingRecords() => db.transaction(() async {
    final entries = await _query('SELECT table_name, row_uuid FROM sync_outbox');
    if (entries.isEmpty) return const [];
    final byTable = <String, List<String>>{};
    for (final e in entries) {
      final table = e['table_name'] as String;
      byTable.putIfAbsent(table, () => []).add(e['row_uuid'] as String);
    }
    final records = <SyncRecord>[];
    for (final table in tableOrder) {
      final uuids = byTable[table];
      if (uuids == null) continue;
      for (final batch in _batches(uuids)) {
        final selected = await _encodeSelected({table: batch}, forServer: true);
        for (final uuid in batch) {
          final record = selected[(table, uuid)] ?? await _tombstone(table, uuid);
          if (record != null) {
            records.add(record);
          } else {
            if (handoffDeviceId != null) throw const SyncException('旧设备的待发记录不完整，已暂停交接');
            // 既没有行也没有墓碑：无需推送，清掉队列项。
            await _dequeue(table, uuid);
          }
        }
      }
    }
    if (handoffDeviceId != null && records.length != entries.length) {
      throw const SyncException('旧设备有无法识别的待发记录，已暂停交接');
    }
    return records;
  });

  Future<SyncRecord?> _tombstone(String table, String uuid) async {
    final tomb = await _query(
      'SELECT deleted_at FROM sync_tombstones WHERE table_name = ? AND row_uuid = ? LIMIT 1',
      [table, uuid],
    );
    if (tomb.isEmpty) return null;
    final ms = (tomb.first['deleted_at'] as num?)?.toInt() ?? DateTime.now().millisecondsSinceEpoch;
    final iso = isoUtc(DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true));
    return SyncRecord(
      table: table,
      uuid: uuid,
      rev: 0,
      updatedAt: iso,
      deviceId: _pushDeviceId,
      deletedAt: iso,
    );
  }

  Future<void> _dequeue(String table, String uuid) async {
    await _run('DELETE FROM sync_outbox WHERE table_name = ? AND row_uuid = ?', [table, uuid]);
    await _run('DELETE FROM sync_tombstones WHERE table_name = ? AND row_uuid = ?', [table, uuid]);
  }

  /// 服务器已经答复过的记录出队。推送期间（传图、等网络）又改过的留在队列里，
  /// 下一轮再推；按编号一删了之会把那次修改弄丢。
  Future<void> clearPushed(Iterable<SyncRecord> pushed) async {
    if (pushed.isEmpty) return;
    await db.transaction(() async {
      for (final batch in _batches(pushed)) {
        final byTable = <String, List<String>>{};
        for (final sent in batch) {
          byTable.putIfAbsent(sent.table, () => []).add(sent.uuid);
        }
        final selected = await _encodeSelected(byTable, forServer: true);
        for (final sent in batch) {
          final now = selected[(sent.table, sent.uuid)] ?? await _tombstone(sent.table, sent.uuid);
          final unchanged = now != null && jsonEncode(now.toJson()) == jsonEncode(sent.toJson());
          if (!unchanged && handoffDeviceId != null) throw const SyncException('待发记录已变化，请重新核对');
          if (now == null || unchanged) {
            await _dequeue(sent.table, sent.uuid);
          }
        }
      }
    });
  }

  /// 服务器换了一份数据（从备份恢复过）：本机所有记录重新排队，新旧由服务器按时间裁决。
  Future<void> enqueueAll() async {
    for (final table in tableOrder) {
      await _run(
        'INSERT OR IGNORE INTO sync_outbox (table_name, row_uuid) SELECT ?, uuid FROM $table',
        [table],
      );
    }
  }

  Future<void> clearPendingFor(Iterable<String> uuids) async {
    for (final uuid in uuids) {
      await _run('DELETE FROM sync_outbox WHERE row_uuid = ?', [uuid]);
      await _run('DELETE FROM sync_tombstones WHERE row_uuid = ?', [uuid]);
    }
  }

  Future<void> clearOutboxAndTombstones() async {
    await _run('DELETE FROM sync_outbox');
    await _run('DELETE FROM sync_tombstones');
  }

  /// 切换 / 加入另一本账本前清空本机的业务数据（不产生墓碑和待推送记录）。
  /// 保留同步元数据里的服务器地址与账号信息，由 SyncService 重新写入当前账本信息。
  Future<void> clearLocalBusinessData() async {
    // 直连账本没有服务器副本，清空就等于永久删除。
    if (await metaGet('sync_mode') == 'p2p') throw StateError('设备直连的账本不能清空本机数据');
    const deleteOrder = [
      // 对话里的账单编号只对这份本地数据有效。
      'assistant_messages',
      'ai_memories',
      'ai_rules',
      'ai_profiles',
      'attachments',
      'moments',
      'item_logs',
      'savings_entries',
      'bill_tags',
      'refunds',
      'bills',
      'recurring_rules',
      'items',
      'item_types',
      'savings_goals',
      'budgets',
      'tags',
      'categories',
      'accounts',
      'members',
      'ledgers',
    ];
    await db.applyingRemote(() async {
      for (final table in deleteOrder) {
        await _run('DELETE FROM $table');
      }
      await _run('DELETE FROM sync_outbox');
      await _run('DELETE FROM sync_tombstones');
      await _run(
        "DELETE FROM sync_meta WHERE key IN ('since_seq','last_sync_at','sync_notice','deferred_records','server_epoch')",
      );
    });
    db.markTablesUpdated([
      db.ledgers,
      db.members,
      db.accounts,
      db.categories,
      db.tags,
      db.bills,
      db.billTags,
      db.refunds,
      db.attachments,
      db.recurringRules,
      db.budgets,
      db.savingsGoals,
      db.savingsEntries,
      db.itemTypes,
      db.items,
      db.itemLogs,
      db.aiProfiles,
      db.aiRules,
      db.aiMemories,
      db.moments,
    ]);
  }

  Future<void> enqueueOutbox(String table, String uuid) async {
    await _run(
      'INSERT OR IGNORE INTO sync_outbox (table_name, row_uuid) VALUES (?, ?)',
      [table, uuid],
    );
  }

  // ---------------------------------------------------------------------------
  // 应用远端记录
  // ---------------------------------------------------------------------------

  int _applyRank(SyncRecord r) {
    final base = (_rank[r.table] ?? 99) * 10;
    if ((r.table == 'categories' || r.table == 'tags') &&
        r.data['parent_uuid'] != null &&
        r.data['parent_uuid'].toString().isNotEmpty) {
      return base + 1;
    }
    return base;
  }

  /// 返回这次还写不进去、要留着再试的记录。
  ///
  /// [keepLocalPending]：本机有还没推上去、而且更新的修改时，不让收到的旧版本盖掉。
  /// [settleConflicts]：撞上唯一约束时当场裁决；false 表示先留着，等对方的删除收完。
  Future<List<SyncRecord>> applyRemoteRecords(
    List<SyncRecord> records, {
    bool keepLocalPending = false,
    bool settleConflicts = true,
  }) async {
    if (records.isEmpty) return const [];
    // 同一层里删除的先做，让出唯一约束的位置。
    final sorted = [...records]
      ..sort((a, b) {
        final rank = _applyRank(a).compareTo(_applyRank(b));
        return rank != 0 ? rank : (a.isDeleted ? 0 : 1).compareTo(b.isDeleted ? 0 : 1);
      });
    final deferred = <SyncRecord>[];
    final touched = <String>{};
    await db.applyingRemote(() async {
      for (final record in sorted) {
        final pending = keepLocalPending && await _isPending(record.table, record.uuid);
        if (pending && await _localIsNewer(record)) continue;
        if (!record.isDeleted && _rank.containsKey(record.table)) {
          final rival = await uniqueRival(record);
          if (rival != null) {
            if (!settleConflicts || !await _settle(record, rival, touched)) deferred.add(record);
            continue;
          }
        }
        if (!await _applyOne(record, touched)) {
          deferred.add(record);
        } else if (pending) {
          // 本机那次修改比服务器上的旧，不用再推了。
          await _dequeue(record.table, record.uuid);
        }
      }
      // 被跳过的物品行也要算：它的流水到了一样改变库存和花费。
      if (await recountItems(db, await _itemsOf(records))) touched.add('items');
    });
    _markDirty(touched);
    return deferred;
  }

  /// 这批记录碰到的物品。流水从本机行里查：删除记录可能没带物品编号。
  Future<Set<String>> _itemsOf(List<SyncRecord> records) async {
    final logs = [for (final r in records) if (r.table == 'item_logs') r.uuid];
    return {
      for (final r in records)
        if (r.table == 'items') r.uuid,
      if (logs.isNotEmpty)
        for (final r in await _query(
          'SELECT i.uuid FROM item_logs l JOIN items i ON i.id = l.item_id '
          'WHERE l.uuid IN (SELECT value FROM json_each(?))',
          [jsonEncode(logs)],
        ))
          r['uuid'] as String,
    };
  }

  Future<bool> _isPending(String table, String uuid) async => (await _query(
    'SELECT 1 FROM sync_outbox WHERE table_name = ? AND row_uuid = ?',
    [table, uuid],
  )).isNotEmpty;

  /// 和服务器同一套比法：时间、设备、版本号。
  Future<bool> _localIsNewer(SyncRecord remote) async {
    final local = await _pushedVersion(remote.table, remote.uuid);
    if (local == null) return false;
    var cmp = local.$1.compareTo(_safeSec(remote.updatedAt, 0));
    if (cmp == 0) cmp = _pushDeviceId.compareTo(remote.deviceId);
    if (cmp == 0) cmp = local.$2.compareTo(remote.rev);
    return cmp > 0;
  }

  /// 本机这条推上去时的（更新时间秒，版本号）；不用展开内容，逐条比较也不慢。
  Future<(int, int)?> _pushedVersion(String table, String uuid) async {
    final row = await _row(table, uuid);
    if (row != null) return (_pushedUpdatedSec(row), (row['rev'] as num?)?.toInt() ?? 1);
    final tomb = await _query(
      'SELECT deleted_at FROM sync_tombstones WHERE table_name = ? AND row_uuid = ? LIMIT 1',
      [table, uuid],
    );
    final ms = tomb.isEmpty ? null : tomb.first['deleted_at'] as num?;
    return ms == null ? null : (ms.toInt() ~/ 1000, 0);
  }

  /// 数据库只允许同一分类同一周期有一条预算、同一规则同一期有一笔账。
  /// 返回本机占着这个位置的另一条的编号。服务器同步和设备直连共用。
  Future<String?> uniqueRival(SyncRecord r) async {
    final d = r.data;
    final List<Map<String, dynamic>> rows;
    if (r.table == 'budgets') {
      rows = await _query(
        'SELECT b.uuid FROM budgets b LEFT JOIN categories c ON c.id = b.category_id '
        "WHERE b.deleted_at IS NULL AND b.uuid <> ? AND b.period = ? AND COALESCE(c.uuid, '') = ?",
        [r.uuid, (d['period'] ?? 'monthly') as String, (d['category_uuid'] ?? '') as String],
      );
    } else if (r.table == 'bills' &&
        d['recurring_rule_uuid'] != null &&
        d['recurring_occurrence'] != null) {
      rows = await _query(
        'SELECT b.uuid FROM bills b JOIN recurring_rules r ON r.id = b.recurring_rule_id '
        'WHERE b.deleted_at IS NULL AND b.uuid <> ? AND r.uuid = ? AND b.recurring_occurrence = ?',
        [r.uuid, d['recurring_rule_uuid'] as String, d['recurring_occurrence'] as String],
      );
    } else {
      return null;
    }
    return rows.isEmpty ? null : rows.first['uuid'] as String;
  }

  /// 服务器同步的裁决，规则和设备直连一样：留编号小的那条，另一条当作删除推上去。
  Future<bool> _settle(SyncRecord incoming, String rivalUuid, Set<String> touched) async {
    final table = incoming.table;
    final now = _nowSec();
    if (incoming.uuid.compareTo(rivalUuid) > 0) {
      final at = math.max(now, _safeSec(incoming.updatedAt, now) + 1);
      final lost = SyncRecord(
        table: table,
        uuid: incoming.uuid,
        rev: incoming.rev + 1,
        updatedAt: isoFromEpochSeconds(at),
        deviceId: db.deviceId,
        deletedAt: isoFromEpochSeconds(at),
        data: incoming.data,
      );
      if (!await _applyOne(lost, touched, exact: true)) return false;
      await enqueueOutbox(table, incoming.uuid);
      return true;
    }
    final rival = await _pushedVersion(table, rivalUuid);
    final at = math.max(now, (rival?.$1 ?? now) + 1);
    await _run(
      'UPDATE $table SET deleted_at = ?, updated_at = ?, rev = rev + 1, device_id = ? WHERE uuid = ?',
      [at, at, db.deviceId, rivalUuid],
    );
    await enqueueOutbox(table, rivalUuid);
    touched.add(table);
    return _applyOne(incoming, touched);
  }

  Future<void> _applyTombstone(String table, SyncRecord record) async {
    final existing = await _row(table, record.uuid);
    if (existing == null) return;
    final updated = _safeSec(record.updatedAt, _nowSec());
    final deleted = _safeSec(record.deletedAt ?? record.updatedAt, updated);
    await _run(
      'UPDATE $table SET deleted_at = ?, updated_at = ?, rev = ?, device_id = ? WHERE uuid = ?',
      [deleted, updated, record.rev, record.deviceId, record.uuid],
    );
  }

  int _safeSec(String? iso, int fallback) {
    if (iso == null || iso.isEmpty) return fallback;
    try {
      return isoToEpochSeconds(iso);
    } catch (_) {
      return fallback;
    }
  }

  Future<void> _writeRow({
    required String table,
    required String uuid,
    required Map<String, Object?> fields,
    required int createdAt,
    required int updatedAt,
    required String deviceId,
    required int rev,
    int? deletedAt,
  }) async {
    final existing = await _row(table, uuid);
    if (existing == null) {
      final columns = <String>[
        'uuid',
        'created_at',
        'updated_at',
        'device_id',
        'rev',
        'deleted_at',
        ...fields.keys,
      ];
      final values = <Object?>[
        uuid,
        createdAt,
        updatedAt,
        deviceId,
        rev,
        deletedAt,
        ...fields.values,
      ];
      await _run(
        'INSERT INTO $table (${columns.join(', ')}) VALUES (${List.filled(columns.length, '?').join(', ')})',
        values,
      );
    } else {
      final assignments = <String>[
        'created_at = ?',
        'updated_at = ?',
        'device_id = ?',
        'rev = ?',
        'deleted_at = ?',
        for (final key in fields.keys) '$key = ?',
      ];
      await _run(
        'UPDATE $table SET ${assignments.join(', ')} WHERE uuid = ?',
        [
          createdAt,
          updatedAt,
          deviceId,
          rev,
          deletedAt,
          ...fields.values,
          uuid,
        ],
      );
    }
  }

  String? _str(Map<String, dynamic> data, String key) => data[key]?.toString();

  int? _int(Map<String, dynamic> data, String key) {
    final value = data[key];
    if (value == null) return null;
    if (value is num) return value.toInt();
    return int.tryParse(value.toString());
  }

  double? _double(Map<String, dynamic> data, String key) {
    final value = data[key];
    if (value == null) return null;
    if (value is num) return value.toDouble();
    return double.tryParse(value.toString());
  }

  bool _bool(Map<String, dynamic> data, String key, {bool fallback = false}) {
    final value = data[key];
    if (value == null) return fallback;
    if (value is bool) return value;
    if (value is num) return value != 0;
    final s = value.toString().toLowerCase();
    return s == 'true' || s == '1';
  }

  int _dateSec(Map<String, dynamic> data, String key, {required int fallback}) {
    final value = data[key];
    if (value == null) return fallback;
    if (value is num) return value.toInt();
    try {
      return isoToEpochSeconds(value.toString());
    } catch (_) {
      return fallback;
    }
  }

  int? _nullableDateSec(Map<String, dynamic> data, String key) {
    final value = data[key];
    if (value == null) return null;
    if (value is num) return value.toInt();
    final s = value.toString().trim();
    if (s.isEmpty) return null;
    try {
      return isoToEpochSeconds(s);
    } catch (_) {
      return null;
    }
  }

  /// 本机没见过的已删除物品流水也要存下来：花费重算靠它解释差额，少了各设备结果不一样。
  /// 物品还没拉到时和别的流水一样先暂存，一轮结束仍没有物品才丢弃。内容不全的照旧忽略。
  Future<bool> _keepsDeleted(SyncRecord r) async =>
      r.table == 'item_logs' &&
      r.data['item_uuid'] != null &&
      r.data['kind'] != null &&
      r.data['amount'] != null &&
      await _row(r.table, r.uuid) == null;

  /// [exact]（设备直连）：不做任何兼容推断，写进去的和收到的逐字段一致，
  /// 否则两台设备版本相同、内容却不同。
  Future<bool> _applyOne(
    SyncRecord record,
    Set<String> touched, {
    bool exact = false,
  }) async {
    final table = record.table;
    if (!_rank.containsKey(table)) return true;
    if (record.uuid.isEmpty) return true;
    if (record.isDeleted && !exact && !await _keepsDeleted(record)) {
      await _applyTombstone(table, record);
      touched.add(table);
      return true;
    }

    final data = record.data;
    final existing = await _row(table, record.uuid);
    final updatedAt = _safeSec(record.updatedAt, _nowSec());
    final dataCreated = _dateSec(data, 'created_at', fallback: updatedAt);
    final deletedAt = record.isDeleted ? _safeSec(record.deletedAt, updatedAt) : null;
    final createdAt = existing == null || exact
        ? dataCreated
        : (existing['created_at'] as num?)?.toInt() ?? dataCreated;

    switch (table) {
      case 'ledgers':
        final name = _str(data, 'name') ?? '我们的账本';
        final currency = _str(data, 'currency') ?? 'CNY';
        if (existing == null) {
          final locals = await _query('SELECT id FROM ledgers ORDER BY id LIMIT 1');
          if (locals.isNotEmpty) {
            await _run(
              'UPDATE ledgers SET uuid = ?, name = ?, currency = ?, updated_at = ?, device_id = ?, rev = ?, deleted_at = NULL WHERE id = ?',
              [record.uuid, name, currency, updatedAt, record.deviceId, record.rev, locals.first['id']],
            );
            touched.add(table);
            return true;
          }
        }
        await _writeRow(
          table: table,
          uuid: record.uuid,
          fields: {'name': name, 'currency': currency},
          createdAt: createdAt,
          updatedAt: updatedAt,
          deviceId: record.deviceId,
          rev: record.rev,
          deletedAt: deletedAt,
        );
        touched.add(table);
        return true;
      case 'members':
        final ledgerId = await _localLedgerId(_str(data, 'ledger_uuid'));
        if (ledgerId == null) return false;
        await _writeRow(
          table: table,
          uuid: record.uuid,
          fields: {
            'ledger_id': ledgerId,
            'name': _str(data, 'name') ?? '',
            'color_slot': _int(data, 'color_slot') ?? 0,
            'sort_order': _int(data, 'sort_order') ?? 0,
            'is_default': _bool(data, 'is_default') ? 1 : 0,
          },
          createdAt: createdAt,
          updatedAt: updatedAt,
          deviceId: record.deviceId,
          rev: record.rev,
          deletedAt: deletedAt,
        );
        touched.add(table);
        return true;
      case 'accounts':
        final ledgerId = await _localLedgerId(_str(data, 'ledger_uuid'));
        if (ledgerId == null) return false;
        final memberUuid = _str(data, 'member_uuid');
        final memberId = (memberUuid != null && memberUuid.isNotEmpty)
            ? await _idForUuid('members', memberUuid)
            : null;
        final rawKind = _str(data, 'kind') ?? 'other';
        await _writeRow(
          table: table,
          uuid: record.uuid,
          fields: {
            'ledger_id': ledgerId,
            'name': _str(data, 'name') ?? '',
            'kind': AccountKind.values.any((e) => e.name == rawKind) ? rawKind : 'other',
            'note': _str(data, 'note') ?? '',
            'member_id': memberId,
            'initial_balance': _int(data, 'initial_balance') ?? 0,
            'color_slot': _int(data, 'color_slot') ?? 0,
            'sort': _int(data, 'sort') ?? 0,
            'archived': _bool(data, 'archived') ? 1 : 0,
          },
          createdAt: createdAt,
          updatedAt: updatedAt,
          deviceId: record.deviceId,
          rev: record.rev,
          deletedAt: deletedAt,
        );
        touched.add(table);
        return true;
      case 'categories':
        final ledgerId = await _localLedgerId(_str(data, 'ledger_uuid'));
        if (ledgerId == null) return false;
        final parentUuid = _str(data, 'parent_uuid');
        int? parentId;
        if (parentUuid != null && parentUuid.isNotEmpty) {
          parentId = await _idForUuid('categories', parentUuid);
          if (parentId == null) return false;
        }
        final iconType = _str(data, 'icon_type') ?? 'builtin';
        final iconRef = _decodeIconRef(iconType, _str(data, 'icon_ref') ?? 'other');
        await _writeRow(
          table: table,
          uuid: record.uuid,
          fields: {
            'ledger_id': ledgerId,
            'parent_id': parentId,
            'kind': _str(data, 'kind') == 'income' ? 'income' : 'expense',
            'name': _str(data, 'name') ?? '',
            'icon_type': iconType,
            'icon_ref': iconRef,
            'color_slot': _int(data, 'color_slot') ?? 0,
            'sort': _int(data, 'sort') ?? 0,
            'hidden': _bool(data, 'hidden') ? 1 : 0,
          },
          createdAt: createdAt,
          updatedAt: updatedAt,
          deviceId: record.deviceId,
          rev: record.rev,
          deletedAt: deletedAt,
        );
        touched.add(table);
        return true;
      case 'tags':
        final ledgerId = await _localLedgerId(_str(data, 'ledger_uuid'));
        if (ledgerId == null) return false;
        final parentUuid = _str(data, 'parent_uuid');
        int? parentId;
        if (parentUuid != null && parentUuid.isNotEmpty) {
          parentId = await _idForUuid('tags', parentUuid);
          if (parentId == null) return false;
        }
        await _writeRow(
          table: table,
          uuid: record.uuid,
          fields: {
            'ledger_id': ledgerId,
            'parent_id': parentId,
            'name': _str(data, 'name') ?? '',
            'emoji': _str(data, 'emoji') ?? '',
            'color': _str(data, 'color') ?? '',
            'color_slot': _int(data, 'color_slot') ?? 0,
            'sort': _int(data, 'sort') ?? 0,
          },
          createdAt: createdAt,
          updatedAt: updatedAt,
          deviceId: record.deviceId,
          rev: record.rev,
          deletedAt: deletedAt,
        );
        touched.add(table);
        return true;
      case 'recurring_rules':
        final ledgerId = await _localLedgerId(_str(data, 'ledger_uuid'));
        if (ledgerId == null) return false;
        final categoryUuid = _str(data, 'category_uuid');
        int? categoryId;
        if (categoryUuid != null && categoryUuid.isNotEmpty) {
          categoryId = await _idForUuid('categories', categoryUuid);
          if (categoryId == null) return false;
        }
        final memberUuid = _str(data, 'member_uuid');
        int? memberId;
        if (memberUuid != null && memberUuid.isNotEmpty) {
          memberId = await _idForUuid('members', memberUuid);
          if (memberId == null) return false;
        }
        final rawType = _str(data, 'type') ?? 'expense';
        final type = BillType.values.any((e) => e.name == rawType) ? rawType : 'expense';
        final rawFreq = _str(data, 'frequency') ?? 'monthly';
        final frequency = RecurringFrequency.values.any((e) => e.name == rawFreq)
            ? rawFreq
            : 'monthly';
        final everyN = _int(data, 'every_n') ?? 1;
        await _writeRow(
          table: table,
          uuid: record.uuid,
          fields: {
            'ledger_id': ledgerId,
            'enabled': _bool(data, 'enabled', fallback: true) ? 1 : 0,
            'frequency': frequency,
            'every_n': everyN < 1 && !exact ? 1 : everyN,
            'start_date': _dateSec(data, 'start_date', fallback: updatedAt),
            'end_date': _nullableDateSec(data, 'end_date'),
            'last_occurrence': _str(data, 'last_occurrence'),
            'type': type,
            'amount': _int(data, 'amount') ?? 0,
            'category_id': categoryId,
            'account': _str(data, 'account') ?? '',
            'account_id': await _resolveAccountId(ledgerId, data, exact: exact),
            'note': _str(data, 'note') ?? '',
            'merchant': _str(data, 'merchant') ?? '',
            'title': _str(data, 'title') ?? '',
            'member_id': memberId,
            'tag_uuids': _encodeTagUuids(data['tag_uuids']),
          },
          createdAt: createdAt,
          updatedAt: updatedAt,
          deviceId: record.deviceId,
          rev: record.rev,
          deletedAt: deletedAt,
        );
        touched.add(table);
        return true;
      case 'bills':
        final ledgerId = await _localLedgerId(_str(data, 'ledger_uuid'));
        if (ledgerId == null) return false;
        final categoryUuid = _str(data, 'category_uuid');
        int? categoryId;
        if (categoryUuid != null && categoryUuid.isNotEmpty) {
          categoryId = await _idForUuid('categories', categoryUuid);
          if (categoryId == null) return false;
        }
        final memberUuid = _str(data, 'member_uuid');
        int? memberId;
        if (memberUuid != null && memberUuid.isNotEmpty) {
          memberId = await _idForUuid('members', memberUuid);
          if (memberId == null) return false;
        }
        final ruleUuid = _str(data, 'recurring_rule_uuid');
        final ruleId = (ruleUuid != null && ruleUuid.isNotEmpty)
            ? await _idForUuid('recurring_rules', ruleUuid)
            : null;
        final rawType = _str(data, 'type') ?? 'expense';
        final type = BillType.values.any((e) => e.name == rawType) ? rawType : 'expense';
        final rawReimburse = _str(data, 'reimburse_status') ?? 'none';
        final reimburse = ReimburseStatus.values.any((e) => e.name == rawReimburse)
            ? rawReimburse
            : 'none';
        await _writeRow(
          table: table,
          uuid: record.uuid,
          fields: {
            'ledger_id': ledgerId,
            'type': type,
            'amount': _int(data, 'amount') ?? 0,
            'category_id': categoryId,
            'account': _str(data, 'account') ?? '',
            'account_id': await _resolveAccountId(ledgerId, data, exact: exact),
            'occurred_at': _dateSec(data, 'occurred_at', fallback: updatedAt),
            'note': _str(data, 'note') ?? '',
            'merchant': _str(data, 'merchant') ?? '',
            'title': _str(data, 'title') ?? '',
            'member_id': memberId,
            'reimburse_status': reimburse,
            'reimbursed_amount': _int(data, 'reimbursed_amount') ?? 0,
            'reimbursed_at': _nullableDateSec(data, 'reimbursed_at'),
            'reimburse_note': _str(data, 'reimburse_note') ?? '',
            'recurring_rule_id': ruleId,
            'recurring_occurrence': _str(data, 'recurring_occurrence'),
            'original_amount': _int(data, 'original_amount') ?? 0,
            'discount_amount': _int(data, 'discount_amount') ?? 0,
            // v16 之前的版本不带这两项：按没标、没关联。
            'excluded': _bool(data, 'excluded') ? 1 : 0,
            'main_uuid': switch (_str(data, 'main_uuid')) {
              final main? when main.isNotEmpty && main != record.uuid => main,
              _ => null,
            },
          },
          createdAt: createdAt,
          updatedAt: updatedAt,
          deviceId: record.deviceId,
          rev: record.rev,
          deletedAt: deletedAt,
        );
        touched.add(table);
        return true;
      case 'budgets':
        final ledgerId = await _localLedgerId(_str(data, 'ledger_uuid'));
        if (ledgerId == null) return false;
        final categoryUuid = _str(data, 'category_uuid');
        int? categoryId;
        if (categoryUuid != null && categoryUuid.isNotEmpty) {
          categoryId = await _idForUuid('categories', categoryUuid);
          if (categoryId == null) return false;
        }
        final rawPeriod = _str(data, 'period') ?? 'monthly';
        final period = rawPeriod == 'yearly' ? 'yearly' : 'monthly';
        await _writeRow(
          table: table,
          uuid: record.uuid,
          fields: {
            'ledger_id': ledgerId,
            'category_id': categoryId,
            'period': period,
            'amount': _int(data, 'amount') ?? 0,
            'name': _str(data, 'name') ?? '',
            'color_slot': _int(data, 'color_slot') ?? 0,
            'sort': _int(data, 'sort') ?? 0,
          },
          createdAt: createdAt,
          updatedAt: updatedAt,
          deviceId: record.deviceId,
          rev: record.rev,
          deletedAt: deletedAt,
        );
        touched.add(table);
        return true;
      case 'savings_goals':
        final ledgerId = await _localLedgerId(_str(data, 'ledger_uuid'));
        if (ledgerId == null) return false;
        await _writeRow(
          table: table,
          uuid: record.uuid,
          fields: {
            'ledger_id': ledgerId,
            'name': _str(data, 'name') ?? '',
            'target_amount': _int(data, 'target_amount') ?? 0,
            'deadline': _nullableDateSec(data, 'deadline'),
            'note': _str(data, 'note') ?? '',
            'color_slot': _int(data, 'color_slot') ?? 0,
            'sort': _int(data, 'sort') ?? 0,
            'archived': _bool(data, 'archived') ? 1 : 0,
          },
          createdAt: createdAt,
          updatedAt: updatedAt,
          deviceId: record.deviceId,
          rev: record.rev,
          deletedAt: deletedAt,
        );
        touched.add(table);
        return true;
      case 'savings_entries':
        final goalId = await _idForUuid('savings_goals', _str(data, 'goal_uuid'));
        if (goalId == null) return false;
        await _writeRow(
          table: table,
          uuid: record.uuid,
          fields: {
            'goal_id': goalId,
            'amount': _int(data, 'amount') ?? 0,
            'occurred_at': _dateSec(data, 'occurred_at', fallback: updatedAt),
            'note': _str(data, 'note') ?? '',
          },
          createdAt: createdAt,
          updatedAt: updatedAt,
          deviceId: record.deviceId,
          rev: record.rev,
          deletedAt: deletedAt,
        );
        touched.add(table);
        return true;
      case 'item_types':
        final ledgerId = await _localLedgerId(_str(data, 'ledger_uuid'));
        if (ledgerId == null) return false;
        await _writeRow(
          table: table,
          uuid: record.uuid,
          fields: {
            'ledger_id': ledgerId,
            'name': _str(data, 'name') ?? '',
            'sort': _int(data, 'sort') ?? 0,
          },
          createdAt: createdAt,
          updatedAt: updatedAt,
          deviceId: record.deviceId,
          rev: record.rev,
          deletedAt: deletedAt,
        );
        touched.add(table);
        return true;
      case 'items':
        final ledgerId = await _localLedgerId(_str(data, 'ledger_uuid'));
        if (ledgerId == null) return false;
        final typeUuid = _str(data, 'type_uuid');
        int? typeId;
        if (typeUuid != null && typeUuid.isNotEmpty) {
          typeId = await _idForUuid('item_types', typeUuid);
          if (typeId == null) return false;
        }
        final rawMode = _str(data, 'tracking_mode') ?? 'count';
        final mode = rawMode == 'days' ? 'days' : 'count';
        await _writeRow(
          table: table,
          uuid: record.uuid,
          fields: {
            'ledger_id': ledgerId,
            'type_id': typeId,
            'name': _str(data, 'name') ?? '',
            'brand': _str(data, 'brand') ?? '',
            'spec': _str(data, 'spec') ?? '',
            'unit': _str(data, 'unit') ?? '件',
            'quantity': _int(data, 'quantity') ?? 0,
            'total_cost': _int(data, 'total_cost') ?? 0,
            'purchased_at': _dateSec(data, 'purchased_at', fallback: updatedAt),
            'channel': _str(data, 'channel') ?? '',
            'location': _str(data, 'location') ?? '',
            'expiry_at': _nullableDateSec(data, 'expiry_at'),
            'tracking_mode': mode,
            'used_count': _int(data, 'used_count') ?? 0,
            'target_cost': _int(data, 'target_cost') ?? 0,
            'color_slot': _int(data, 'color_slot') ?? 0,
            'sort': _int(data, 'sort') ?? 0,
            'archived': _bool(data, 'archived') ? 1 : 0,
          },
          createdAt: createdAt,
          updatedAt: updatedAt,
          deviceId: record.deviceId,
          rev: record.rev,
          deletedAt: deletedAt,
        );
        touched.add(table);
        return true;
      case 'item_logs':
        final itemId = await _idForUuid('items', _str(data, 'item_uuid'));
        if (itemId == null) return false;
        await _writeRow(
          table: table,
          uuid: record.uuid,
          fields: {
            'item_id': itemId,
            'kind': _str(data, 'kind') ?? 'buy',
            'delta_quantity': _int(data, 'delta_quantity') ?? 0,
            'amount': _int(data, 'amount') ?? 0,
            'unit_price': _int(data, 'unit_price') ?? 0,
            'note': _str(data, 'note') ?? '',
            'occurred_at': _dateSec(data, 'occurred_at', fallback: updatedAt),
          },
          createdAt: createdAt,
          updatedAt: updatedAt,
          deviceId: record.deviceId,
          rev: record.rev,
          deletedAt: deletedAt,
        );
        touched.add(table);
        return true;
      case 'ai_profiles':
        final ledgerId = await _localLedgerId(_str(data, 'ledger_uuid'));
        if (ledgerId == null) return false;
        await _writeRow(
          table: table,
          uuid: record.uuid,
          fields: {
            'ledger_id': ledgerId,
            'owner_username': _str(data, 'owner_username') ?? '',
            'level': _str(data, 'level') ?? 'standard',
            'focus_json': _str(data, 'focus_json') ?? '[]',
            'custom_focus': _str(data, 'custom_focus') ?? '',
            'auto_learn': _bool(data, 'auto_learn', fallback: true) ? 1 : 0,
          },
          createdAt: createdAt,
          updatedAt: updatedAt,
          deviceId: record.deviceId,
          rev: record.rev,
          deletedAt: deletedAt,
        );
        touched.add(table);
        return true;
      case 'ai_rules':
        final ledgerId = await _localLedgerId(_str(data, 'ledger_uuid'));
        if (ledgerId == null) return false;
        await _writeRow(
          table: table,
          uuid: record.uuid,
          fields: {
            'ledger_id': ledgerId,
            'owner_username': _str(data, 'owner_username') ?? '',
            'rule_text': _str(data, 'text') ?? '',
            'kind': _str(data, 'kind') ?? 'general',
            'scope_type': _str(data, 'scope_type') ?? 'personal',
            'scope_value': _str(data, 'scope_value') ?? '',
            'match_json': _str(data, 'match_json') ?? '{}',
            'actions_json': _str(data, 'actions_json') ?? '{}',
            'enabled': _bool(data, 'enabled', fallback: true) ? 1 : 0,
            'source': _str(data, 'source') ?? 'user',
            'priority': _int(data, 'priority') ?? 100,
            'hit_count': _int(data, 'hit_count') ?? 0,
            'version': _int(data, 'version') ?? 1,
          },
          createdAt: createdAt,
          updatedAt: updatedAt,
          deviceId: record.deviceId,
          rev: record.rev,
          deletedAt: deletedAt,
        );
        touched.add(table);
        return true;
      case 'ai_memories':
        final ledgerId = await _localLedgerId(_str(data, 'ledger_uuid'));
        if (ledgerId == null) return false;
        await _writeRow(
          table: table,
          uuid: record.uuid,
          fields: {
            'ledger_id': ledgerId,
            'owner_username': _str(data, 'owner_username') ?? '',
            'merchant_key': _str(data, 'merchant_key') ?? '',
            'kind': _str(data, 'kind') ?? 'merchant',
            'value_json': _str(data, 'value_json') ?? '{}',
            'confidence': _double(data, 'confidence') ?? 0.5,
            'hit_count': _int(data, 'hit_count') ?? 0,
            'state': _str(data, 'state') ?? 'active',
          },
          createdAt: createdAt,
          updatedAt: updatedAt,
          deviceId: record.deviceId,
          rev: record.rev,
          deletedAt: deletedAt,
        );
        touched.add(table);
        return true;
      case 'moments':
        final ledgerId = await _localLedgerId(_str(data, 'ledger_uuid'));
        if (ledgerId == null) return false;
        final memberUuid = _str(data, 'member_uuid');
        final memberId = (memberUuid != null && memberUuid.isNotEmpty)
            ? await _idForUuid('members', memberUuid)
            : null;
        await _writeRow(
          table: table,
          uuid: record.uuid,
          fields: {
            'ledger_id': ledgerId,
            'member_id': memberId,
            'occurred_at': _dateSec(data, 'occurred_at', fallback: updatedAt),
            'kind': _str(data, 'kind') ?? 'note',
            'title': _str(data, 'title') ?? '',
            'body': _str(data, 'body') ?? '',
            'mood': _str(data, 'mood') ?? '',
            'source': _str(data, 'source') ?? '',
            'extra_json': _str(data, 'extra_json') ?? '{}',
          },
          createdAt: createdAt,
          updatedAt: updatedAt,
          deviceId: record.deviceId,
          rev: record.rev,
          deletedAt: deletedAt,
        );
        touched.add(table);
        return true;
      case 'bill_tags':
        final billId = await _idForUuid('bills', _str(data, 'bill_uuid'));
        final tagId = await _idForUuid('tags', _str(data, 'tag_uuid'));
        if (billId == null || tagId == null) return false;
        await _writeRow(
          table: table,
          uuid: record.uuid,
          fields: {'bill_id': billId, 'tag_id': tagId},
          createdAt: createdAt,
          updatedAt: updatedAt,
          deviceId: record.deviceId,
          rev: record.rev,
          deletedAt: deletedAt,
        );
        touched.add(table);
        return true;
      case 'refunds':
        final billId = await _idForUuid('bills', _str(data, 'bill_uuid'));
        if (billId == null) return false;
        await _writeRow(
          table: table,
          uuid: record.uuid,
          fields: {
            'bill_id': billId,
            'amount': _int(data, 'amount') ?? 0,
            'occurred_at': _dateSec(data, 'occurred_at', fallback: updatedAt),
            'reason': _str(data, 'reason') ?? '',
          },
          createdAt: createdAt,
          updatedAt: updatedAt,
          deviceId: record.deviceId,
          rev: record.rev,
          deletedAt: deletedAt,
        );
        touched.add(table);
        return true;
      case 'attachments':
        final ownerTypeRaw = _str(data, 'owner_type') ?? 'bill';
        final ownerType = switch (ownerTypeRaw) {
          'refund' => 'refund',
          'item' => 'item',
          'savingsGoal' || 'savings_goal' => 'savingsGoal',
          'moment' => 'moment',
          _ => 'bill',
        };
        final ownerTable = attachmentOwnerTable(ownerType);
        final ownerId = await _idForUuid(ownerTable, _str(data, 'owner_uuid'));
        if (ownerId == null) return false;
        final sha = _str(data, 'sha256') ?? '';
        String originalPath;
        String thumbPath;
        if (existing != null && existing['sha256'] == sha) {
          originalPath = existing['original_path'] as String;
          thumbPath = existing['thumb_path'] as String;
        } else {
          final peers = sha.isEmpty
              ? const <Map<String, dynamic>>[]
              : await _query(
                  'SELECT original_path, thumb_path FROM attachments WHERE sha256 = ? LIMIT 1',
                  [sha],
                );
          if (peers.isNotEmpty) {
            originalPath = peers.first['original_path'] as String;
            thumbPath = peers.first['thumb_path'] as String;
          } else {
            final prefix = sha.length >= 2 ? sha.substring(0, 2) : '00';
            originalPath = 'media/originals/$prefix/$sha.jpg';
            thumbPath = 'media/thumbs/$sha.jpg';
          }
        }
        await _writeRow(
          table: table,
          uuid: record.uuid,
          fields: {
            'owner_type': ownerType,
            'owner_id': ownerId,
            'sha256': sha,
            'original_path': originalPath,
            'thumb_path': thumbPath,
            'width': _int(data, 'width'),
            'height': _int(data, 'height'),
            'sort_key': _double(data, 'sort_key') ?? 0.0,
            'kind': _str(data, 'kind') ?? 'other',
          },
          createdAt: createdAt,
          updatedAt: updatedAt,
          deviceId: record.deviceId,
          rev: record.rev,
          deletedAt: deletedAt,
        );
        touched.add(table);
        return true;
    }
    return true;
  }

  // ---------------------------------------------------------------------------
  // 首次登录：账本 / 成员 / 分类 / 标签合并与首批上传队列
  // ---------------------------------------------------------------------------

  Future<void> prepareLedgerForLogin({
    required String ledgerUuid,
    required String ledgerName,
  }) async {
    await db.applyingRemote(() async {
      final now = _nowSec();
      final existing = await _row('ledgers', ledgerUuid);
      if (existing != null) {
        await _run(
          'UPDATE ledgers SET name = ?, deleted_at = NULL WHERE uuid = ?',
          [ledgerName, ledgerUuid],
        );
      } else {
        final locals = await _query('SELECT id FROM ledgers ORDER BY id LIMIT 1');
        if (locals.isNotEmpty) {
          await _run(
            'UPDATE ledgers SET uuid = ?, name = ?, deleted_at = NULL, updated_at = ? WHERE id = ?',
            [ledgerUuid, ledgerName, now, locals.first['id']],
          );
        } else {
          await _run(
            'INSERT INTO ledgers (uuid, created_at, updated_at, device_id, rev, deleted_at, name, currency) VALUES (?, ?, ?, ?, 1, NULL, ?, ?)',
            [ledgerUuid, now, now, db.deviceId, ledgerName, 'CNY'],
          );
        }
      }
    });
    _markDirty({'ledgers'});
  }

  Future<MergeOutcome> mergeLocalDataAfterFirstPull({
    required LoginResult login,
    required Map<String, Set<String>> remoteUuids,
    bool keepOtherMembers = false,
  }) async {
    final now = _nowSec();
    var matchedCategories = 0;
    var matchedTags = 0;
    var otherMemberMissing = false;
    var uploadCount = 0;

    Set<String> remote(String table) => remoteUuids[table] ?? const <String>{};

    await db.applyingRemote(() async {
      await _run('DELETE FROM sync_outbox');
      await _run('DELETE FROM sync_tombstones');

      // --- 账本 ---
      var ledgerId = await _idForUuid('ledgers', login.ledgerUuid);
      if (ledgerId == null) {
        final locals = await _query('SELECT id FROM ledgers ORDER BY id LIMIT 1');
        if (locals.isNotEmpty) {
          ledgerId = (locals.first['id'] as num).toInt();
          await _run(
            'UPDATE ledgers SET uuid = ?, name = ?, deleted_at = NULL, updated_at = ? WHERE id = ?',
            [login.ledgerUuid, login.ledgerName, now, ledgerId],
          );
        } else {
          await _run(
            'INSERT INTO ledgers (uuid, created_at, updated_at, device_id, rev, deleted_at, name, currency) VALUES (?, ?, ?, ?, 1, NULL, ?, ?)',
            [login.ledgerUuid, now, now, db.deviceId, login.ledgerName, 'CNY'],
          );
          ledgerId = await _idForUuid('ledgers', login.ledgerUuid);
        }
      }
      if (ledgerId == null) throw StateError('无法准备本地账本');

      // --- 成员：旧的本机「我 / 她」映射到服务端成员，然后删除（不产生墓碑） ---
      final memberRemoteUuids = remote('members');
      final allMembers = await _query('SELECT * FROM members ORDER BY id');
      final activeMembers =
          allMembers.where((m) => m['deleted_at'] == null).toList();

      Map<String, dynamic>? meRow;
      for (final m in activeMembers) {
        if (m['uuid'] == login.memberUuid) meRow = m;
      }
      if (meRow == null) {
        await _run(
          'INSERT INTO members (uuid, created_at, updated_at, device_id, rev, deleted_at, ledger_id, name, color_slot, sort_order, is_default) VALUES (?, ?, ?, ?, 1, NULL, ?, ?, 0, 0, 1)',
          [login.memberUuid, now, now, db.deviceId, ledgerId, login.display],
        );
        meRow = await _row('members', login.memberUuid);
      }
      final meId = (meRow!['id'] as num).toInt();

      int? otherId;
      for (final m in activeMembers) {
        final uuid = m['uuid'] as String;
        if (uuid != login.memberUuid && memberRemoteUuids.contains(uuid)) {
          otherId ??= (m['id'] as num).toInt();
        }
      }

      final localMembers = activeMembers
          .where((m) =>
              !memberRemoteUuids.contains(m['uuid']) &&
              m['uuid'] != login.memberUuid)
          .toList();
      int? defaultLocalId;
      for (final m in localMembers) {
        if (_asBool(m['is_default']) || m['name'] == '我') {
          defaultLocalId ??= (m['id'] as num).toInt();
        }
      }
      defaultLocalId ??=
          localMembers.isNotEmpty ? (localMembers.first['id'] as num).toInt() : null;
      final keptMembers = <String>[];
      for (final m in localMembers) {
        final oldId = (m['id'] as num).toInt();
        final isDefault = oldId == defaultLocalId;
        if (!isDefault && keepOtherMembers) {
          keptMembers.add(m['uuid'] as String);
          continue;
        }
        final targetId = isDefault ? meId : (otherId ?? meId);
        if (!isDefault && otherId == null) {
          final count = await _query(
            'SELECT COUNT(*) AS c FROM bills WHERE member_id = ?',
            [oldId],
          );
          if (((count.first['c'] as num?)?.toInt() ?? 0) > 0) {
            otherMemberMissing = true;
          }
        }
        await _run(
          'UPDATE bills SET member_id = ?, updated_at = ?, rev = rev + 1 WHERE member_id = ?',
          [targetId, now, oldId],
        );
        await _run(
          'UPDATE recurring_rules SET member_id = ?, updated_at = ?, rev = rev + 1 WHERE member_id = ?',
          [targetId, now, oldId],
        );
        await _run(
          'UPDATE accounts SET member_id = ?, updated_at = ?, rev = rev + 1 WHERE member_id = ?',
          [targetId, now, oldId],
        );
        await _run('DELETE FROM members WHERE id = ?', [oldId]);
      }
      await _run(
        'UPDATE members SET is_default = CASE WHEN id = ? THEN 1 ELSE 0 END WHERE deleted_at IS NULL',
        [meId],
      );

      // --- 分类：按 (kind, 父分类名, 名称) 对上服务端分类 ---
      final allCats = await _query('SELECT * FROM categories WHERE deleted_at IS NULL');
      final catNameById = {
        for (final c in allCats) (c['id'] as num).toInt(): c['name'] as String,
      };
      final catRemoteUuids = remote('categories');
      final remoteCats =
          allCats.where((c) => catRemoteUuids.contains(c['uuid'])).toList();
      String catKey(String kind, String parentName, String name) =>
          '$kind|$parentName|$name';
      final remoteLookup = <String, int>{};
      for (final rc in remoteCats) {
        final parentId = rc['parent_id'] == null ? null : (rc['parent_id'] as num).toInt();
        final parentName = parentId == null ? '' : (catNameById[parentId] ?? '');
        remoteLookup[catKey(
          rc['kind'] as String? ?? 'expense',
          parentName,
          rc['name'] as String? ?? '',
        )] = (rc['id'] as num).toInt();
      }
      final localCats =
          allCats.where((c) => !catRemoteUuids.contains(c['uuid'])).toList()
            ..sort((a, b) {
              final ap = a['parent_id'] == null ? 0 : 1;
              final bp = b['parent_id'] == null ? 0 : 1;
              return ap.compareTo(bp);
            });
      final remapCats = <int, int>{};
      final reparentCats = <int, int>{};
      for (final lc in localCats) {
        final id = (lc['id'] as num).toInt();
        final parentId =
            lc['parent_id'] == null ? null : (lc['parent_id'] as num).toInt();
        final parentName = parentId == null ? '' : (catNameById[parentId] ?? '');
        final key = catKey(
          lc['kind'] as String? ?? 'expense',
          parentName,
          lc['name'] as String? ?? '',
        );
        final match = remoteLookup[key];
        if (match != null && match != id) {
          remapCats[id] = match;
        } else if (parentId != null && remapCats.containsKey(parentId)) {
          reparentCats[id] = remapCats[parentId]!;
        }
      }
      for (final entry in remapCats.entries) {
        await _run(
          'UPDATE bills SET category_id = ?, updated_at = ?, rev = rev + 1 WHERE category_id = ?',
          [entry.value, now, entry.key],
        );
        await _run(
          'UPDATE recurring_rules SET category_id = ?, updated_at = ?, rev = rev + 1 WHERE category_id = ?',
          [entry.value, now, entry.key],
        );
      }
      for (final entry in reparentCats.entries) {
        await _run(
          'UPDATE categories SET parent_id = ?, updated_at = ?, rev = rev + 1 WHERE id = ?',
          [entry.value, now, entry.key],
        );
      }
      for (final id in remapCats.keys) {
        await _run('DELETE FROM categories WHERE id = ?', [id]);
      }
      matchedCategories = remapCats.length;

      // --- 标签：按 (父标签名, 名称) 合并 ---
      final tagRemoteUuids = remote('tags');
      final allTags = await _query('SELECT * FROM tags WHERE deleted_at IS NULL');
      final tagNameById = {
        for (final t in allTags) (t['id'] as num).toInt(): t['name'] as String? ?? '',
      };
      final remoteTags =
          allTags.where((t) => tagRemoteUuids.contains(t['uuid'])).toList();
      String tagKey(String parentName, String name) => '$parentName|$name';
      final remoteTagLookup = <String, int>{};
      for (final rt in remoteTags) {
        final parentId =
            rt['parent_id'] == null ? null : (rt['parent_id'] as num).toInt();
        final parentName = parentId == null ? '' : (tagNameById[parentId] ?? '');
        remoteTagLookup[tagKey(parentName, rt['name'] as String? ?? '')] =
            (rt['id'] as num).toInt();
      }
      final localTags =
          allTags.where((t) => !tagRemoteUuids.contains(t['uuid'])).toList()
            ..sort((a, b) {
              final ap = a['parent_id'] == null ? 0 : 1;
              final bp = b['parent_id'] == null ? 0 : 1;
              return ap.compareTo(bp);
            });
      final remapTags = <int, int>{};
      final reparentTags = <int, int>{};
      for (final lt in localTags) {
        final id = (lt['id'] as num).toInt();
        final parentId =
            lt['parent_id'] == null ? null : (lt['parent_id'] as num).toInt();
        final parentName = parentId == null ? '' : (tagNameById[parentId] ?? '');
        final match =
            remoteTagLookup[tagKey(parentName, lt['name'] as String? ?? '')];
        if (match != null && match != id) {
          remapTags[id] = match;
        } else if (parentId != null && remapTags.containsKey(parentId)) {
          reparentTags[id] = remapTags[parentId]!;
        }
      }
      for (final entry in remapTags.entries) {
        final links = await _query(
          'SELECT id, bill_id FROM bill_tags WHERE tag_id = ? AND deleted_at IS NULL',
          [entry.key],
        );
        for (final link in links) {
          final linkId = (link['id'] as num).toInt();
          final billId = (link['bill_id'] as num).toInt();
          final dup = await _query(
            'SELECT id FROM bill_tags WHERE bill_id = ? AND tag_id = ? AND deleted_at IS NULL LIMIT 1',
            [billId, entry.value],
          );
          if (dup.isNotEmpty) {
            await _run('DELETE FROM bill_tags WHERE id = ?', [linkId]);
          } else {
            await _run(
              'UPDATE bill_tags SET tag_id = ?, updated_at = ?, rev = rev + 1 WHERE id = ?',
              [entry.value, now, linkId],
            );
          }
        }
      }
      for (final entry in reparentTags.entries) {
        await _run(
          'UPDATE tags SET parent_id = ?, updated_at = ?, rev = rev + 1 WHERE id = ?',
          [entry.value, now, entry.key],
        );
      }
      for (final id in remapTags.keys) {
        await _run('DELETE FROM tags WHERE id = ?', [id]);
      }
      matchedTags = remapTags.length;

      // --- 重建首批上传队列：只上传本机来源的数据（远程已有的跳过） ---
      Future<void> enqueue(String table, String uuid) async {
        await _run(
          'INSERT OR IGNORE INTO sync_outbox (table_name, row_uuid) VALUES (?, ?)',
          [table, uuid],
        );
        uploadCount++;
      }

      final ledgerRow = await _row('ledgers', login.ledgerUuid);
      if (ledgerRow != null) await enqueue('ledgers', ledgerRow['uuid'] as String);
      for (final uuid in keptMembers) {
        await enqueue('members', uuid);
      }

      final freshCats =
          await _query('SELECT uuid FROM categories WHERE deleted_at IS NULL');
      for (final c in freshCats) {
        final uuid = c['uuid'] as String;
        if (!catRemoteUuids.contains(uuid)) await enqueue('categories', uuid);
      }
      final freshTags =
          await _query('SELECT uuid FROM tags WHERE deleted_at IS NULL');
      for (final t in freshTags) {
        final uuid = t['uuid'] as String;
        if (!tagRemoteUuids.contains(uuid)) await enqueue('tags', uuid);
      }
      // 账户用确定性 uuid（按名称），双方预置的同名账户天然是同一条，只上传对方没有的。
      final accountRemoteUuids = remote('accounts');
      final freshAccounts =
          await _query('SELECT uuid FROM accounts WHERE deleted_at IS NULL');
      for (final a in freshAccounts) {
        final uuid = a['uuid'] as String;
        if (!accountRemoteUuids.contains(uuid)) await enqueue('accounts', uuid);
      }
      final ruleRemoteUuids = remote('recurring_rules');
      final freshRules =
          await _query('SELECT uuid FROM recurring_rules WHERE deleted_at IS NULL');
      for (final r in freshRules) {
        final uuid = r['uuid'] as String;
        if (!ruleRemoteUuids.contains(uuid)) await enqueue('recurring_rules', uuid);
      }

      final billRemoteUuids = remote('bills');
      final localBillIds = <int>{};
      final freshBills =
          await _query('SELECT id, uuid FROM bills WHERE deleted_at IS NULL');
      for (final b in freshBills) {
        final uuid = b['uuid'] as String;
        if (billRemoteUuids.contains(uuid)) continue;
        localBillIds.add((b['id'] as num).toInt());
        await enqueue('bills', uuid);
      }
      if (localBillIds.isNotEmpty) {
        final links = await _query(
          'SELECT id, uuid, bill_id FROM bill_tags WHERE deleted_at IS NULL',
        );
        for (final link in links) {
          if (localBillIds.contains((link['bill_id'] as num).toInt())) {
            await enqueue('bill_tags', link['uuid'] as String);
          }
        }
      }

      final refundRemoteUuids = remote('refunds');
      final freshRefunds =
          await _query('SELECT uuid FROM refunds WHERE deleted_at IS NULL');
      for (final r in freshRefunds) {
        final uuid = r['uuid'] as String;
        if (!refundRemoteUuids.contains(uuid)) await enqueue('refunds', uuid);
      }
      final attachmentRemoteUuids = remote('attachments');
      final freshAttachments =
          await _query('SELECT uuid FROM attachments WHERE deleted_at IS NULL');
      for (final a in freshAttachments) {
        final uuid = a['uuid'] as String;
        if (!attachmentRemoteUuids.contains(uuid)) {
          await enqueue('attachments', uuid);
        }
      }
      // v7 新表：本地已有的记录也进首批上传队列（远程已有的跳过）。
      for (final table in const [
        'budgets',
        'savings_goals',
        'savings_entries',
        'item_types',
        'items',
        'item_logs',
        'ai_profiles',
        'ai_rules',
        'ai_memories',
        'moments',
      ]) {
        final remoteUuids = remote(table);
        final localRows =
            await _query('SELECT uuid FROM $table WHERE deleted_at IS NULL');
        for (final row in localRows) {
          final uuid = row['uuid'] as String;
          if (!remoteUuids.contains(uuid)) await enqueue(table, uuid);
        }
      }
    });
    _markDirty({
      'ledgers',
      'members',
      'accounts',
      'categories',
      'tags',
      'recurring_rules',
      'bills',
      'bill_tags',
      'refunds',
      'attachments',
      'budgets',
      'savings_goals',
      'savings_entries',
      'item_types',
      'items',
      'item_logs',
      'ai_profiles',
      'ai_rules',
      'ai_memories',
      'moments',
    });
    return MergeOutcome(
      matchedCategories: matchedCategories,
      matchedTags: matchedTags,
      otherMemberMissing: otherMemberMissing,
      uploadCount: uploadCount,
    );
  }

  // ---------------------------------------------------------------------------
  // 缺失 blob 下载 / 上传
  // ---------------------------------------------------------------------------

  /// 缺失的缩略图 + 自定义分类图标（远端拉取后补下载）。
  Future<List<BlobDownloadTask>> missingBlobDownloads() async {
    await mediaStore.ensureDirectories();
    final tasks = <BlobDownloadTask>[];
    final thumbPaths = <String, String>{};
    final atts = await _query(
      'SELECT sha256, thumb_path FROM attachments WHERE deleted_at IS NULL',
    );
    for (final a in atts) {
      final sha = a['sha256'] as String? ?? '';
      final rel = a['thumb_path'] as String? ?? '';
      if (sha.isEmpty || rel.isEmpty) continue;
      thumbPaths.putIfAbsent(sha, () => rel);
    }
    final missing = await mediaStore.missingThumbs(thumbPaths.values);
    for (final MapEntry(key: sha, value: rel) in thumbPaths.entries) {
      if (missing.contains(rel)) {
        tasks.add(BlobDownloadTask(
          sha256: sha,
          thumb: true,
          relativePath: rel,
        ));
      }
    }
    final seenIcon = <String>{};
    final cats = await _query(
      "SELECT icon_ref FROM categories WHERE deleted_at IS NULL AND icon_type = 'custom'",
    );
    for (final c in cats) {
      final sha = _iconShaFromRef(c['icon_ref'] as String? ?? '');
      if (sha.isEmpty || !seenIcon.add(sha)) continue;
      final rel = 'media/icons/$sha.png';
      if (!mediaStore.iconFile(rel).existsSync()) {
        tasks.add(BlobDownloadTask(
          sha256: sha,
          thumb: false,
          relativePath: rel,
          isIcon: true,
        ));
      }
    }
    return tasks;
  }

  Future<void> saveBlobBytes(BlobDownloadTask task, Uint8List bytes) async {
    final file = task.isIcon
        ? mediaStore.iconFile(task.relativePath)
        : mediaStore.thumbFile(task.relativePath);
    await MediaStore.writeFile(file, bytes);
  }

  /// 需要上传 blob 的附件 / 自定义图标（来自待推送记录）。
  Future<List<({String sha256, Uint8List bytes})>> originalBlobForAttachment(
    String uuid,
  ) async {
    final row = await _row('attachments', uuid);
    if (row == null) return const [];
    final sha = row['sha256'] as String? ?? '';
    final path = row['original_path'] as String? ?? '';
    if (sha.isEmpty || path.isEmpty) return const [];
    final file = mediaStore.originalFile(path).existsSync()
        ? mediaStore.originalFile(path)
        : mediaStore.thumbFile(row['thumb_path'] as String? ?? '');
    if (!await file.exists()) return const [];
    return [(sha256: sha, bytes: await file.readAsBytes())];
  }

  Future<Uint8List?> thumbBytesForAttachment(String uuid) async {
    final row = await _row('attachments', uuid);
    if (row == null) return null;
    final rel = row['thumb_path'] as String? ?? '';
    if (rel.isEmpty) return null;
    final file = mediaStore.thumbFile(rel);
    if (!await file.exists()) return null;
    return file.readAsBytes();
  }

  Future<String?> shaForAttachment(String uuid) async {
    final row = await _row('attachments', uuid);
    return row?['sha256'] as String?;
  }

  Future<Uint8List?> iconBytesForSha(String sha) async {
    final file = mediaStore.iconFile('media/icons/$sha.png');
    if (!await file.exists()) return null;
    return file.readAsBytes();
  }

  Future<void> saveOriginalForAttachment(
    String sha,
    Uint8List bytes, {
    required String relativePath,
  }) async {
    final file = mediaStore.originalFile(relativePath);
    await MediaStore.writeFile(file, bytes);
  }
}
