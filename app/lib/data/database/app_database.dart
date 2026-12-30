import 'package:drift/drift.dart';
import 'package:drift_flutter/drift_flutter.dart';

import '../accounts/account_defaults.dart';
import 'tables.dart';

part 'app_database.g.dart';

@DriftDatabase(
  tables: [
    Ledgers,
    Members,
    Accounts,
    Categories,
    Bills,
    Tags,
    BillTags,
    Attachments,
    Refunds,
    RecurringRules,
    Budgets,
    SavingsGoals,
    SavingsEntries,
    ItemTypes,
    Items,
    ItemLogs,
    Moments,
    AiProfiles,
    AiRules,
    AiMemories,
    AiRuleVersions,
    AiActionLogs,
    AiBillDrafts,
    AssistantMessages,
    SyncOutbox,
    SyncMeta,
    SyncTombstones,
    RowVersions,
    P2pClock,
    P2pDevices,
    P2pMembershipLog,
    P2pCursors,
    P2pDeferred,
    ConflictHistory,
  ],
)
class AppDatabase extends _$AppDatabase {
  AppDatabase(super.e, {this.deviceId = 'local-device', this.localId = firstLedgerId});

  /// 第一本账（老用户原来的那本）在本机的编号。
  static const String firstLedgerId = 'main';

  /// 本机设备标识，写入所有记录，供同步判定来源。
  final String deviceId;

  /// 这个库是本机哪一本账，用来区分按账本隔离的本机设置。
  final String localId;

  /// 正式运行使用的数据库（位于应用私有目录）。
  /// 文件名沿用改名前的，改了会找不到老用户的账本。
  static AppDatabase open({
    required String deviceId,
    String name = 'tuantuan_ledger',
    String localId = firstLedgerId,
  }) => AppDatabase(driftDatabase(name: name), deviceId: deviceId, localId: localId);

  @override
  int get schemaVersion => 16;

  /// 需要同步的业务表（触发器覆盖）。v4 新增 recurring_rules，v5 新增 accounts，
  /// v7 新增 budgets / savings_goals / savings_entries / item_types / items / item_logs，
  /// v10 新增 ai_profiles / ai_rules / ai_memories，v15 新增 moments。
  static const List<String> syncTables = [
    'ledgers',
    'members',
    'accounts',
    'categories',
    'tags',
    'bills',
    'bill_tags',
    'refunds',
    'attachments',
    'recurring_rules',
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
  ];

  Future<void> _createSyncTriggers() async {
    // 极老/不完整的库升级时可能缺少部分业务表；只为确实存在的表建触发器。
    final existingRows = await customSelect(
      "SELECT name FROM sqlite_master WHERE type = 'table'",
    ).get();
    final existing = {for (final row in existingRows) row.read<String>('name')};
    for (final table in syncTables) {
      if (!existing.contains(table)) continue;
      await customStatement('''
CREATE TRIGGER IF NOT EXISTS trg_${table}_insert AFTER INSERT ON $table
WHEN (SELECT value FROM sync_meta WHERE key = 'applying_remote') IS NOT '1'
BEGIN
  INSERT OR IGNORE INTO sync_outbox (table_name, row_uuid) VALUES ('$table', NEW.uuid);
END
''');
      await customStatement('''
CREATE TRIGGER IF NOT EXISTS trg_${table}_update AFTER UPDATE ON $table
WHEN (SELECT value FROM sync_meta WHERE key = 'applying_remote') IS NOT '1'
BEGIN
  INSERT OR IGNORE INTO sync_outbox (table_name, row_uuid) VALUES ('$table', NEW.uuid);
END
''');
      await customStatement('''
CREATE TRIGGER IF NOT EXISTS trg_${table}_delete BEFORE DELETE ON $table
WHEN (SELECT value FROM sync_meta WHERE key = 'applying_remote') IS NOT '1'
BEGIN
  INSERT OR IGNORE INTO sync_tombstones (table_name, row_uuid, deleted_at)
    VALUES ('$table', OLD.uuid, CAST((julianday('now') - 2440587.5) * 86400000 AS INTEGER));
  INSERT OR IGNORE INTO sync_outbox (table_name, row_uuid) VALUES ('$table', OLD.uuid);
END
''');
    }
  }

  /// 设备直连的版本触发器：只在 `sync_mode = p2p` 的账本里生效，其他账本行为不变。
  ///
  /// 触发器里不能写 ON CONFLICT / OR IGNORE：外层语句的冲突策略会覆盖它。
  Future<void> _createP2pTriggers() async {
    final existing = await _existingTables();
    const nowMs = "CAST((julianday('now') - 2440587.5) * 86400000 AS INTEGER)";
    const origin = "(SELECT value FROM sync_meta WHERE key = 'stamp_origin') IS '1'";
    for (final table in syncTables) {
      if (!existing.contains(table)) continue;
      for (final (op, timing, row, cl) in const [
        ('insert', 'AFTER INSERT', 'NEW', _clFollowsDeletedAt),
        ('update', 'AFTER UPDATE', 'NEW', _clFollowsDeletedAt),
        ('delete', 'BEFORE DELETE', 'OLD', 'cl % 2 = 0'),
      ]) {
        final version = "table_name = '$table' AND row_uuid = $row.uuid";
        // 只有第一个版本才能记时间 0。已有版本再记 0 会输给别人手里的旧版本，
        // 而且同一个时间会对应两份内容，各设备没法收敛。
        final asOrigin = "($origin AND (SELECT hlc FROM row_versions WHERE $version) = '')";
        // 计数器是定长 6 位，用满了就借 1 毫秒。
        const tick = '($nowMs > wall_ms OR counter >= 999999)';
        await customStatement('''
CREATE TRIGGER IF NOT EXISTS trg_p2p_${table}_$op $timing ON $table
WHEN (SELECT value FROM sync_meta WHERE key = 'sync_mode') IS 'p2p'
 AND (SELECT value FROM sync_meta WHERE key = 'applying_remote') IS NOT '1'
BEGIN
  INSERT INTO p2p_clock (id, replica_id, wall_ms, counter, seq)
    SELECT 1, lower(hex(randomblob(16))), 0, 0, 0 WHERE NOT EXISTS (SELECT 1 FROM p2p_clock);
  INSERT INTO row_versions (table_name, row_uuid, cl, hlc, vv, seq)
    SELECT '$table', $row.uuid, 0, '', '{}', 0
    WHERE NOT EXISTS (SELECT 1 FROM row_versions WHERE $version);
  UPDATE p2p_clock SET
    seq = seq + 1,
    counter = CASE WHEN $asOrigin THEN counter WHEN $tick THEN 0 ELSE counter + 1 END,
    wall_ms = CASE WHEN $asOrigin THEN wall_ms WHEN $nowMs > wall_ms THEN $nowMs
      WHEN counter >= 999999 THEN wall_ms + 1 ELSE wall_ms END;
  UPDATE row_versions SET
    cl = CASE WHEN ${cl.replaceAll('ROW', row)} THEN cl + 1 ELSE cl END,
    hlc = (SELECT CASE WHEN $asOrigin THEN printf('%013d-%06d-%s', 0, 0, replica_id)
      ELSE printf('%013d-%06d-%s', wall_ms, counter, replica_id) END FROM p2p_clock),
    vv = (SELECT json_set(row_versions.vv, '\$."' || replica_id || '"', p2p_clock.seq) FROM p2p_clock),
    seq = (SELECT seq FROM p2p_clock)
  WHERE $version;
END
''');
      }
    }
  }

  static const _clFollowsDeletedAt = '(cl % 2 = 1) <> (ROW.deleted_at IS NOT NULL)';

  Future<Set<String>> _existingTables() async {
    final rows = await customSelect(
      "SELECT name FROM sqlite_master WHERE type = 'table'",
    ).get();
    return {for (final row in rows) row.read<String>('name')};
  }

  Future<bool> _hasColumn(String table, String column) async {
    final rows = await customSelect('PRAGMA table_info($table)').get();
    return rows.any((r) => r.read<String>('name') == column);
  }

  /// 老版本的升级不在事务里，中途失败会留下加了一半的列，重来时要跳过。
  Future<void> _addColumnIfMissing(Migrator m, TableInfo table, GeneratedColumn column) async {
    if (!await _hasColumn(table.actualTableName, column.name)) await m.addColumn(table, column);
  }

  /// 旧库里同一周期可能有不止一条有效预算，会让唯一索引建不起来。
  /// 规则和同步裁决一样：留编号小的，其余软删除并进同步队列；
  /// 各设备各自升级选出的是同一条，服务器上的那条也一并删掉。
  Future<void> _removeDuplicateBudgets() async {
    if (!(await _existingTables()).contains('budgets')) return;
    final losers = await customSelect(
      'SELECT b.uuid FROM budgets b WHERE b.deleted_at IS NULL AND EXISTS ('
      'SELECT 1 FROM budgets w WHERE w.deleted_at IS NULL AND w.ledger_id = b.ledger_id '
      'AND w.period = b.period AND COALESCE(w.category_id, -1) = COALESCE(b.category_id, -1) '
      'AND w.uuid < b.uuid)',
    ).get();
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    for (final row in losers) {
      final uuid = row.read<String>('uuid');
      await customStatement(
        'UPDATE budgets SET deleted_at = MAX(?, updated_at + 1), updated_at = MAX(?, updated_at + 1), '
        'rev = rev + 1, device_id = ? WHERE uuid = ?',
        [now, now, deviceId, uuid],
      );
      // 不能只靠触发器：旧版本可能留下了 applying_remote 标记。
      await customStatement(
        "INSERT OR IGNORE INTO sync_outbox (table_name, row_uuid) VALUES ('budgets', ?)",
        [uuid],
      );
    }
  }

  /// 建库、升级整个放进一个事务，版本号在里面一起写：中途失败或被杀全部回滚，下次从原版本重来。
  /// drift 在事务之后还会再写一次同样的版本号。
  Future<void> _atomically(int version, Future<void> Function() body) => transaction(() async {
    await body();
    await customStatement('PRAGMA user_version = $version');
  });

  Future<void> _createV5Indexes() async {
    final existing = await _existingTables();
    if (existing.contains('accounts')) {
      await customStatement(
        'CREATE INDEX IF NOT EXISTS idx_accounts_ledger_sort ON accounts (ledger_id, sort)',
      );
    }
    if (existing.contains('bills')) {
      await customStatement(
        'CREATE INDEX IF NOT EXISTS idx_bills_account_id ON bills (account_id)',
      );
    }
  }

  Future<void> _createV4Indexes() async {
    final existing = await _existingTables();
    if (existing.contains('tags')) {
      await customStatement('CREATE INDEX IF NOT EXISTS idx_tags_parent_id ON tags (parent_id)');
    }
    if (!existing.contains('bills')) return;
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_bills_reimburse_status ON bills (reimburse_status)',
    );
    // 同一规则同一期只能有一笔（本机层面的兜底；跨设备靠确定性 uuid）。
    await customStatement(
      'CREATE UNIQUE INDEX IF NOT EXISTS idx_bills_recurring_occurrence '
      'ON bills (recurring_rule_id, recurring_occurrence) '
      'WHERE recurring_rule_id IS NOT NULL AND deleted_at IS NULL',
    );
  }

  Future<void> _createV7Indexes() async {
    final existing = await _existingTables();
    if (existing.contains('budgets')) {
      await customStatement(
        'CREATE INDEX IF NOT EXISTS idx_budgets_ledger_period ON budgets (ledger_id, period)',
      );
    }
    if (existing.contains('savings_goals')) {
      await customStatement(
        'CREATE INDEX IF NOT EXISTS idx_savings_goals_ledger ON savings_goals (ledger_id, sort)',
      );
    }
    if (existing.contains('savings_entries')) {
      await customStatement(
        'CREATE INDEX IF NOT EXISTS idx_savings_entries_goal ON savings_entries (goal_id)',
      );
    }
    if (existing.contains('item_types')) {
      await customStatement(
        'CREATE INDEX IF NOT EXISTS idx_item_types_ledger ON item_types (ledger_id, sort)',
      );
    }
    if (existing.contains('items')) {
      await customStatement(
        'CREATE INDEX IF NOT EXISTS idx_items_ledger_type ON items (ledger_id, type_id)',
      );
    }
    if (existing.contains('item_logs')) {
      await customStatement(
        'CREATE INDEX IF NOT EXISTS idx_item_logs_item ON item_logs (item_id, occurred_at)',
      );
    }
  }

  Future<void> _createV10Indexes() async {
    final existing = await _existingTables();
    if (existing.contains('ai_profiles')) {
      await customStatement(
        'CREATE INDEX IF NOT EXISTS idx_ai_profiles_ledger_owner ON ai_profiles (ledger_id, owner_username)',
      );
    }
    if (existing.contains('ai_rules')) {
      await customStatement(
        'CREATE INDEX IF NOT EXISTS idx_ai_rules_ledger_owner ON ai_rules (ledger_id, owner_username)',
      );
    }
    if (existing.contains('ai_memories')) {
      await customStatement(
        'CREATE INDEX IF NOT EXISTS idx_ai_memories_ledger_merchant ON ai_memories (ledger_id, merchant_key)',
      );
    }
    if (existing.contains('ai_action_logs')) {
      await customStatement(
        'CREATE INDEX IF NOT EXISTS idx_ai_action_logs_message ON ai_action_logs (message_id, action_id, args_hash)',
      );
    }
  }

  Future<void> _createV11Indexes() async {
    final existing = await _existingTables();
    if (existing.contains('bills')) {
      await customStatement(
        'CREATE INDEX IF NOT EXISTS idx_bills_ledger_occurred ON bills (ledger_id, deleted_at, occurred_at)',
      );
      await customStatement(
        'CREATE INDEX IF NOT EXISTS idx_bills_ledger_type_occurred ON bills (ledger_id, deleted_at, type, occurred_at)',
      );
    }
    if (existing.contains('bill_tags')) {
      await customStatement(
        'CREATE INDEX IF NOT EXISTS idx_bill_tags_bill_active ON bill_tags (bill_id, deleted_at)',
      );
      await customStatement(
        'CREATE INDEX IF NOT EXISTS idx_bill_tags_tag_active ON bill_tags (tag_id, deleted_at)',
      );
    }
    if (existing.contains('refunds')) {
      await customStatement(
        'CREATE INDEX IF NOT EXISTS idx_refunds_bill_active ON refunds (bill_id, deleted_at)',
      );
    }
    if (existing.contains('attachments')) {
      await customStatement(
        'CREATE INDEX IF NOT EXISTS idx_attachments_owner_active ON attachments (owner_type, owner_id, deleted_at)',
      );
    }
    if (existing.contains('budgets')) {
      await customStatement(
        'CREATE UNIQUE INDEX IF NOT EXISTS idx_budgets_unique_active '
        'ON budgets (ledger_id, period, COALESCE(category_id, -1)) WHERE deleted_at IS NULL',
      );
    }
    if (existing.contains('savings_entries')) {
      await customStatement(
        'CREATE INDEX IF NOT EXISTS idx_savings_entries_goal_occurred ON savings_entries (goal_id, occurred_at)',
      );
    }
  }

  Future<void> _createV14Indexes() => customStatement(
    'CREATE INDEX IF NOT EXISTS idx_row_versions_seq ON row_versions (seq)',
  );

  Future<void> _createV15Indexes() => customStatement(
    'CREATE INDEX IF NOT EXISTS idx_moments_ledger_occurred ON moments (ledger_id, deleted_at, occurred_at)',
  );

  /// 找一笔主账单带的从账单；绝大多数账单没有关联，只给有的建。
  Future<void> _createV16Indexes() => customStatement(
    'CREATE INDEX IF NOT EXISTS idx_bills_main_uuid ON bills (main_uuid) WHERE main_uuid IS NOT NULL',
  );

  @override
  MigrationStrategy get migration => MigrationStrategy(
    onCreate: (m) => _atomically(schemaVersion, () async {
      await m.createAll();
      await customStatement(
        'CREATE INDEX IF NOT EXISTS idx_bills_occurred_at ON bills (occurred_at)',
      );
      await customStatement(
        'CREATE INDEX IF NOT EXISTS idx_bills_member_id ON bills (member_id)',
      );
      await customStatement(
        'CREATE INDEX IF NOT EXISTS idx_bills_category_id ON bills (category_id)',
      );
      await customStatement(
        'CREATE INDEX IF NOT EXISTS idx_attachments_owner ON attachments (owner_type, owner_id)',
      );
      await customStatement(
        'CREATE INDEX IF NOT EXISTS idx_attachments_sha256 ON attachments (sha256)',
      );
      await customStatement(
        'CREATE INDEX IF NOT EXISTS idx_refunds_bill_id ON refunds (bill_id)',
      );
      await customStatement(
        'CREATE INDEX IF NOT EXISTS idx_bill_tags_bill_id ON bill_tags (bill_id)',
      );
      await customStatement(
        'CREATE INDEX IF NOT EXISTS idx_bill_tags_tag_id ON bill_tags (tag_id)',
      );
      await customStatement(
        'CREATE INDEX IF NOT EXISTS idx_categories_parent_id ON categories (parent_id)',
      );
      await customStatement(
        'CREATE INDEX IF NOT EXISTS idx_categories_kind_parent ON categories (kind, parent_id)',
      );
      await _createV4Indexes();
      await _createV5Indexes();
      await _createV7Indexes();
      await _createV10Indexes();
      await _createV11Indexes();
      await _createV14Indexes();
      await _createV15Indexes();
      await _createV16Indexes();
      await _createSyncTriggers();
      await _createP2pTriggers();
    }),
    onUpgrade: (m, from, to) => _atomically(to, () async {
      if (from < 2) {
        // v1 → v2：分类区分支出 / 收入。
        if (!await _hasColumn('categories', 'kind')) {
          await customStatement(
            "ALTER TABLE categories ADD COLUMN kind TEXT NOT NULL DEFAULT 'expense'",
          );
        }
        await customStatement(
          "UPDATE categories SET kind = 'income' WHERE parent_id IS NULL AND icon_ref IN ('salary', 'finance', 'refund')",
        );
        await customStatement(
          'CREATE INDEX IF NOT EXISTS idx_categories_kind_parent ON categories (kind, parent_id)',
        );
      }
      if (from < 3) {
        // v2 → v3：同步队列、同步元数据、硬删除墓碑与 8 张表的触发器。
        await m.createTable(syncOutbox);
        await m.createTable(syncMeta);
        await m.createTable(syncTombstones);
        await _createSyncTriggers();
      }
      if (from < 4) {
        // v3 → v4：两级标签、报销字段、周期记账。
        // 极老/不完整的库可能缺表（同 _createSyncTriggers 的处理），只改确实存在的表。
        final existing = await _existingTables();
        if (existing.contains('tags')) await _addColumnIfMissing(m, tags, tags.parentId);
        if (existing.contains('bills')) {
          for (final column in <GeneratedColumn>[
            bills.reimburseStatus,
            bills.reimbursedAmount,
            bills.reimbursedAt,
            bills.reimburseNote,
            bills.recurringRuleId,
            bills.recurringOccurrence,
          ]) {
            await _addColumnIfMissing(m, bills, column);
          }
        }
        await m.createTable(recurringRules);
        await _createV4Indexes();
        await _createSyncTriggers(); // IF NOT EXISTS，只会补建 recurring_rules 的触发器
      }
      if (from < 5) {
        // v4 → v5：资产账户表；账单 / 周期规则关联账户，并把老的账户文本迁移成账户记录。
        await m.createTable(accounts);
        final existing = await _existingTables();
        // 从 v4 之前升级时，上面的 createTable(recurringRules) 已按最新定义建表（带 account_id），
        // 所以逐列检查，存在就跳过。
        if (existing.contains('bills') && !await _hasColumn('bills', 'account_id')) {
          await m.addColumn(bills, bills.accountId);
        }
        if (!await _hasColumn('recurring_rules', 'account_id')) {
          await m.addColumn(recurringRules, recurringRules.accountId);
        }
        await _createV5Indexes();
        await _createSyncTriggers(); // 补建 accounts 的触发器
        if (existing.contains('bills') && existing.contains('ledgers')) {
          await backfillAccounts(this);
        }
      }
      if (from < 6) {
        // v5 → v6：账单与周期规则新增可选标题；老数据保持空标题。
        final existing = await _existingTables();
        if (existing.contains('bills') && !await _hasColumn('bills', 'title')) {
          await m.addColumn(bills, bills.title);
        }
        if (existing.contains('recurring_rules') &&
            !await _hasColumn('recurring_rules', 'title')) {
          await m.addColumn(recurringRules, recurringRules.title);
        }
      }
      if (from < 7) {
        // v6 → v7：账单优惠字段；预算、存钱计划、物品管理相关表。
        final existing = await _existingTables();
        if (existing.contains('bills')) {
          if (!await _hasColumn('bills', 'original_amount')) {
            await m.addColumn(bills, bills.originalAmount);
          }
          if (!await _hasColumn('bills', 'discount_amount')) {
            await m.addColumn(bills, bills.discountAmount);
          }
        }
        if (!existing.contains('budgets')) await m.createTable(budgets);
        if (!existing.contains('savings_goals')) await m.createTable(savingsGoals);
        if (!existing.contains('savings_entries')) await m.createTable(savingsEntries);
        if (!existing.contains('item_types')) await m.createTable(itemTypes);
        if (!existing.contains('items')) await m.createTable(items);
        if (!existing.contains('item_logs')) await m.createTable(itemLogs);
        await _createV7Indexes();
        await _createSyncTriggers(); // 补建新表的触发器
      }
      if (from < 8) {
        // v7 → v8：标签支持自定义表情（空串 = 用默认表情）。
        final existing = await _existingTables();
        if (existing.contains('tags') && !await _hasColumn('tags', 'emoji')) {
          await m.addColumn(tags, tags.emoji);
        }
      }
      if (from < 9) {
        // v8 → v9：标签支持自定义颜色（空串 = 自动配色）。
        final existing = await _existingTables();
        if (existing.contains('tags') && !await _hasColumn('tags', 'color')) {
          await m.addColumn(tags, tags.color);
        }
      }
      if (from < 10) {
        // v9 → v10：AI 识别偏好、规则、记忆（同步）+ 规则版本/操作日志（本地）。
        final existing = await _existingTables();
        if (!existing.contains('ai_profiles')) await m.createTable(aiProfiles);
        if (!existing.contains('ai_rules')) await m.createTable(aiRules);
        if (!existing.contains('ai_memories')) await m.createTable(aiMemories);
        if (!existing.contains('ai_rule_versions')) {
          await m.createTable(aiRuleVersions);
        }
        if (!existing.contains('ai_action_logs')) await m.createTable(aiActionLogs);
        await _createV10Indexes();
        await _createSyncTriggers();
      }
      if (from < 11) {
        // v10 → v11：常用复合索引 + 活跃预算唯一约束（防止多设备重复预算）。
        await _removeDuplicateBudgets();
        await _createV11Indexes();
      }
      if (from < 12) {
        // v11 → v12：本地保存 AI 原始草稿，供每日总结对比用户的修改。
        final existing = await _existingTables();
        if (!existing.contains('ai_bill_drafts')) await m.createTable(aiBillDrafts);
      }
      if (from < 13) {
        // v12 → v13：AI 助手的对话存在本机，重启不丢。
        final existing = await _existingTables();
        if (!existing.contains('assistant_messages')) {
          await m.createTable(assistantMessages);
        }
      }
      if (from < 14) {
        // v13 → v14：设备直连的版本、名单、游标和冲突记录；业务表不变。
        final existing = await _existingTables();
        for (final table in <TableInfo>[
          rowVersions,
          p2pClock,
          p2pDevices,
          p2pMembershipLog,
          p2pCursors,
          p2pDeferred,
          conflictHistory,
        ]) {
          if (!existing.contains(table.actualTableName)) await m.createTable(table);
        }
        await _createV14Indexes();
        await _createP2pTriggers();
      }
      if (from < 15) {
        // v14 → v15：时光记录。两套触发器都是 IF NOT EXISTS，只会补建新表的。
        if (!(await _existingTables()).contains('moments')) await m.createTable(moments);
        await _createV15Indexes();
        await _createSyncTriggers();
        await _createP2pTriggers();
        // 升级前服务器上别人记的时光已被旧版当作不认识的表跳过，游标也走过去了，从头再拉一遍。
        await customStatement("DELETE FROM sync_meta WHERE key = 'since_seq'");
      }
      if (from < 16) {
        // v15 → v16：账单多了「不计入收支」和「主账单」两列，表没有变。
        // 极老、不完整的库可能没有账单表（同 v4 的处理），只改确实存在的。
        if ((await _existingTables()).contains('bills')) {
          await _addColumnIfMissing(m, bills, bills.excluded);
          await _addColumnIfMissing(m, bills, bills.mainUuid);
          await _createV16Indexes();
        }
        // 别的手机先升级、已经标过的账单，旧版收下时把这两项丢了；从头再拉一遍补上。
        await customStatement("DELETE FROM sync_meta WHERE key = 'since_seq'");
      }
    }),
    beforeOpen: (details) async {
      await customStatement('PRAGMA foreign_keys = ON');
      // 旧版本在事务外写这个标记，写入途中被杀会留下来，之后的修改就再也不同步了。
      await customStatement(
        "DELETE FROM sync_meta WHERE key IN ('applying_remote', 'stamp_origin')",
      );
    },
  );
}
