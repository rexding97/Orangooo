import 'dart:async';

import 'package:drift/drift.dart';

import '../database/app_database.dart';

/// 这些表只供 AI 和同步内部使用，不影响任何账单 / 物品 / 存钱列表。
const _internalTables = {
  'ai_profiles',
  'ai_rules',
  'ai_memories',
  'ai_rule_versions',
  'ai_action_logs',
  'ai_bill_drafts',
  'assistant_messages',
  'sync_outbox',
  'sync_meta',
  'sync_tombstones',
  'row_versions',
  'p2p_clock',
  'p2p_devices',
  'p2p_membership_log',
  'p2p_cursors',
  'p2p_deferred',
  'conflict_history',
};

/// 把“读取函数”包装成随数据库变化自动刷新的流。
///
/// 首次监听立刻发一次数据，之后业务表写入会触发重新读取。连续写入（同步时一次几百条）
/// 合并成一次；没人看的时候（页面被盖住、流被暂停）只记下“有变化”，恢复时读一次最新的，
/// 不会攒一串旧结果在返回的瞬间挨个重画。读的过程中数据又变了，这份旧结果不发，重读一次；
/// 但最多连着丢一份，一直有写入时也能看到东西。
Stream<T> watchWithTableUpdates<T>(
  AppDatabase db,
  Future<T> Function() load, {
  TableUpdateQuery? query,
}) {
  late final StreamController<T> controller;
  StreamSubscription<Set<TableUpdate>>? subscription;
  var cancelled = false;
  var dirty = false;
  var loading = false;
  var skipped = false;

  Future<void> refresh() async {
    dirty = true;
    if (loading || controller.isPaused) return;
    loading = true;
    try {
      while (dirty && !cancelled && !controller.isPaused) {
        dirty = false;
        try {
          final value = await load();
          if (cancelled) return;
          // 读的过程中又变了或被暂停：这份已经旧了，下一轮再读。
          if (controller.isPaused) {
            dirty = true;
          } else if (dirty && !skipped) {
            skipped = true;
          } else {
            skipped = false;
            controller.add(value);
          }
        } catch (error, stackTrace) {
          if (!cancelled) controller.addError(error, stackTrace);
        }
      }
    } finally {
      loading = false;
    }
  }

  controller = StreamController<T>(
    onListen: () {
      final changes = query == null ? db.tableUpdates() : db.tableUpdates(query);
      subscription = changes.listen((updates) {
        if (updates.isNotEmpty && updates.every((u) => _internalTables.contains(u.table))) return;
        refresh();
      });
      refresh();
    },
    onResume: () {
      if (dirty) refresh();
    },
    onCancel: () async {
      cancelled = true;
      await subscription?.cancel();
      subscription = null;
    },
  );

  return controller.stream;
}
