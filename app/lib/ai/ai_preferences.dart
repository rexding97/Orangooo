import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:uuid/uuid.dart';

import '../data/database/app_database.dart';
import 'ai_private_words.dart';
import 'ai_relevance.dart';

/// 备注详细程度：简单 / 标准 / 详细。
const aiLevels = ['simple', 'standard', 'detailed'];

/// 规则类型。
const aiRuleKinds = <String, String>{
  'classify': '归类',
  'defaults': '默认值',
  'note_style': '备注风格',
  'general': '通用',
};

String aiLevelLabel(String level) => switch (level) {
      'simple' => '简单',
      'detailed' => '详细',
      _ => '标准',
    };

String aiLevelHint(String level) => switch (level) {
      'simple' => '备注只写一行，不填标题、标签和优惠',
      'detailed' => '规格、优惠、地点等细节都写进备注，分多行',
      _ => '写清买了什么和主要规格',
    };

class AiProfileData {
  const AiProfileData({
    this.uuid = '',
    this.level = 'standard',
    this.memoryOn = true,
    this.customPrompt = '',
  });

  /// 「我的要求」的字数上限（服务端另有更宽的上限兜底）。
  static const maxPromptLength = 1000;

  final String uuid;
  final String level;

  /// 「AI 记忆」总开关（库里的列名是 auto_learn）。
  final bool memoryOn;

  /// 用户自己写给 AI 的要求，每次识别都带上（库里的列名是 custom_focus）。
  final String customPrompt;

  AiProfileData copyWith({
    String? level,
    bool? memoryOn,
    String? customPrompt,
  }) =>
      AiProfileData(
        uuid: uuid,
        level: level ?? this.level,
        memoryOn: memoryOn ?? this.memoryOn,
        customPrompt: customPrompt ?? this.customPrompt,
      );
}

class AiRuleData {
  const AiRuleData({
    this.uuid = '',
    required this.text,
    this.kind = 'general',
    this.ownerUsername = '',
    this.scopeType = 'personal',
    this.scopeValue = '',
    this.keywords = const [],
    this.category = '',
    this.categoryUuid = '',
    this.tags = const [],
    this.tagUuids = const [],
    this.account = '',
    this.accountUuid = '',
    this.titleMode = '',
    this.noteStyle = '',
    this.enabled = true,
    this.source = 'user',
    this.priority = 100,
    this.hitCount = 0,
    this.version = 1,
    this.updatedAt,
  });

  /// 用户自己教的 / 每日总结自动得出的。
  static const sourceUser = 'user';
  static const sourceLearned = 'learned';

  final String uuid;
  final String text;
  final String kind;
  final String ownerUsername;
  final String scopeType;
  final String scopeValue;
  final List<String> keywords;
  final String category;
  final String categoryUuid;
  final List<String> tags;
  final List<String> tagUuids;
  final String account;
  final String accountUuid;
  final String titleMode;
  final String noteStyle;
  final bool enabled;
  final String source;
  final int priority;
  final int hitCount;
  final int version;
  final DateTime? updatedAt;

  bool get shared => ownerUsername.isEmpty || scopeType == 'ledger';
  bool get learned => source == sourceLearned;

  /// 这条规则会怎么执行，用大白话写出来。
  String get effect => [
        if (keywords.isNotEmpty) '看到「${keywords.join('、')}」',
        if (category.isNotEmpty) '归到 $category',
        if (tags.isNotEmpty) '加标签 ${tags.join('、')}',
        if (account.isNotEmpty) '账户用 $account',
        if (noteStyle.isNotEmpty) '备注：$noteStyle',
        if (titleMode.isNotEmpty) '标题：$titleMode',
        if (shared && !learned && scopeType == 'ledger') '两人都生效',
      ].join(' · ');

  /// 助手对话里用来指代这条规则的短 id。
  String get shortId => uuid.length > 8 ? uuid.substring(0, 8) : uuid;

  Map<String, dynamic> toContextJson({bool withId = false}) => {
        if (withId) 'id': shortId,
        if (learned) 'source': source,
        'text': text,
        'kind': kind,
        'scope_type': shared ? 'ledger' : 'personal',
        if (scopeValue.isNotEmpty) 'scope_value': scopeValue,
        if (keywords.isNotEmpty) 'keywords': keywords,
        if (category.isNotEmpty) 'category': category,
        if (tags.isNotEmpty) 'tags': tags,
        if (account.isNotEmpty) 'account': account,
        if (titleMode.isNotEmpty) 'title_mode': titleMode,
        if (noteStyle.isNotEmpty) 'note_style': noteStyle,
      };

  AiRuleData copyWith({
    String? uuid,
    String? text,
    String? kind,
    String? ownerUsername,
    String? scopeType,
    String? scopeValue,
    List<String>? keywords,
    String? category,
    String? categoryUuid,
    List<String>? tags,
    List<String>? tagUuids,
    String? account,
    String? accountUuid,
    String? titleMode,
    String? noteStyle,
    bool? enabled,
    String? source,
    int? priority,
    int? hitCount,
    int? version,
  }) =>
      AiRuleData(
        uuid: uuid ?? this.uuid,
        text: text ?? this.text,
        kind: kind ?? this.kind,
        ownerUsername: ownerUsername ?? this.ownerUsername,
        scopeType: scopeType ?? this.scopeType,
        scopeValue: scopeValue ?? this.scopeValue,
        keywords: keywords ?? this.keywords,
        category: category ?? this.category,
        categoryUuid: categoryUuid ?? this.categoryUuid,
        tags: tags ?? this.tags,
        tagUuids: tagUuids ?? this.tagUuids,
        account: account ?? this.account,
        accountUuid: accountUuid ?? this.accountUuid,
        titleMode: titleMode ?? this.titleMode,
        noteStyle: noteStyle ?? this.noteStyle,
        enabled: enabled ?? this.enabled,
        source: source ?? this.source,
        priority: priority ?? this.priority,
        hitCount: hitCount ?? this.hitCount,
        version: version ?? this.version,
        updatedAt: updatedAt,
      );
}

/// 同一家店在不同截图里写法不同（分店后缀、间隔号、空格），归一后当成一条习惯。
/// 「小岛CAFE手冲·甜品（一号店）」和「小岛CAFE手冲甜品」→ 同一个 key。
String normalizeMerchantKey(String raw) {
  final base = raw
      .replaceAll(RegExp(r'[（(【\[][^）)】\]]*[）)】\]]'), '')
      .replaceAll(RegExp(r'[\s·•・\-—_|｜.,，。]'), '')
      .toLowerCase();
  return base.isEmpty ? raw.trim().toLowerCase() : base;
}

class AiMemoryData {
  const AiMemoryData({
    this.uuid = '',
    this.uuids = const [],
    required this.merchantKey,
    this.category = '',
    this.categoryUuid = '',
    this.tags = const [],
    this.tagUuids = const [],
    this.account = '',
    this.accountUuid = '',
    this.title = '',
    this.noteStyle = '',
    this.confidence = 0.5,
    this.hitCount = 0,
    this.state = 'active',
  });

  final String uuid;

  /// 合并进这一条的所有记录（同一家店的不同写法），删除时一起删。
  final List<String> uuids;
  final String merchantKey;
  final String category;
  final String categoryUuid;
  final List<String> tags;
  final List<String> tagUuids;
  final String account;
  final String accountUuid;
  final String title;
  final String noteStyle;
  final double confidence;
  final int hitCount;
  final String state;

  bool get active => state == 'active';

  Map<String, dynamic> toContextJson() => {
        'merchant': merchantKey,
        'kind': 'merchant',
        if (category.isNotEmpty) 'category': category,
        if (tags.isNotEmpty) 'tags': tags,
        if (account.isNotEmpty) 'account': account,
        if (title.isNotEmpty) 'title': title,
        if (noteStyle.isNotEmpty) 'note_style': noteStyle,
        'confidence': confidence,
      };
}

List<String> _decodeStringList(String raw) {
  try {
    final decoded = jsonDecode(raw);
    if (decoded is List) {
      return [
        for (final item in decoded)
          if (item != null && item.toString().trim().isNotEmpty)
            item.toString().trim(),
      ];
    }
  } catch (_) {}
  return const [];
}

Map<String, dynamic> _decodeMap(String raw) {
  try {
    final decoded = jsonDecode(raw);
    if (decoded is Map) return Map<String, dynamic>.from(decoded);
  } catch (_) {}
  return const {};
}

/// AI 偏好、教过的规则与商户习惯的本地仓库。
/// 某部手机对这本账的网盘备份情况。随账本同步，共用这本账的其他手机也看得到。
class BackupNote {
  const BackupNote({
    required this.deviceId,
    required this.who,
    this.at,
    this.images = 0,
    this.pending = 0,
  });

  final String deviceId;

  /// 那部手机上「我」的名字；没有就是空的。
  final String who;

  /// 上次备份成功的时间。
  final DateTime? at;
  final int images;

  /// 还没传上去的图片数。
  final int pending;

  String get label => who.isEmpty ? '另一部手机' : '$who的手机';

  /// 超过 3 天没成功，该提醒对方看看了。
  bool stale(DateTime now) => at == null || now.difference(at!) > const Duration(days: 3);
}

class AiPreferencesRepository {
  AiPreferencesRepository(this.db);

  final AppDatabase db;
  static const _uuid = Uuid();

  static DateTime _now() => DateTime.now();
  static int _epochSeconds(DateTime t) => t.millisecondsSinceEpoch ~/ 1000;
  static String _clip(String s, int max) => s.length <= max ? s : s.substring(0, max);

  // ---------------------------------------------------------------------------
  // 偏好
  // ---------------------------------------------------------------------------

  AiProfileData _profileFromRow(AiProfile row) => AiProfileData(
        uuid: row.uuid,
        level: aiLevels.contains(row.level) ? row.level : 'standard',
        memoryOn: row.autoLearn,
        customPrompt: row.customFocus,
      );

  /// 读取某个用户的偏好；没有记录时返回默认（不写库，供 context 组装用）。
  Future<AiProfileData> readProfile({
    required int ledgerId,
    required String owner,
  }) async {
    final rows = await (db.select(db.aiProfiles)
          ..where((p) =>
              p.ledgerId.equals(ledgerId) &
              p.ownerUsername.equals(owner) &
              p.deletedAt.isNull())
          ..limit(1))
        .get();
    if (rows.isEmpty) return const AiProfileData();
    return _profileFromRow(rows.first);
  }

  /// 读取并确保有记录（设置页保存时用）。
  Future<AiProfileData> ensureProfile({
    required int ledgerId,
    required String owner,
  }) async {
    final existing = await (db.select(db.aiProfiles)
          ..where((p) =>
              p.ledgerId.equals(ledgerId) &
              p.ownerUsername.equals(owner) &
              p.deletedAt.isNull())
          ..limit(1))
        .get();
    if (existing.isNotEmpty) return _profileFromRow(existing.first);
    final now = _now();
    final uuid = _uuid.v4();
    await db.into(db.aiProfiles).insert(
          AiProfilesCompanion.insert(
            uuid: uuid,
            createdAt: now,
            updatedAt: now,
            deviceId: Value(db.deviceId),
            rev: const Value(1),
            ledgerId: ledgerId,
            ownerUsername: Value(owner),
          ),
        );
    return AiProfileData(uuid: uuid);
  }

  Future<AiProfileData> saveProfile({
    required int ledgerId,
    required String owner,
    required AiProfileData data,
  }) async {
    final existing = await ensureProfile(ledgerId: ledgerId, owner: owner);
    final now = _now();
    final updated = AiProfileData(
      uuid: existing.uuid,
      level: aiLevels.contains(data.level) ? data.level : 'standard',
      memoryOn: data.memoryOn,
      customPrompt: _clip(data.customPrompt.trim(), AiProfileData.maxPromptLength),
    );
    await db.customStatement(
      'UPDATE ai_profiles SET level = ?, auto_learn = ?, custom_focus = ?, updated_at = ?, '
      'rev = rev + 1 WHERE uuid = ?',
      [
        updated.level,
        updated.memoryOn ? 1 : 0,
        updated.customPrompt,
        _epochSeconds(now),
        existing.uuid,
      ],
    );
    db.markTablesUpdated([db.aiProfiles]);
    return updated;
  }

  // ---------------------------------------------------------------------------
  // 规则
  // ---------------------------------------------------------------------------

  AiRuleData _ruleFromRow(AiRule row) {
    final match = _decodeMap(row.matchJson);
    final actions = _decodeMap(row.actionsJson);
    final keywords = <String>[
      for (final k in (match['keywords'] is List ? match['keywords'] as List : const []))
        if (k != null && k.toString().trim().isNotEmpty) k.toString().trim(),
      if (match['merchant'] != null && match['merchant'].toString().trim().isNotEmpty)
        match['merchant'].toString().trim(),
    ];
    final tags = <String>[
      for (final t in (actions['tags'] is List ? actions['tags'] as List : const []))
        if (t != null && t.toString().trim().isNotEmpty) t.toString().trim(),
    ];
    final tagUuids = <String>[
      for (final t in (actions['tag_uuids'] is List ? actions['tag_uuids'] as List : const []))
        if (t != null && t.toString().trim().isNotEmpty) t.toString().trim(),
    ];
    return AiRuleData(
      uuid: row.uuid,
      text: row.ruleText,
      kind: row.kind,
      ownerUsername: row.ownerUsername,
      scopeType: row.scopeType,
      scopeValue: row.scopeValue,
      keywords: keywords,
      category: (actions['category'] ?? '').toString(),
      categoryUuid: (actions['category_uuid'] ?? '').toString(),
      tags: tags,
      tagUuids: tagUuids,
      account: (actions['account'] ?? '').toString(),
      accountUuid: (actions['account_uuid'] ?? '').toString(),
      titleMode: (actions['title_mode'] ?? '').toString(),
      noteStyle: (actions['note_style'] ?? '').toString(),
      enabled: row.enabled,
      source: row.source,
      priority: row.priority,
      hitCount: row.hitCount,
      version: row.version,
      updatedAt: row.updatedAt,
    );
  }

  /// 读取本地分类/标签/账户，用于保存时记录稳定 UUID、展示时按 UUID 解析最新名称。
  Future<Map<String, dynamic>> _loadRefValues() async {
    final categories = await (db.select(db.categories)
          ..where((c) => c.deletedAt.isNull()))
        .get();
    final tags = await (db.select(db.tags)..where((t) => t.deletedAt.isNull())).get();
    final accounts = await (db.select(db.accounts)
          ..where((a) => a.deletedAt.isNull()))
        .get();
    final catById = {for (final c in categories) c.id: c};
    String catPath(Category c) {
      if (c.parentId == null) return c.name;
      final parent = catById[c.parentId];
      return parent == null ? c.name : '${parent.name}/${c.name}';
    }

    Category? findCategory(String raw) {
      final value = raw.trim().replaceAll('／', '/');
      if (value.isEmpty) return null;
      final parts = value.split('/').map((s) => s.trim()).where((s) => s.isNotEmpty).toList();
      if (parts.length >= 2) {
        for (final top in categories.where((c) => c.parentId == null)) {
          if (top.name != parts.first) continue;
          for (final child in categories) {
            if (child.parentId == top.id && child.name == parts[1]) return child;
          }
        }
      }
      for (final c in categories) {
        if (c.parentId == null && c.name == parts.last) return c;
      }
      for (final c in categories) {
        if (c.name == parts.last) return c;
      }
      return null;
    }

    return {
      'categories': categories,
      'tags': tags,
      'accounts': accounts,
      'findCategory': findCategory,
      'catPath': catPath,
      'catPathByUuid': {for (final c in categories) c.uuid: catPath(c)},
      'tagByUuid': {for (final t in tags) t.uuid: t.name},
      'accountByUuid': {for (final a in accounts) a.uuid: a.name},
    };
  }

  AiRuleData _resolveRule(AiRuleData r, Map<String, dynamic> refs) {
    final catPathByUuid = refs['catPathByUuid'] as Map<String, String>;
    final tagByUuid = refs['tagByUuid'] as Map<String, String>;
    final accountByUuid = refs['accountByUuid'] as Map<String, String>;
    final category = r.categoryUuid.isNotEmpty
        ? (catPathByUuid[r.categoryUuid] ?? r.category)
        : r.category;
    final account = r.accountUuid.isNotEmpty
        ? (accountByUuid[r.accountUuid] ?? r.account)
        : r.account;
    final tags = r.tagUuids.isNotEmpty
        ? [for (final id in r.tagUuids) if (tagByUuid[id] != null) tagByUuid[id]!]
        : r.tags;
    return r.copyWith(category: category, account: account, tags: tags);
  }

  AiMemoryData _resolveMemory(AiMemoryData m, Map<String, dynamic> refs) {
    final catPathByUuid = refs['catPathByUuid'] as Map<String, String>;
    final tagByUuid = refs['tagByUuid'] as Map<String, String>;
    final accountByUuid = refs['accountByUuid'] as Map<String, String>;
    final category = m.categoryUuid.isNotEmpty
        ? (catPathByUuid[m.categoryUuid] ?? m.category)
        : m.category;
    final account = m.accountUuid.isNotEmpty
        ? (accountByUuid[m.accountUuid] ?? m.account)
        : m.account;
    final tags = m.tagUuids.isNotEmpty
        ? [for (final id in m.tagUuids) if (tagByUuid[id] != null) tagByUuid[id]!]
        : m.tags;
    return AiMemoryData(
      uuid: m.uuid,
      uuids: m.uuids,
      merchantKey: m.merchantKey,
      category: category,
      categoryUuid: m.categoryUuid,
      tags: tags,
      tagUuids: m.tagUuids,
      account: account,
      accountUuid: m.accountUuid,
      title: m.title,
      noteStyle: m.noteStyle,
      confidence: m.confidence,
      hitCount: m.hitCount,
      state: m.state,
    );
  }

  /// 当前用户生效的规则：自己的 + 两人共用的（ownerUsername 为空）。
  Future<List<AiRuleData>> listRules({
    required int ledgerId,
    required String owner,
    bool includeDisabled = false,
  }) async {
    final rows = await (db.select(db.aiRules)
          ..where((r) {
            Expression<bool> e = r.ledgerId.equals(ledgerId) &
                r.deletedAt.isNull() &
                (r.ownerUsername.equals(owner) |
                    r.ownerUsername.equals('') |
                    r.scopeType.equals('ledger'));
            if (!includeDisabled) e = e & r.enabled.equals(true);
            return e;
          })
          ..orderBy([
            (r) => OrderingTerm.desc(r.priority),
            (r) => OrderingTerm.desc(r.updatedAt),
          ]))
        .get();
    final refs = await _loadRefValues();
    return [for (final row in rows) _resolveRule(_ruleFromRow(row), refs)];
  }

  Future<AiRuleData> saveRule({
    required int ledgerId,
    required String owner,
    required AiRuleData data,
  }) async {
    final now = _now();
    final shared = data.scopeType == 'ledger';
    final keywords = [
      for (final k in data.keywords)
        if (k.trim().isNotEmpty) k.trim(),
    ];
    final tags = [
      for (final t in data.tags)
        if (t.trim().isNotEmpty) t.trim(),
    ];
    final matchJson = jsonEncode({
      if (keywords.isNotEmpty) 'keywords': keywords,
    });
    // 保存时把分类/标签/账户名称解析成稳定 UUID（同时保留名称兜底），
    // 这样其他设备改名后规则仍然能按 UUID 找到最新名称。
    final refs = await _loadRefValues();
    final findCategory = refs['findCategory'] as Category? Function(String);
    final catPath = refs['catPath'] as String Function(Category);
    final categories = refs['categories'] as List<Category>;
    final allTags = refs['tags'] as List<Tag>;
    final allAccounts = refs['accounts'] as List<Account>;
    Category? cat;
    if (data.category.trim().isNotEmpty) {
      cat = data.categoryUuid.isNotEmpty
          ? categories.where((c) => c.uuid == data.categoryUuid).firstOrNull
          : null;
      cat ??= findCategory(data.category);
    }
    final categoryName = cat == null ? data.category.trim() : catPath(cat);
    final categoryUuid = cat?.uuid ?? data.categoryUuid;
    final tagUuids = <String>[];
    final tagNames = <String>[];
    for (final name in tags) {
      final found = allTags.where((t) => t.name == name).firstOrNull;
      if (found != null) {
        if (!tagUuids.contains(found.uuid)) {
          tagUuids.add(found.uuid);
          tagNames.add(found.name);
        }
      } else if (!tagNames.contains(name)) {
        tagNames.add(name);
      }
    }
    Account? account;
    if (data.account.trim().isNotEmpty) {
      account = data.accountUuid.isNotEmpty
          ? allAccounts.where((a) => a.uuid == data.accountUuid).firstOrNull
          : null;
      account ??= allAccounts.where((a) => a.name == data.account.trim()).firstOrNull;
    }
    final accountName = account?.name ?? data.account.trim();
    final accountUuid = account?.uuid ?? data.accountUuid;
    final actionsJson = jsonEncode({
      if (categoryName.isNotEmpty) 'category': categoryName,
      if (categoryUuid.isNotEmpty) 'category_uuid': categoryUuid,
      if (tagNames.isNotEmpty) 'tags': tagNames,
      if (tagUuids.isNotEmpty) 'tag_uuids': tagUuids,
      if (accountName.isNotEmpty) 'account': accountName,
      if (accountUuid.isNotEmpty) 'account_uuid': accountUuid,
      if (data.titleMode.trim().isNotEmpty) 'title_mode': data.titleMode.trim(),
      if (data.noteStyle.trim().isNotEmpty) 'note_style': data.noteStyle.trim(),
    });
    final kind = aiRuleKinds.containsKey(data.kind) ? data.kind : 'general';
    final text = data.text.trim();
    if (text.isEmpty) {
      throw ArgumentError('规则内容不能为空');
    }

    AiRuleData saved;
    final uuid = data.uuid.isNotEmpty ? data.uuid : _uuid.v4();
    final existingRows = await (db.select(db.aiRules)
          ..where((r) => r.uuid.equals(uuid) & r.deletedAt.isNull())
          ..limit(1))
        .get();
    if (existingRows.isEmpty) {
      final version = 1;
      await db.into(db.aiRules).insert(
            AiRulesCompanion.insert(
              uuid: uuid,
              createdAt: now,
              updatedAt: now,
              deviceId: Value(db.deviceId),
              rev: const Value(1),
              ledgerId: ledgerId,
              ownerUsername: Value(shared ? '' : owner),
              ruleText: text,
              kind: Value(kind),
              scopeType: Value(shared ? 'ledger' : 'personal'),
              scopeValue: Value(data.scopeValue.trim()),
              matchJson: Value(matchJson),
              actionsJson: Value(actionsJson),
              enabled: Value(data.enabled),
              source: Value(data.source),
              priority: Value(data.priority),
              hitCount: const Value(0),
              version: Value(version),
            ),
          );
      saved = data.copyWith(
        uuid: uuid,
        text: text,
        kind: kind,
        ownerUsername: shared ? '' : owner,
        scopeType: shared ? 'ledger' : 'personal',
        keywords: keywords,
        category: categoryName,
        categoryUuid: categoryUuid,
        tags: tagNames,
        tagUuids: tagUuids,
        account: accountName,
        accountUuid: accountUuid,
        version: version,
      );
    } else {
      final old = _ruleFromRow(existingRows.first);
      final version = old.version + 1;
      await db.customStatement(
        'UPDATE ai_rules SET owner_username = ?, rule_text = ?, kind = ?, '
        'scope_type = ?, scope_value = ?, match_json = ?, actions_json = ?, '
        'enabled = ?, source = ?, priority = ?, version = ?, updated_at = ?, '
        'rev = rev + 1 WHERE uuid = ?',
        [
          shared ? '' : owner,
          text,
          kind,
          shared ? 'ledger' : 'personal',
          data.scopeValue.trim(),
          matchJson,
          actionsJson,
          data.enabled ? 1 : 0,
          data.source,
          data.priority,
          version,
          _epochSeconds(now),
          uuid,
        ],
      );
      db.markTablesUpdated([db.aiRules]);
      saved = data.copyWith(
        uuid: uuid,
        text: text,
        kind: kind,
        ownerUsername: shared ? '' : owner,
        scopeType: shared ? 'ledger' : 'personal',
        keywords: keywords,
        category: categoryName,
        categoryUuid: categoryUuid,
        tags: tagNames,
        tagUuids: tagUuids,
        account: accountName,
        accountUuid: accountUuid,
        version: version,
      );
    }
    return saved;
  }

  /// 忘掉一条规则。[byUser] 为 false 表示每日总结自己认为过时而删，以后允许再学到。
  Future<void> deleteRule(AiRuleData rule, {bool byUser = true}) async {
    final now = _epochSeconds(_now());
    await db.customStatement(
      'UPDATE ai_rules SET deleted_at = ?, enabled = ?, updated_at = ?, rev = rev + 1 WHERE uuid = ?',
      [now, byUser ? 1 : 0, now, rule.uuid],
    );
    db.markTablesUpdated([db.aiRules]);
  }

  /// 撤销「忘掉」。
  Future<void> restoreRule(String uuid) async {
    await db.customStatement(
      'UPDATE ai_rules SET deleted_at = NULL, enabled = 1, updated_at = ?, rev = rev + 1 WHERE uuid = ?',
      [_epochSeconds(_now()), uuid],
    );
    db.markTablesUpdated([db.aiRules]);
  }

  /// 用户亲手删掉过的自动总结，下次总结时告诉 AI 别再加回来。
  Future<List<String>> forgottenLearnedTexts({
    required int ledgerId,
    required String owner,
  }) async {
    final rows = await (db.select(db.aiRules)
          ..where((r) =>
              r.ledgerId.equals(ledgerId) &
              r.ownerUsername.equals(owner) &
              r.source.equals(AiRuleData.sourceLearned) &
              r.enabled.equals(true) &
              r.deletedAt.isNotNull())
          ..orderBy([(r) => OrderingTerm.desc(r.updatedAt)])
          ..limit(20))
        .get();
    return [for (final r in rows) r.ruleText];
  }

  // ---------------------------------------------------------------------------
  // 学到的记忆
  // ---------------------------------------------------------------------------

  AiMemoryData _memoryFromRow(AiMemory row) {
    final value = _decodeMap(row.valueJson);
    return AiMemoryData(
      uuid: row.uuid,
      merchantKey: row.merchantKey,
      category: (value['category'] ?? '').toString(),
      categoryUuid: (value['category_uuid'] ?? '').toString(),
      tags: _decodeStringList(jsonEncode(value['tags'] ?? const [])),
      tagUuids: _decodeStringList(jsonEncode(value['tag_uuids'] ?? const [])),
      account: (value['account'] ?? '').toString(),
      accountUuid: (value['account_uuid'] ?? '').toString(),
      title: (value['title'] ?? '').toString(),
      noteStyle: (value['note_style'] ?? '').toString(),
      confidence: row.confidence,
      hitCount: row.hitCount,
      state: row.state,
    );
  }

  /// 商户习惯；同一家店的不同写法合并成一条：内容以最近一次为准，次数相加。
  Future<List<AiMemoryData>> listMemories({
    required int ledgerId,
    required String owner,
  }) async {
    final rows = await (db.select(db.aiMemories)
          ..where((m) =>
              m.ledgerId.equals(ledgerId) &
              m.deletedAt.isNull() &
              m.kind.equals('merchant') &
              m.state.equals('active') &
              (m.ownerUsername.equals(owner) | m.ownerUsername.equals('')))
          ..orderBy([
            (m) => OrderingTerm.desc(m.updatedAt),
            (m) => OrderingTerm.desc(m.id),
          ]))
        .get();
    final groups = <String, List<AiMemory>>{};
    for (final row in rows) {
      groups.putIfAbsent(normalizeMerchantKey(row.merchantKey), () => []).add(row);
    }
    final refs = await _loadRefValues();
    final merged = <AiMemoryData>[];
    for (final group in groups.values) {
      final latest = _memoryFromRow(group.first);
      final shortest = group.map((r) => r.merchantKey).reduce((a, b) => b.length < a.length ? b : a);
      merged.add(_resolveMemory(
        AiMemoryData(
          uuid: latest.uuid,
          uuids: [for (final r in group) r.uuid],
          merchantKey: shortest,
          category: latest.category,
          categoryUuid: latest.categoryUuid,
          tags: latest.tags,
          tagUuids: latest.tagUuids,
          account: latest.account,
          accountUuid: latest.accountUuid,
          title: latest.title,
          noteStyle: latest.noteStyle,
          confidence: group.map((r) => r.confidence).reduce((a, b) => a > b ? a : b),
          hitCount: group.fold(0, (sum, r) => sum + r.hitCount),
          state: latest.state,
        ),
        refs,
      ));
    }
    // List.sort 不稳定：次数相同时按最近使用排，显式带上原顺序。
    final order = {for (var i = 0; i < merged.length; i++) merged[i].uuid: i};
    merged.sort((a, b) {
      final byHits = b.hitCount.compareTo(a.hitCount);
      return byHits != 0 ? byHits : order[a.uuid]!.compareTo(order[b.uuid]!);
    });
    return merged;
  }

  /// 用户勾了「记住这家店」后调用：把商户 → 分类/标签/账户/标题/备注风格记下来。
  Future<void> learnFromSavedBill({
    required int ledgerId,
    required String owner,
    required String merchant,
    required String title,
    required String note,
    required String categoryPath,
    String accountName = '',
    List<String> tagNames = const [],
  }) async {
    final key = merchant.trim().isNotEmpty ? merchant.trim() : title.trim();
    if (key.isEmpty) return;
    final now = _now();
    final normalized = normalizeMerchantKey(key);
    final candidates = await (db.select(db.aiMemories)
          ..where((m) =>
              m.ledgerId.equals(ledgerId) &
              m.ownerUsername.equals(owner) &
              m.kind.equals('merchant') &
              m.deletedAt.isNull()))
        .get();
    // 优先更新写法完全一样的那条，没有再找同一家店的其他写法。
    final existingRows = [
      ...candidates.where((m) => m.merchantKey == key),
      ...candidates.where(
        (m) => m.merchantKey != key && normalizeMerchantKey(m.merchantKey) == normalized,
      ),
    ];
    final firstLine = note.trim().split(RegExp(r'[\r\n]')).first.trim();
    final noteStyle = firstLine.length > 60
        ? '${firstLine.substring(0, 60)}…'
        : firstLine;
    final refs = await _loadRefValues();
    final findCategory = refs['findCategory'] as Category? Function(String);
    final catPath = refs['catPath'] as String Function(Category);
    final allTags = refs['tags'] as List<Tag>;
    final allAccounts = refs['accounts'] as List<Account>;
    final cat = findCategory(categoryPath);
    final canonicalCategory = cat == null ? categoryPath.trim() : catPath(cat);
    final tagUuids = <String>[];
    for (final name in tagNames) {
      final found = allTags.where((t) => t.name == name).firstOrNull;
      if (found != null && !tagUuids.contains(found.uuid)) tagUuids.add(found.uuid);
    }
    final account = allAccounts.where((a) => a.name == accountName.trim()).firstOrNull;
    final valueJson = jsonEncode({
      if (canonicalCategory.isNotEmpty) 'category': canonicalCategory,
      if (cat != null) 'category_uuid': cat.uuid,
      if (tagNames.isNotEmpty) 'tags': tagNames,
      if (tagUuids.isNotEmpty) 'tag_uuids': tagUuids,
      if (accountName.trim().isNotEmpty) 'account': accountName.trim(),
      if (account != null) 'account_uuid': account.uuid,
      if (title.trim().isNotEmpty) 'title': title.trim(),
      if (noteStyle.isNotEmpty) 'note_style': noteStyle,
    });
    if (existingRows.isEmpty) {
      await db.into(db.aiMemories).insert(
            AiMemoriesCompanion.insert(
              uuid: _uuid.v4(),
              createdAt: now,
              updatedAt: now,
              deviceId: Value(db.deviceId),
              rev: const Value(1),
              ledgerId: ledgerId,
              ownerUsername: Value(owner),
              merchantKey: key,
              kind: const Value('merchant'),
              valueJson: Value(valueJson),
              confidence: const Value(0.55),
              hitCount: const Value(1),
              state: const Value('active'),
            ),
          );
    } else {
      await db.customStatement(
        'UPDATE ai_memories SET value_json = ?, confidence = MIN(0.95, confidence + 0.05), '
        'hit_count = hit_count + 1, updated_at = ?, rev = rev + 1 WHERE uuid = ?',
        [valueJson, _epochSeconds(now), existingRows.first.uuid],
      );
      db.markTablesUpdated([db.aiMemories]);
    }
  }

  /// 按已保存的账单记住这家店（读取最终分类/标签/账户/标题/备注）。
  Future<void> learnFromSavedBillId({
    required int billId,
    required String owner,
  }) async {
    final bill = await (db.select(db.bills)
          ..where((b) => b.id.equals(billId) & b.deletedAt.isNull()))
        .getSingleOrNull();
    if (bill == null) return;
    final categories = await (db.select(db.categories)
          ..where((c) => c.deletedAt.isNull()))
        .get();
    final catById = {for (final c in categories) c.id: c};
    var categoryPath = '';
    if (bill.categoryId != null) {
      final cat = catById[bill.categoryId];
      if (cat != null) {
        final parent = cat.parentId == null ? null : catById[cat.parentId];
        categoryPath = parent == null ? cat.name : '${parent.name}/${cat.name}';
      }
    }
    final links = await (db.select(db.billTags)
          ..where((bt) => bt.billId.equals(billId) & bt.deletedAt.isNull()))
        .get();
    final tagIds = {for (final l in links) l.tagId};
    final tags = await (db.select(db.tags)..where((t) => t.deletedAt.isNull())).get();
    final tagNames = [
      for (final t in tags)
        if (tagIds.contains(t.id)) t.name,
    ];
    final accounts = await (db.select(db.accounts)
          ..where((a) => a.deletedAt.isNull()))
        .get();
    final accountName = bill.accountId == null
        ? bill.account
        : (accounts.where((a) => a.id == bill.accountId).firstOrNull?.name ?? bill.account);
    await learnFromSavedBill(
      ledgerId: bill.ledgerId,
      owner: owner,
      merchant: bill.merchant,
      title: bill.title,
      note: bill.note,
      categoryPath: categoryPath,
      accountName: accountName,
      tagNames: tagNames,
    );
  }

  /// 手动改某家店的归类（[category] 形如「餐饮/奶茶」）。
  Future<void> setMemoryCategory(AiMemoryData memory, String category) async {
    final row = await (db.select(db.aiMemories)
          ..where((m) => m.uuid.equals(memory.uuid)))
        .getSingleOrNull();
    if (row == null) return;
    final refs = await _loadRefValues();
    final cat = (refs['findCategory'] as Category? Function(String))(category);
    if (cat == null) return;
    final value = Map<String, dynamic>.of(_decodeMap(row.valueJson))
      ..['category'] = (refs['catPath'] as String Function(Category))(cat)
      ..['category_uuid'] = cat.uuid;
    // 同一家店的其他写法一起改，避免之后又以旧归类为准。
    for (final uuid in memory.uuids.isEmpty ? [memory.uuid] : memory.uuids) {
      await db.customStatement(
        'UPDATE ai_memories SET value_json = ?, updated_at = ?, rev = rev + 1 WHERE uuid = ?',
        [jsonEncode(value), _epochSeconds(_now()), uuid],
      );
    }
    db.markTablesUpdated([db.aiMemories]);
  }

  Future<void> deleteMemory(AiMemoryData memory) async {
    final now = _epochSeconds(_now());
    for (final uuid in memory.uuids.isEmpty ? [memory.uuid] : memory.uuids) {
      await db.customStatement(
        'UPDATE ai_memories SET deleted_at = ?, updated_at = ?, rev = rev + 1 WHERE uuid = ?',
        [now, now, uuid],
      );
    }
    db.markTablesUpdated([db.aiMemories]);
  }

  /// 撤销 [deleteMemory]。
  Future<void> restoreMemories(Iterable<String> uuids) async {
    for (final uuid in uuids) {
      await db.customStatement(
        'UPDATE ai_memories SET deleted_at = NULL, updated_at = ?, rev = rev + 1 WHERE uuid = ?',
        [_epochSeconds(_now()), uuid],
      );
    }
    db.markTablesUpdated([db.aiMemories]);
  }

  Future<void> clearMemories({required int ledgerId, required String owner}) async {
    final now = _now();
    await db.customStatement(
      'UPDATE ai_memories SET deleted_at = ?, updated_at = ?, rev = rev + 1 '
      "WHERE ledger_id = ? AND owner_username = ? AND kind = 'merchant' AND deleted_at IS NULL",
      [_epochSeconds(now), _epochSeconds(now), ledgerId, owner],
    );
    db.markTablesUpdated([db.aiMemories]);
  }

  // ---------------------------------------------------------------------------
  // 遮挡词、每天总结开关
  //
  // 都借用 ai_memories 表存，这样跟着账本同步，又不用改同步格式（改了的话新旧版本
  // 混用时会对不上）。旧版 App 只看 kind = merchant、state = active、归自己的记忆，
  // 这些它看不到，也不会发给 AI。

  /// 全家共用的内容记在这个名下。用户名和成员编号里都不会有 #。
  static const sharedOwner = '#ledger';
  static const _wordKind = 'private_word';
  static const _settingKind = 'setting';
  static const _reflectKey = '#reflect';

  Future<List<AiMemory>> _extras(int ledgerId, String owner, String kind) =>
      (db.select(db.aiMemories)
            ..where((m) =>
                m.ledgerId.equals(ledgerId) &
                m.ownerUsername.equals(owner) &
                m.kind.equals(kind) &
                m.deletedAt.isNull())
            ..orderBy([(m) => OrderingTerm.asc(m.createdAt), (m) => OrderingTerm.asc(m.id)]))
          .get();

  Future<void> _addExtra(int ledgerId, String owner, String kind, String key, String value) {
    final now = _now();
    return db.into(db.aiMemories).insert(
          AiMemoriesCompanion.insert(
            uuid: _uuid.v4(),
            createdAt: now,
            updatedAt: now,
            deviceId: Value(db.deviceId),
            rev: const Value(1),
            ledgerId: ledgerId,
            ownerUsername: Value(owner),
            merchantKey: key,
            kind: Value(kind),
            valueJson: Value(value),
            state: const Value('hidden'),
          ),
        );
  }

  /// 全家共用的遮挡词（家人姓名、小区名等），发给 AI 之前换成代号。
  Future<List<String>> privateWords(int ledgerId) async => {
        for (final r in await _extras(ledgerId, sharedOwner, _wordKind)) r.merchantKey,
      }.take(AiPrivateWords.maxCount).toList();

  /// 改成 [words]；返回实际存下的（去空白、去重，太短太长的不收）。
  Future<List<String>> savePrivateWords(int ledgerId, Iterable<String> words) async {
    final clean = AiPrivateWords.clean(words);
    final rows = await _extras(ledgerId, sharedOwner, _wordKind);
    final have = {for (final r in rows) r.merchantKey};
    final now = _epochSeconds(_now());
    await db.transaction(() async {
      for (final r in rows.where((r) => !clean.contains(r.merchantKey))) {
        await db.customStatement(
          'UPDATE ai_memories SET deleted_at = ?, updated_at = ?, rev = rev + 1 WHERE uuid = ?',
          [now, now, r.uuid],
        );
      }
      for (final w in clean.where((w) => !have.contains(w))) {
        await _addExtra(ledgerId, sharedOwner, _wordKind, w, '{}');
      }
    });
    db.markTablesUpdated([db.aiMemories]);
    return clean;
  }

  /// 「每天总结我的修改」开没开；这本账里没设过返回 null。
  Future<bool?> reflectOn({required int ledgerId, required String owner}) async {
    final rows = await _extras(ledgerId, owner, _settingKind);
    final mine = rows.where((r) => r.merchantKey == _reflectKey).toList()
      ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    return mine.isEmpty ? null : _decodeMap(mine.first.valueJson)['on'] != false;
  }

  Future<void> setReflectOn({
    required int ledgerId,
    required String owner,
    required bool on,
  }) async {
    final value = jsonEncode({'on': on});
    final rows = (await _extras(ledgerId, owner, _settingKind))
        .where((r) => r.merchantKey == _reflectKey)
        .toList();
    if (rows.isEmpty) {
      await _addExtra(ledgerId, owner, _settingKind, _reflectKey, value);
    } else {
      for (final r in rows) {
        await db.customStatement(
          'UPDATE ai_memories SET value_json = ?, updated_at = ?, rev = rev + 1 WHERE uuid = ?',
          [value, _epochSeconds(_now()), r.uuid],
        );
      }
    }
    db.markTablesUpdated([db.aiMemories]);
  }

  // ---------------------------------------------------------------------------
  // 网盘备份情况：一部手机负责备份，共用这本账的其他手机看得到
  //
  // 和上面一样借用 ai_memories：归 #ledger，键是设备编号，各写各的，不会互相覆盖。

  static const backupKind = 'backup_status';

  Future<Ledger?> _onlyLedger() => (db.select(db.ledgers)
        ..where((l) => l.deletedAt.isNull())
        ..limit(1))
      .getSingleOrNull();

  /// 记下这部手机备份这本账的情况；[on] 为假表示不再备份。
  Future<void> saveBackupNote({
    required String who,
    required bool on,
    DateTime? at,
    int images = 0,
    int pending = 0,
  }) async {
    final ledger = await _onlyLedger();
    if (ledger == null) return;
    final rows = (await _extras(ledger.id, sharedOwner, backupKind))
        .where((r) => r.merchantKey == db.deviceId)
        .toList();
    if (rows.isEmpty && !on) return;
    final value = jsonEncode({
      'on': on,
      // 恢复成新账本后编号会变，旧的记录就不算数了。
      'ledger': ledger.uuid,
      'who': _clip(who.trim(), 32),
      'at': at?.toUtc().toIso8601String(),
      'images': images,
      'pending': pending,
    });
    if (rows.isEmpty) {
      await _addExtra(ledger.id, sharedOwner, backupKind, db.deviceId, value);
    } else {
      for (final r in rows) {
        await db.customStatement(
          'UPDATE ai_memories SET value_json = ?, updated_at = ?, rev = rev + 1 WHERE uuid = ?',
          [value, _epochSeconds(_now()), r.uuid],
        );
      }
    }
    db.markTablesUpdated([db.aiMemories]);
  }

  /// 别的手机对这本账的备份情况（只列还开着的），最近成功的在前。
  Future<List<BackupNote>> otherBackups() async {
    final ledger = await _onlyLedger();
    if (ledger == null) return const [];
    final latest = <String, AiMemory>{};
    for (final r in await _extras(ledger.id, sharedOwner, backupKind)) {
      final had = latest[r.merchantKey];
      if (had == null || r.updatedAt.isAfter(had.updatedAt)) latest[r.merchantKey] = r;
    }
    final notes = <BackupNote>[];
    for (final r in latest.values) {
      if (r.merchantKey == db.deviceId) continue;
      final v = _decodeMap(r.valueJson);
      if (v['on'] != true || v['ledger'] != ledger.uuid) continue;
      notes.add(
        BackupNote(
          deviceId: r.merchantKey,
          who: (v['who'] ?? '').toString(),
          at: DateTime.tryParse((v['at'] ?? '').toString())?.toLocal(),
          images: (v['images'] as num?)?.toInt() ?? 0,
          pending: (v['pending'] as num?)?.toInt() ?? 0,
        ),
      );
    }
    final never = DateTime.fromMillisecondsSinceEpoch(0);
    return notes..sort((a, b) => (b.at ?? never).compareTo(a.at ?? never));
  }

  // ---------------------------------------------------------------------------
  // 组装 context.ai
  // ---------------------------------------------------------------------------

  /// 生成传给 AI 的 `context.ai`；全部默认/为空时返回 null。
  ///
  /// [relevantTo] 是这次的文字（截图 OCR），只带对得上的规则和商户；为 null 表示手机不知道内容
  /// （图片交给服务器认字），由服务端筛。[forAssistant] 时带上全部规则和它们的 id，供助手增删。
  Future<Map<String, dynamic>?> buildAiContext({
    required int ledgerId,
    required String owner,
    String? relevantTo,
    bool forAssistant = false,
  }) async {
    final profile = await readProfile(ledgerId: ledgerId, owner: owner);
    final match = relevantTo == null ? null : AiRelevance(relevantTo);
    final rules = [
      for (final r in await listRules(ledgerId: ledgerId, owner: owner))
        if ((profile.memoryOn || !r.learned) &&
            (forAssistant || match == null || r.keywords.isEmpty || r.keywords.any(match.phrase)))
          r,
    ];
    final memories = !profile.memoryOn
        ? const <AiMemoryData>[]
        : [
            for (final m in await listMemories(ledgerId: ledgerId, owner: owner))
              if (match == null || match.merchant(m.merchantKey)) m,
          ];
    if (profile.level == 'standard' &&
        profile.customPrompt.isEmpty &&
        rules.isEmpty &&
        memories.isEmpty) {
      return null;
    }
    return {
      'level': profile.level,
      if (profile.customPrompt.isNotEmpty) 'custom_focus': profile.customPrompt,
      if (rules.isNotEmpty)
        'rules': [for (final r in rules.take(40)) r.toContextJson(withId: forAssistant)],
      if (memories.isNotEmpty)
        'memories': [for (final m in memories.take(30)) m.toContextJson()],
    };
  }
}
