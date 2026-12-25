import '../data/database/app_database.dart';
import 'ai_import_job.dart';
import 'ai_import_models.dart';
import 'ai_reflection.dart';

/// 把服务端返回的草稿解析成本地可编辑草稿：分类/标签/账户/成员按名称找到本地 id，
/// 成员没识别出时用当前成员；图片下标去重并剔除越界的；退款的 refund_of 只能指向同批非退款草稿。
/// 只按 AI 的结果填，用户教的规则由 AI 自己判断要不要照做，这里不再改。
/// 图记（识图）和 AI 助手（说话记账）共用；[foldRefunds] 为 false 时草稿一条不少，和传入的一一对应。
Future<List<AiDraftState>> resolveAiDrafts(
  AppDatabase db,
  List<AiRecognizeDraft> modelDrafts, {
  String? myMemberUuid,
  int imageCount = 0,
  bool foldRefunds = true,
}) async {
  final rawDrafts = foldRefunds ? foldSameOrderRefunds(modelDrafts) : modelDrafts;
  final categories = await (db.select(
    db.categories,
  )..where((c) => c.deletedAt.isNull())).get();
  final tags = await (db.select(
    db.tags,
  )..where((t) => t.deletedAt.isNull())).get();
  final accounts = await (db.select(
    db.accounts,
  )..where((a) => a.deletedAt.isNull())).get();
  final members = await (db.select(
    db.members,
  )..where((m) => m.deletedAt.isNull())).get();

  final catById = {for (final c in categories) c.id: c};
  String catPath(Category c) {
    if (c.parentId == null) return c.name;
    final parent = catById[c.parentId];
    return parent == null ? c.name : '${parent.name}/${c.name}';
  }

  int? resolveCategory(String? raw) {
    final value = (raw ?? '').trim().replaceAll('／', '/');
    if (value.isEmpty) return null;
    final parts = value
        .split('/')
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toList();
    if (parts.isEmpty) return null;
    if (parts.length >= 2) {
      for (final top in categories) {
        if (top.parentId == null && top.name == parts.first) {
          for (final child in categories) {
            if (child.parentId == top.id && child.name == parts[1]) {
              return child.id;
            }
          }
        }
      }
    }
    for (final c in categories) {
      if (c.parentId == null && c.name == parts.last) return c.id;
    }
    for (final c in categories) {
      if (c.name == parts.last) return c.id;
    }
    return null;
  }

  List<int> resolveTagIds(List<String> names, List<String> outNames) {
    final ids = <int>[];
    final seen = <int>{};
    for (final raw in names) {
      final name = raw.trim();
      if (name.isEmpty) continue;
      Tag? found;
      for (final t in tags) {
        if (t.name == name) {
          found = t;
          break;
        }
      }
      if (found == null || !seen.add(found.id)) continue;
      ids.add(found.id);
      outNames.add(found.name);
    }
    return ids;
  }

  Account? resolveAccount(String? raw) {
    final name = (raw ?? '').trim();
    if (name.isEmpty) return null;
    Account? archived;
    for (final a in accounts) {
      if (a.name != name) continue;
      if (!a.archived) return a;
      archived ??= a;
    }
    return archived;
  }

  Member? defaultMember;
  if (myMemberUuid != null && myMemberUuid.isNotEmpty) {
    for (final m in members) {
      if (m.uuid == myMemberUuid) {
        defaultMember = m;
        break;
      }
    }
  }
  if (defaultMember == null) {
    for (final m in members) {
      if (m.isDefault) {
        defaultMember = m;
        break;
      }
    }
  }
  if (defaultMember == null && members.isNotEmpty) {
    defaultMember = members.first;
  }

  Member? resolveMember(String? raw) {
    final name = (raw ?? '').trim();
    if (name.isNotEmpty) {
      for (final m in members) {
        if (m.name == name) return m;
      }
    }
    return defaultMember;
  }

  final total = imageCount;
  final used = <int>{};
  final drafts = <AiDraftState>[];
  for (final rd in rawDrafts) {
    final idxs = <int>[];
    for (final idx in rd.imageIndexes) {
      if (idx >= 0 && idx < total && used.add(idx)) idxs.add(idx);
    }
    final catId = resolveCategory(rd.category);
    final cat = catId == null ? null : catById[catId];
    final tagNames = <String>[];
    final tagIds = resolveTagIds(rd.tags, tagNames);
    final acc = resolveAccount(rd.account);
    final mem = resolveMember(rd.member);
    final state = AiDraftState(
        type: rd.type,
        amountCents: rd.amountCents,
        originalAmountCents: rd.originalAmountCents,
        discountCents: rd.discountCents,
        refundedCents: rd.refundedCents,
        refundedAt: rd.refundedAt,
        occurredAt: rd.occurredAt,
        merchant: rd.merchant.trim(),
        note: rd.note.trim(),
        title: rd.title.trim(),
        categoryId: catId,
        categoryPath: cat == null ? null : catPath(cat),
        tagIds: tagIds,
        tagNames: tagNames,
        accountId: acc?.id,
        accountName: acc?.name,
        memberId: mem?.id,
        memberName: mem?.name,
        imageIndexes: idxs,
        refundOf: rd.refundOf,
        reason: rd.reason.trim(),
      amountCheck: rd.amountCheck,
      original: {},
      );
    state.original.addAll(aiBillFacts(
      isIncome: state.type == 'income',
      category: state.categoryPath ?? '',
      account: state.accountName ?? '',
      tags: state.tagNames,
      title: state.title,
      merchant: state.merchant,
      note: state.note,
    ));
    drafts.add(state);
  }
  for (var i = 0; i < drafts.length; i++) {
    final d = drafts[i];
    if (d.type != 'refund') {
      d.refundOf = null;
      continue;
    }
    final ref = d.refundOf;
    if (ref == null ||
        ref < 0 ||
        ref >= drafts.length ||
        ref == i ||
        drafts[ref].type == 'refund' ||
        drafts[ref].amountCents <= 0) {
      d.refundOf = null;
    }
  }
  return drafts;
}
