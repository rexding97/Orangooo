import 'dart:io';

import 'package:drift/drift.dart' show Variable;
import 'package:uuid/uuid.dart';

import '../../data/demo_cleanup.dart';
import '../../data/ledgers/ledger_contracts.dart';
import '../../data/ledgers/ledger_manager.dart';
import '../../data/recurring/recurring_schedule.dart';
import '../sync_engine.dart';
import '../sync_models.dart';
import '../sync_time.dart';
import 'auto_backup.dart';
import 'convert_contracts.dart';
import 'convert_errors.dart';
import 'ledger_images.dart';

/// 把一本账并入另一本。
///
/// 账单等沿用来源的编号，所以重复并入不会多出来；目标里删掉过的也不会再带回来。
/// 分类、标签、账户、物品类型按名称对上已有的，对不上才新建。
class DriftLedgerImporter implements LedgerImporter {
  DriftLedgerImporter({required this.manager});

  final DriftLedgerManager manager;
  bool _running = false;

  @override
  Future<ImportPlan> plan({required String sourceId, required String targetId}) =>
      guardConvert(() async {
        final (source, target) = await _open(sourceId, targetId);
        final sourceMembers = await _members(source);
        final work = _Import(source, target, {for (final uuid in sourceMembers.keys) uuid: null});
        await work.collect();
        return ImportPlan(
          newBills: work.added('bills'),
          duplicateBills: work.skipped['bills'] ?? 0,
          matchedCategories: work.matched['categories'] ?? 0,
          newCategories: work.added('categories'),
          matchedTags: work.matched['tags'] ?? 0,
          newTags: work.added('tags'),
          sourceMembers: sourceMembers,
          targetMembers: await _members(target),
        );
      }, '检查账本时出错了，请重试。');

  @override
  Future<void> run({
    required String sourceId,
    required String targetId,
    required Map<String, String?> members,
  }) => guardConvert(() async {
    if (_running) throw const ConvertException('正在并入，请等它做完。');
    _running = true;
    final written = <File>[];
    try {
      final (source, target) = await _open(sourceId, targetId);
      final targets = await _members(target);
      for (final uuid in (await _members(source)).keys) {
        if (!members.containsKey(uuid)) throw const ConvertException('请给每位成员选好对应的人。');
      }
      if (members.values.any((m) => m != null && !targets.containsKey(m))) {
        throw const ConvertException('选的成员已经不在目标账本里了，请重新选择。');
      }
      await AutoBackup.create(target);
      final work = _Import(source, target, members);
      await work.collect();
      // 图片先放好：记录一写进去就可能开始同步。
      await copyImages(source, target, work.images, written);
      await target.db.transaction(() async {
        // 目标在这期间可能收到了别人的改动，按现在的内容重算一遍。
        await work.collect();
        await work.write();
      });
      work.engine.notifyTables({for (final r in work.records) r.table});
    } catch (_) {
      await removeImages(written);
      rethrow;
    } finally {
      _running = false;
    }
  }, '并入没有完成，两本账都没有变化，请重试。');

  Future<(LedgerRuntime, LedgerRuntime)> _open(String sourceId, String targetId) async {
    if (sourceId == targetId) throw const ConvertException('不能并入自己，请选另一本账。');
    LedgerState? state(String id) =>
        manager.ledgers.where((l) => l.localId == id).firstOrNull?.state;
    if (state(targetId) != LedgerState.ready) {
      throw const ConvertException('目标账本现在不能修改，请换一本。');
    }
    if (!{LedgerState.ready, LedgerState.archived}.contains(state(sourceId))) {
      throw const ConvertException('要并入的账本还没准备好，请稍后再试。');
    }
    final source = await manager.open(sourceId);
    final stats = await DemoDataCleanup(
      db: source.db,
      mediaStore: source.mediaStore,
      prefs: manager.prefs,
    ).inspect();
    if (stats.billCount > 0 || stats.attachmentCount > 0) {
      throw const ConvertException('要并入的账本里还有演示数据，请先在设置里清空。');
    }
    return (source, await manager.open(targetId));
  }

  static Future<Map<String, String>> _members(LedgerRuntime r) async => {
    for (final row in await r.db
        .customSelect(
          'SELECT uuid, name FROM members WHERE deleted_at IS NULL ORDER BY sort_order, id',
        )
        .get())
      row.read<String>('uuid'): row.read<String>('name'),
  };
}

class _Import {
  _Import(this.source, this.target, this.members)
    : engine = SyncEngine(db: target.db, mediaStore: target.mediaStore);

  final LedgerRuntime source, target;

  /// 来源成员 → 目标成员；null 表示新建。
  final Map<String, String?> members;
  final SyncEngine engine;

  /// 要写入目标的记录，按依赖顺序。
  List<SyncRecord> records = [];
  final Map<String, int> matched = {}, skipped = {};
  Set<String> images = {};

  int added(String table) => records.where((r) => r.table == table).length;

  /// 没有自己的意义、跟着别的走的记录。
  static const _parentKey = {
    'bill_tags': 'bill_uuid',
    'refunds': 'bill_uuid',
    'attachments': 'owner_uuid',
    'savings_entries': 'goal_uuid',
    'item_logs': 'item_uuid',
  };

  /// 按名称对上的；目标里删掉了也要能重新建一个，否则账单没有地方挂。
  static const _shared = {'members', 'accounts', 'categories', 'tags', 'item_types'};

  // 每本账自己的 AI 习惯不并入：里面写的是来源账本的分类和成员。
  static const _notImported = {'ledgers', 'ai_profiles', 'ai_rules', 'ai_memories'};

  Future<void> collect() async {
    records = [];
    images = {};
    matched.clear();
    skipped.clear();
    final from = await source.db.transaction(
      SyncEngine(db: source.db, mediaStore: source.mediaStore).exportAllRecords,
    );
    final to = await engine.exportAllRecords();
    final ledgerUuid = to.firstWhere((r) => r.table == 'ledgers').uuid;
    final live = <String, Set<String>>{};
    final byKey = <String, String>{};
    for (final r in to) {
      live.putIfAbsent(r.table, () => {}).add(r.uuid);
      if (_keyOf(r, r.data) case final key?) byKey.putIfAbsent(key, () => r.uuid);
    }
    final gone = await _deleted(live);

    /// 来源编号 → 目标编号。
    final ids = <String, String>{};
    final fresh = <String>{};
    final now = isoUtc(DateTime.now());
    // 上级先处理，下级才能按上级的新编号去对。
    int depth(SyncRecord r) =>
        SyncEngine.tableOrder.indexOf(r.table) * 2 +
        ((r.table == 'categories' || r.table == 'tags') && _text(r.data['parent_uuid']) != null
            ? 1
            : 0);
    final sorted = [for (final (i, r) in from.indexed) (depth(r), i, r)]
      ..sort((a, b) => a.$1 != b.$1 ? a.$1.compareTo(b.$1) : a.$2.compareTo(b.$2));

    for (final (_, _, r) in sorted) {
      final table = r.table;
      if (_notImported.contains(table)) continue;
      String? mapped(Object? uuid) => _text(uuid) == null ? null : ids[uuid];

      final parent = _parentKey[table];
      if (parent != null && !fresh.contains(r.data[parent])) continue;
      final data = <String, dynamic>{
        for (final MapEntry(:key, :value) in r.data.entries)
          key: switch (key) {
            'ledger_uuid' => ledgerUuid,
            'tag_uuids' => value is List
                ? {for (final t in value) ?mapped(t)}.toList()
                : const <String>[],
            _ when key.endsWith('_uuid') => mapped(value),
            _ => value,
          },
        'created_at': r.data['created_at'] ?? r.updatedAt,
        if (table == 'members') 'is_default': false,
      };
      if (parent != null && data[parent] == null || table == 'bill_tags' && data['tag_uuid'] == null) {
        continue;
      }

      final here = live.putIfAbsent(table, () => {});
      final dead = gone[table] ?? const <String>{};
      String uuid = r.uuid;
      if (table == 'members' && members[r.uuid] != null) {
        ids[r.uuid] = members[r.uuid]!;
        continue;
      }
      if (_shared.contains(table)) {
        // 上次并入时新建的，改过名也认得出来。
        while (!here.contains(uuid) && dead.contains(uuid)) {
          uuid = _next(uuid);
        }
        final key = _keyOf(r, data);
        final same = here.contains(uuid) ? uuid : (table == 'members' ? null : byKey[key]);
        if (same != null) {
          ids[r.uuid] = same;
          matched[table] = (matched[table] ?? 0) + 1;
          continue;
        }
      } else {
        final key = _keyOf(r, data);
        if (here.contains(uuid) || dead.contains(uuid) || key != null && byKey.containsKey(key)) {
          skipped[table] = (skipped[table] ?? 0) + 1;
          if (here.contains(uuid)) ids[r.uuid] = uuid;
          continue;
        }
      }
      ids[r.uuid] = uuid;
      fresh.add(r.uuid);
      here.add(uuid);
      if (_keyOf(r, data) case final key?) byKey.putIfAbsent(key, () => uuid);
      if (table == 'attachments') images.add(r.data['sha256'] as String);
      if (table == 'categories' && data['icon_type'] == 'custom') {
        images.add(data['icon_ref'] as String);
      }
      records.add(
        SyncRecord(
          table: table,
          uuid: uuid,
          rev: 1,
          updatedAt: now,
          deviceId: target.db.deviceId,
          data: data,
        ),
      );
    }
  }

  static String? _text(Object? v) => v is String && v.isNotEmpty ? v : null;

  static String _next(String uuid) => const Uuid().v5(recurringUuidNamespace, 'import|$uuid');

  /// 目标账本里不能重复的内容。[data] 里的编号须已换成目标的。
  static String? _keyOf(SyncRecord r, Map<String, dynamic> data) {
    String name() => '${data['name']}'.trim();
    return switch (r.table) {
      'accounts' || 'item_types' => '${r.table}|${name()}',
      'categories' => 'categories|${data['kind']}|${_text(data['parent_uuid']) ?? ''}|${name()}',
      'tags' => 'tags|${_text(data['parent_uuid']) ?? ''}|${name()}',
      'budgets' => 'budgets|${data['period']}|${_text(data['category_uuid']) ?? ''}',
      'bill_tags' => 'bill_tags|${data['bill_uuid']}|${data['tag_uuid']}',
      'bills' when _text(data['recurring_rule_uuid']) != null =>
        'bills|${data['recurring_rule_uuid']}|${data['recurring_occurrence']}',
      _ => null,
    };
  }

  /// 目标里删掉过的编号，包括只剩删除记录的。
  Future<Map<String, Set<String>>> _deleted(Map<String, Set<String>> live) async {
    final out = <String, Set<String>>{};
    for (final table in SyncEngine.tableOrder) {
      final rows = await target.db
          .customSelect(
            'SELECT uuid FROM $table WHERE deleted_at IS NOT NULL '
            'UNION SELECT row_uuid FROM sync_tombstones WHERE table_name = ?1 '
            'UNION SELECT row_uuid FROM row_versions WHERE table_name = ?1 AND cl % 2 = 1',
            variables: [Variable.withString(table)],
          )
          .get();
      out[table] = {for (final r in rows) r.read<String>('uuid')}
        ..removeAll(live[table] ?? const {});
    }
    return out;
  }

  /// 当成本机新记的写入，这样不论目标用哪种同步方式都会传给其他设备。
  Future<void> write() async {
    for (final r in records) {
      await engine.applyExact(r);
    }
    for (final table in {for (final r in records) r.table}) {
      final uuids = [
        for (final r in records)
          if (r.table == table) r.uuid,
      ];
      final keys = {for (final u in uuids) (table, u)};
      if ((await engine.exportRows(keys)).length != keys.length) {
        throw const ConvertException('有的内容没能写进去，两本账都没有变化。');
      }
    }
  }
}
