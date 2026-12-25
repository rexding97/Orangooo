import 'dart:async';
import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/theme/theme_controller.dart';
import '../data/database/app_database.dart';
import '../data/database/tables.dart';
import '../data/ledgers/ledger_providers.dart';
import '../data/providers.dart';
import '../sync/sync_providers.dart';
import 'agent_actions.dart';
import 'ai_channel.dart';
import 'ai_context_builder.dart';
import 'brain/ai_brain.dart';
import 'ai_preferences.dart';
import 'ai_rule_service.dart';
import 'ai_server.dart';

/// 一笔 AI 账单被用户改过的内容：字段名 → (改之前, 改之后)。
class AiBillChange {
  const AiBillChange({required this.billUuid, required this.current, required this.fields});

  final String billUuid;

  /// 账单现在的内容（总结成功后作为新的对比基准）。
  final Map<String, String> current;
  final Map<String, (String, String)> fields;

  Map<String, dynamic> toJson() => {
        'merchant': current['商户'] ?? '',
        'title': current['标题'] ?? '',
        'category': current['分类'] ?? '',
        'account': current['账户'] ?? '',
        'fields': [
          for (final e in fields.entries)
            {
              'field': e.key,
              'before': e.value.$1,
              'after': e.value.$2},
        ],
      };
}

/// 保存 AI 原始草稿，并找出用户后来改了哪些地方。
class AiBillDraftRepository {
  AiBillDraftRepository(this.db);

  final AppDatabase db;

  /// 草稿保留多久；更早的账单再改也不学了。
  static const keep = Duration(days: 30);

  Future<void> record({required int billId, required Map<String, String> draft}) async {
    if (draft.isEmpty) return;
    final bill = await (db.select(db.bills)..where((b) => b.id.equals(billId))).getSingleOrNull();
    if (bill == null) return;
    await db.into(db.aiBillDrafts).insert(
          AiBillDraftsCompanion.insert(
            billUuid: bill.uuid,
            baselineJson: jsonEncode(draft),
            createdAt: DateTime.now(),
          ),
          mode: InsertMode.insertOrReplace,
        );
  }

  /// [before] 之前记的 AI 账单里，和 AI 当时填的不一样的那些；最近的在前。
  /// AI 没认出账户、记一笔页面自动补上 [defaultAccount] 不算用户改的。
  Future<List<AiBillChange>> changes({
    required DateTime before,
    String defaultAccount = '',
    int limit = 30,
  }) async {
    final cutoff = DateTime.now().subtract(keep);
    await (db.delete(db.aiBillDrafts)..where((d) => d.createdAt.isSmallerThanValue(cutoff))).go();
    final drafts = await (db.select(db.aiBillDrafts)
          ..where((d) => d.createdAt.isSmallerThanValue(before))
          ..orderBy([(d) => OrderingTerm.desc(d.createdAt), (d) => OrderingTerm.desc(d.id)]))
        .get();
    if (drafts.isEmpty) return const [];
    final bills = {
      for (final b in await (db.select(db.bills)
            ..where((b) => b.uuid.isIn([for (final d in drafts) d.billUuid]) & b.deletedAt.isNull()))
          .get())
        b.uuid: b,
    };
    final names = await _Names.load(db);
    final out = <AiBillChange>[];
    for (final d in drafts) {
      final bill = bills[d.billUuid];
      if (bill == null) continue;
      final Map<String, String> base;
      try {
        base = (jsonDecode(d.baselineJson) as Map).map((k, v) => MapEntry('$k', '$v'));
      } catch (_) {
        continue;
      }
      final current = await names.describe(bill);
      final fields = {
        for (final e in current.entries)
          if (e.value != (base[e.key] ?? '')) e.key: (base[e.key] ?? '', e.value),
      };
      if (fields['账户'] case ('', final after) when after == defaultAccount) fields.remove('账户');
      if (fields.isEmpty) continue;
      out.add(AiBillChange(billUuid: d.billUuid, current: current, fields: fields));
      if (out.length >= limit) break;
    }
    return out;
  }

  /// 这些改动已经总结过：以现在的内容为新基准，之后再改才会再学。
  Future<void> markReviewed(List<AiBillChange> changes) => db.transaction(() async {
        for (final c in changes) {
          await (db.update(db.aiBillDrafts)..where((d) => d.billUuid.equals(c.billUuid)))
              .write(AiBillDraftsCompanion(baselineJson: Value(jsonEncode(c.current))));
        }
      });
}

/// 把草稿 / 账单统一成同一套可比较的文字。金额和日期改了学不出规律，不比较也不发出去。
Map<String, String> aiBillFacts({
  required bool isIncome,
  required String category,
  required String account,
  required List<String> tags,
  required String title,
  required String merchant,
  required String note,
}) =>
    {
      '类型': isIncome ? '收入' : '支出',
      '分类': category,
      '账户': account.trim(),
      '标签': (tags.toList()..sort()).join('、'),
      '标题': title.trim(),
      '商户': merchant.trim(),
      '备注': note.trim(),
    };

class _Names {
  _Names(this.db, this.categories, this.accounts, this.tags);

  final AppDatabase db;
  final Map<int, Category> categories;
  final Map<int, String> accounts;
  final Map<int, String> tags;

  static Future<_Names> load(AppDatabase db) async => _Names(
        db,
        {for (final c in await db.select(db.categories).get()) c.id: c},
        {for (final a in await db.select(db.accounts).get()) a.id: a.name},
        {
          for (final t in await (db.select(db.tags)..where((t) => t.deletedAt.isNull())).get())
            t.id: t.name,
        },
      );

  Future<Map<String, String>> describe(Bill b) async {
    final cat = categories[b.categoryId];
    final parent = categories[cat?.parentId];
    final links = await (db.select(db.billTags)
          ..where((l) => l.billId.equals(b.id) & l.deletedAt.isNull()))
        .get();
    return aiBillFacts(
      isIncome: b.type == BillType.income,
      category: cat == null ? '' : (parent == null ? cat.name : '${parent.name}/${cat.name}'),
      account: accounts[b.accountId] ?? b.account,
      tags: [for (final l in links) if (tags[l.tagId] != null) tags[l.tagId]!],
      title: b.title,
      merchant: b.merchant,
      note: b.note,
    );
  }
}

/// 最近一次总结的结果，显示在 AI 设置里。
class AiReflectionStatus {
  const AiReflectionStatus({
    required this.at,
    required this.changes,
    required this.added,
    required this.removed,
    required this.summary,
  });

  final DateTime at;
  final int changes;
  final int added;
  final int removed;
  final String summary;

  static AiReflectionStatus? load(SharedPreferences prefs) {
    try {
      final m = jsonDecode(prefs.getString(AiReflectionController.statusKey) ?? '') as Map;
      return AiReflectionStatus(
        at: DateTime.parse(m['at'] as String),
        changes: m['changes'] as int,
        added: m['added'] as int,
        removed: m['removed'] as int,
        summary: m['summary'] as String,
      );
    } catch (_) {
      return null;
    }
  }

  String toJsonString() => jsonEncode({
        'at': at.toIso8601String(),
        'changes': changes,
        'added': added,
        'removed': removed,
        'summary': summary,
      });
}

/// 每日总结：每天第一次用 App 时，把之前 AI 账单被改过的地方交给 AI 归纳成经验。
/// 状态为 true 表示正在总结。
class AiReflectionController extends Notifier<bool> {
  static const enabledKey = 'ai_reflect_enabled_v1';
  static const statusKey = 'ai_reflect_status_v1';
  static const _lastDayKey = 'ai_reflect_last_day_v1';

  /// 自动总结的经验最多留这么多条，超出时忘掉最久没更新的。
  static const maxLearned = 40;
  static const _retryAfter = Duration(hours: 1);

  DateTime? _lastAttempt;

  @override
  bool build() => false;

  SharedPreferences get _prefs => ref.read(sharedPreferencesProvider);

  /// 开关跟着账本里的「我」走；这本账里没设过时，沿用这部手机以前的设置。
  Future<bool> enabled() async {
    final (repo, ledgerId, owner) = await _mine();
    return await repo.reflectOn(ledgerId: ledgerId, owner: owner) ??
        _prefs.getBool(enabledKey) ??
        true;
  }

  Future<void> setEnabled(bool value) async {
    final (repo, ledgerId, owner) = await _mine();
    await repo.setReflectOn(ledgerId: ledgerId, owner: owner, on: value);
  }

  Future<(AiPreferencesRepository, int, String)> _mine() async {
    await ref.read(syncServiceProvider).init();
    final ledger = await ref.read(ledgerRepositoryProvider).getDefaultLedger();
    return (
      AiPreferencesRepository(ref.read(appDatabaseProvider)),
      ledger.id,
      ref.read(ledgerIdentityProvider).ownerKey,
    );
  }

  /// 打开 / 回到 App 时调用；今天做过、开关关着、刚失败过都直接跳过，出错不打扰用户。
  Future<void> runDaily() async {
    if (state) return;
    final now = DateTime.now();
    final today = '${now.year}-${now.month}-${now.day}';
    if (_prefs.getString(_lastDayKey) == today) return;
    if (_lastAttempt != null && now.difference(_lastAttempt!) < _retryAfter) return;
    _lastAttempt = now;
    try {
      if (!await enabled()) return;
      // 自动总结不花用户的免费试用次数。
      if (!AiChannelSettings.load(_prefs).isCustom && ref.read(aiServerProvider).onTrial) return;
      // 今天的账可能还在改，只看昨天及以前的。
      await _run(before: DateTime(now.year, now.month, now.day));
      await _prefs.setString(_lastDayKey, today);
    } catch (_) {
      // 没网、没登录或服务器还没更新：下次再试。
    }
  }

  /// 用户在设置里点「现在总结」；没有可学的改动时返回 null。
  Future<AiReflectionStatus?> runNow() =>
      _run(before: DateTime.now().add(const Duration(minutes: 1)));

  /// 记一笔页面在没有账户时会自动选的那个（和页面里的规则一致）。
  Future<String> _defaultAccountName(AppDatabase db) async {
    final active = await (db.select(db.accounts)
          ..where((a) => a.deletedAt.isNull() & a.archived.equals(false))
          ..orderBy([(a) => OrderingTerm.asc(a.sort), (a) => OrderingTerm.asc(a.id)]))
        .get();
    final id = _prefs.getInt(AgentActionExecutor.defaultAccountKey);
    return (active.where((a) => a.id == id).firstOrNull ?? active.firstOrNull)?.name ?? '';
  }

  Future<AiReflectionStatus?> _run({required DateTime before}) async {
    if (state) return null;
    state = true;
    try {
      final db = ref.read(appDatabaseProvider);
      final drafts = AiBillDraftRepository(db);
      final changes = await drafts.changes(
        before: before,
        defaultAccount: await _defaultAccountName(db),
      );
      if (changes.isEmpty) return null;
      await ref.read(syncServiceProvider).init();
      final identity = ref.read(ledgerIdentityProvider);
      final owner = identity.ownerKey;
      final ledger = await ref.read(ledgerRepositoryProvider).getDefaultLedger();
      final repo = AiPreferencesRepository(db);
      final profile = await repo.readProfile(ledgerId: ledger.id, owner: owner);
      if (!profile.memoryOn) return null;

      final context = await buildAiImportContext(
        db,
        myMemberUuid: identity.memberUuid,
        ownerUsername: owner,
        forAssistant: true,
      );
      final channel = AiChannelSettings.load(_prefs);
      final server = channel.isCustom ? null : await ref.read(aiServerProvider).open();
      final result = await ref.read(aiReflectServiceProvider).reflect(
            context: context,
            changes: [for (final c in changes) c.toJson()],
            forgotten: await repo.forgottenLearnedTexts(ledgerId: ledger.id, owner: owner),
            channel: channel,
            baseUrl: server?.baseUrl ?? '',
            token: server?.token ?? '',
          );
      final (added, removed) = await applyReflection(
        repo,
        ledgerId: ledger.id,
        owner: owner,
        result: result,
      );
      await drafts.markReviewed(changes);
      final status = AiReflectionStatus(
        at: DateTime.now(),
        changes: changes.length,
        added: added,
        removed: removed,
        summary: result.summary,
      );
      await _prefs.setString(statusKey, status.toJsonString());
      return status;
    } finally {
      state = false;
    }
  }
}

/// 把总结结果写进规则表：只动自动总结的那部分，用户自己教的永远优先、不会被改。
Future<(int added, int removed)> applyReflection(
  AiPreferencesRepository repo, {
  required int ledgerId,
  required String owner,
  required AiReflection result,
}) async {
  var removed = 0;
  final existing = await repo.listRules(ledgerId: ledgerId, owner: owner);
  for (final id in result.removeIds) {
    final rule = existing.where((r) => r.learned && r.shortId == id).firstOrNull;
    if (rule == null) continue;
    await repo.deleteRule(rule, byUser: false);
    existing.remove(rule);
    removed++;
  }
  String keyOf(AiRuleData r) => ([for (final k in r.keywords) k.trim().toLowerCase()]..sort()).join('|');
  var added = 0;
  for (final rule in result.rules) {
    if (existing.any((r) => r.text.trim() == rule.text.trim())) continue;
    final key = keyOf(rule);
    final same = key.isEmpty ? null : existing.where((r) => keyOf(r) == key).firstOrNull;
    if (same != null && !same.learned) continue; // 用户已经教过这家店，以用户的为准。
    final saved = await repo.saveRule(
      ledgerId: ledgerId,
      owner: owner,
      data: rule.copyWith(
        uuid: same?.uuid ?? '',
        source: AiRuleData.sourceLearned,
        scopeType: 'personal',
        priority: 50,
      ),
    );
    existing
      ..remove(same)
      ..add(saved);
    added++;
  }
  final learned = [
    for (final r in await repo.listRules(ledgerId: ledgerId, owner: owner))
      if (r.learned) r,
  ]..sort((a, b) => b.updatedAt!.compareTo(a.updatedAt!));
  for (final r in learned.skip(AiReflectionController.maxLearned)) {
    await repo.deleteRule(r, byUser: false);
    removed++;
  }
  return (added, removed);
}

/// AI 给出的总结。
class AiReflection {
  const AiReflection({this.summary = '', this.rules = const [], this.removeIds = const []});

  final String summary;
  final List<AiRuleData> rules;
  final List<String> removeIds;
}

/// 请求总结；测试注入假实现。
class AiReflectService {
  const AiReflectService();

  Future<AiReflection> reflect({
    required Map<String, dynamic> context,
    required List<Map<String, dynamic>> changes,
    required List<String> forgotten,
    required AiChannelSettings channel,
    required String baseUrl,
    required String token,
  }) async {
    final model = openAiModel(channel, baseUrl: baseUrl, token: token);
    final Map<String, dynamic> map;
    try {
      map = await reflectOnChanges(
        model,
        context: context,
        changes: changes,
        forgotten: forgotten,
      );
    } finally {
      model.close();
    }
    return AiReflection(
      summary: (map['summary'] ?? '').toString().trim(),
      rules: [
        for (final r in sanitizeAiRules(map['rules'], context, max: 5))
          // 没有关键词就不能带固定的分类/账户/标签，否则会影响所有账单。
          if (r.keywords.isNotEmpty)
            r
          else if (r.titleMode.isNotEmpty || r.noteStyle.isNotEmpty)
            AiRuleData(text: r.text, kind: r.kind, titleMode: r.titleMode, noteStyle: r.noteStyle),
      ],
      removeIds: [
        for (final id in (map['remove'] is List ? map['remove'] as List : const [])) '$id'.trim(),
      ],
    );
  }
}

final aiReflectServiceProvider = Provider<AiReflectService>((ref) => const AiReflectService());

final aiReflectionProvider =
    NotifierProvider<AiReflectionController, bool>(AiReflectionController.new);
