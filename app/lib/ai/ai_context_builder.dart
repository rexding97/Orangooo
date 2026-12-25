import 'package:drift/drift.dart';

import '../data/database/app_database.dart';
import '../data/database/tables.dart';
import 'ai_preferences.dart';
import 'ai_relevance.dart';
import 'ai_time.dart';
import 'brain/privacy_mask.dart';

/// 每次最多带几条以前的相似账单。
const _maxHints = 8;

/// 从本地数据组装发给 AI 的 `context`。
///
/// 包含：今天日期、时区、当前成员与成员列表、支出/收入两级分类、两级标签、
/// 未停用的账户（含类型和备注）、用户的要求和规则，以及和 [relevantTo]
/// （截图 OCR 文字 / 用户的话）相似的几条历史账单 hints。
/// 「AI 记忆」关掉、或 [relevantTo] 为空时不带任何历史账单。
///
/// 这里都是原文，由 `ai_brain.dart` 发送前统一遮挡；账本里的遮挡词只给遮挡用，不会写进提示词。
Future<Map<String, dynamic>> buildAiImportContext(
  AppDatabase db, {
  DateTime? now,
  String? myMemberUuid,
  String? ownerUsername,
  String? relevantTo,
  bool forAssistant = false,
}) async {
  final ts = now ?? DateTime.now();
  String two(int n) => n.toString().padLeft(2, '0');
  final today =
      '${ts.year.toString().padLeft(4, '0')}-${two(ts.month)}-${two(ts.day)}';

  final members = await (db.select(db.members)
        ..where((m) => m.deletedAt.isNull())
        ..orderBy([
          (m) => OrderingTerm.asc(m.sortOrder),
          (m) => OrderingTerm.asc(m.id),
        ]))
      .get();
  Member? me;
  if (myMemberUuid != null && myMemberUuid.isNotEmpty) {
    for (final m in members) {
      if (m.uuid == myMemberUuid) {
        me = m;
        break;
      }
    }
  }
  if (me == null) {
    for (final m in members) {
      if (m.isDefault) {
        me = m;
        break;
      }
    }
  }
  if (me == null && members.isNotEmpty) me = members.first;

  final categories = await (db.select(db.categories)
        ..where((c) => c.deletedAt.isNull() & c.hidden.equals(false))
        ..orderBy([
          (c) => OrderingTerm.asc(c.sort),
          (c) => OrderingTerm.asc(c.id),
        ]))
      .get();
  List<Map<String, dynamic>> categoryTree(CategoryKind kind) {
    final ofKind = categories.where((c) => c.kind == kind).toList();
    return [
      for (final top in ofKind.where((c) => c.parentId == null))
        {
          'name': top.name,
          'children': [
            for (final child in ofKind.where((c) => c.parentId == top.id))
              child.name,
          ],
        },
    ];
  }

  final tags = await (db.select(db.tags)
        ..where((t) => t.deletedAt.isNull())
        ..orderBy([
          (t) => OrderingTerm.asc(t.sort),
          (t) => OrderingTerm.asc(t.id),
        ]))
      .get();
  final tagIds = {for (final t in tags) t.id};
  final tops = tags
      .where((t) => t.parentId == null || !tagIds.contains(t.parentId))
      .toList();
  final tagTree = [
    for (final top in tops)
      {
        'name': top.name,
        'children': [
          for (final child in tags.where((t) => t.parentId == top.id))
            child.name,
        ],
      },
  ];

  final accounts = await (db.select(db.accounts)
        ..where((a) => a.deletedAt.isNull() & a.archived.equals(false))
        ..orderBy([
          (a) => OrderingTerm.asc(a.sort),
          (a) => OrderingTerm.asc(a.id),
        ]))
      .get();
  final accountsJson = [
    for (final a in accounts)
      {
        'name': a.name,
        'kind': a.kind.name,
        if (a.note.trim().isNotEmpty) 'note': a.note.trim()},
  ];

  final ledgerRows = await (db.select(db.ledgers)
        ..where((l) => l.deletedAt.isNull())
        ..orderBy([(l) => OrderingTerm.asc(l.id)])
        ..limit(1))
      .get();
  final owner = (ownerUsername ?? '').trim();
  final prefs = AiPreferencesRepository(db);
  final privateWords = ledgerRows.isEmpty
      ? const <String>[]
      : await prefs.privateWords(ledgerRows.first.id);
  final memoryOn = ledgerRows.isEmpty ||
      (await prefs.readProfile(ledgerId: ledgerRows.first.id, owner: owner)).memoryOn;

  // 历史账单 hints：先找同一家店的，再找标题对得上的，都按时间从近到远。
  final hintBills = <Bill>[];
  if (memoryOn && (relevantTo ?? '').trim().isNotEmpty) {
    final match = AiRelevance(relevantTo!);
    final recentBills = await (db.select(db.bills)
          ..where((b) => b.deletedAt.isNull())
          ..orderBy([
            (b) => OrderingTerm.desc(b.occurredAt),
            (b) => OrderingTerm.desc(b.id),
          ])
          ..limit(1000))
        .get();
    final sameTitle = <Bill>[];
    for (final bill in recentBills) {
      if (match.merchant(bill.merchant)) {
        hintBills.add(bill);
        if (hintBills.length >= _maxHints) break;
      } else if (match.phrase(bill.title)) {
        sameTitle.add(bill);
      }
    }
    hintBills.addAll(sameTitle.take(_maxHints - hintBills.length));
  }

  final byId = {for (final c in categories) c.id: c};
  String? categoryPath(int? id) {
    if (id == null) return null;
    final cat = byId[id];
    if (cat == null) return null;
    if (cat.parentId == null) return cat.name;
    final parent = byId[cat.parentId];
    return parent == null ? cat.name : '${parent.name}/${cat.name}';
  }

  final tagNamesByBill = <int, List<String>>{};
  if (hintBills.isNotEmpty) {
    final ids = hintBills.map((b) => b.id).toList();
    final rows = await (db.select(db.billTags).join([
      innerJoin(db.tags, db.tags.id.equalsExp(db.billTags.tagId)),
    ])
          ..where(
            db.billTags.billId.isIn(ids) &
                db.billTags.deletedAt.isNull() &
                db.tags.deletedAt.isNull(),
          )
          ..orderBy([
            OrderingTerm.asc(db.tags.sort),
            OrderingTerm.asc(db.tags.id),
          ]))
        .get();
    for (final row in rows) {
      final link = row.readTable(db.billTags);
      final tag = row.readTable(db.tags);
      tagNamesByBill.putIfAbsent(link.billId, () => []).add(tag.name);
    }
  }
  final allAccounts =
      await (db.select(db.accounts)..where((a) => a.deletedAt.isNull())).get();
  final allAccountNameById = {for (final a in allAccounts) a.id: a.name};

  final hints = [
    for (final bill in hintBills)
      {
        'title': bill.title.trim(),
        'note': _clip(
          [
            if (bill.merchant.trim().isNotEmpty) bill.merchant.trim(),
            if (bill.note.trim().isNotEmpty) bill.note.trim(),
          ].join(' '),
          200,
        ),
        'category': categoryPath(bill.categoryId),
        'tags': tagNamesByBill[bill.id] ?? const <String>[],
        'account': bill.account.trim().isNotEmpty
            ? bill.account.trim()
            : (bill.accountId == null ? null : allAccountNameById[bill.accountId]),
      },
  ];

  final aiMap = <String, dynamic>{
    'today': today,
    'timezone': aiTimezoneName(ts.timeZoneOffset),
    'me': me?.name ?? '',
    'members': [for (final m in members) m.name],
    'expense_categories': categoryTree(CategoryKind.expense),
    'income_categories': categoryTree(CategoryKind.income),
    'tags': tagTree,
    'accounts': accountsJson,
    'hints': hints,
    if (privateWords.isNotEmpty) PrivacyMask.privateWordsKey: privateWords,
  };
  if (ledgerRows.isNotEmpty) {
    final ai = await prefs.buildAiContext(
      ledgerId: ledgerRows.first.id,
      owner: owner,
      relevantTo: relevantTo,
      forAssistant: forAssistant,
    );
    if (ai != null) aiMap['ai'] = ai;
  }
  return aiMap;
}

String _clip(String s, int max) => s.length <= max ? s : '${s.substring(0, max)}…';
