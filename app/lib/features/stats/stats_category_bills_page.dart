import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/router/app_router.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_tints.dart';
import '../../core/utils/format.dart';
import '../../core/widgets/candy_widgets.dart';
import '../../core/widgets/load_failure.dart';
import '../../data/database/app_database.dart';
import '../../data/ledgers/ledger_providers.dart';
import '../../data/providers.dart';
import '../../data/repositories/models.dart';
import '../home/widgets/bill_card.dart';
import '../image_viewer/fullscreen_image_viewer.dart';
import '../../sync/member_label.dart';
import 'stats_models.dart';
import 'stats_providers.dart';
import 'stats_widgets.dart';

/// 统计页分类下钻：本周期（含当前筛选）某个分类下的账单，按时间倒序。
class StatsCategoryBillsPage extends ConsumerWidget {
  const StatsCategoryBillsPage({
    super.key,
    required this.query,
    required this.kind,
    required this.topCategoryId,
    this.subCategoryId,
    required this.title,
  });

  final StatsQuery query;
  final StatsKind kind;

  /// 0 表示未分类。
  final int topCategoryId;

  /// 只看某个二级分类；等于 [topCategoryId] 时表示直接记在一级分类上的账单。
  final int? subCategoryId;
  final String title;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.colors;
    final billsAsync = ref.watch(statsPeriodBillsProvider(query));
    final categoriesAsync = ref.watch(categoriesProvider);
    final categories = categoriesAsync.value ?? const <Category>[];
    final failed = billsAsync.hasError || categoriesAsync.hasError;
    final ready = !failed && billsAsync.hasValue && categoriesAsync.hasValue;
    final byId = {for (final cat in categories) cat.id: cat};
    final items =
        (billsAsync.value ?? const <BillListItem>[])
            .where(
              (it) => billMatchesCategory(
                it,
                kind: kind,
                topCategoryId: topCategoryId,
                subCategoryId: subCategoryId,
                categoryById: byId,
              ),
            )
            .toList()
          ..sort((a, b) => b.bill.occurredAt.compareTo(a.bill.occurredAt));
    final total = items.fold<int>(0, (s, it) => s + it.netAmountCents);
    final kindLabel = kind == StatsKind.expense ? '支出' : '收入';
    final filterText = _filterText(ref);

    return Scaffold(
      backgroundColor: c.bg,
      body: SafeArea(
        bottom: false,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14),
              child: SizedBox(
                height: 46,
                child: Row(
                  children: [
                    CandyIconButton(
                      key: const ValueKey('stats-drill-back'),
                      icon: Icons.chevron_left_rounded,
                      tooltip: '返回',
                      onTap: () => Navigator.of(context).maybePop(),
                    ),
                    Expanded(
                      child: Center(
                        child: Text(
                          title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 17,
                            fontWeight: FontWeight.w800,
                            color: c.text,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 36),
                  ],
                ),
              ),
            ),
            if (ready) Padding(
              padding: const EdgeInsets.fromLTRB(16, 2, 16, 10),
              child: StatsCard(
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 12,
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            [
                              query.period.label(),
                              kindLabel,
                              if (filterText.isNotEmpty) filterText,
                            ].join(' · '),
                            key: const ValueKey('stats-drill-subtitle'),
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 10.5,
                              fontWeight: FontWeight.w700,
                              color: c.text2,
                            ),
                          ),
                          const SizedBox(height: 3),
                          Text(
                            statsMoney(total),
                            key: const ValueKey('stats-drill-total'),
                            style: TextStyle(
                              fontSize: 20,
                              fontWeight: FontWeight.w900,
                              color: kind == StatsKind.expense
                                  ? c.dangerInk
                                  : c.successInk,
                            ),
                          ),
                        ],
                      ),
                    ),
                    CandyTag(
                      '共 ${items.length} 笔',
                      background: c.pTint,
                      foreground: c.pInk,
                    ),
                  ],
                ),
              ),
            ),
            Expanded(
              child: failed
                  ? LoadFailure(
                      message: '账单或分类加载失败',
                      onRetry: () {
                        if (billsAsync.hasError) retryStatsPeriod(ref, query, query.period);
                        if (categoriesAsync.hasError) ref.invalidate(categoriesProvider);
                      },
                    )
                  : !ready
                  ? const Center(child: CircularProgressIndicator())
                  : items.isEmpty
                  ? Center(
                      child: Text(
                        '这里还没有账单',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: c.text2,
                        ),
                      ),
                    )
                  : ListView.builder(
                      padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
                      itemCount: items.length,
                      itemBuilder: (context, index) {
                        final item = items[index];
                        final day = item.bill.occurredAt;
                        final prev = index == 0
                            ? null
                            : items[index - 1].bill.occurredAt;
                        // 账单卡片本身不显示日期，按天加一个小标题。
                        final newDay =
                            prev == null ||
                            prev.year != day.year ||
                            prev.month != day.month ||
                            prev.day != day.day;
                        final card = BillCard(
                          key: ValueKey('stats-drill-bill-${item.bill.id}'),
                          item: item,
                          categoryPath: _categoryPath(item, byId),
                          onTap: () => context.push(
                            AppRoutes.billDetailPath(item.bill.id),
                          ),
                          onThumbTap: (i) => openImageViewer(
                            context,
                            attachments: item.attachments,
                            mediaStore: ref.read(mediaStoreProvider),
                            initialIndex: i,
                          ),
                        );
                        if (!newDay) return card;
                        return Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Padding(
                              padding: EdgeInsets.fromLTRB(
                                4,
                                index == 0 ? 0 : 6,
                                4,
                                6,
                              ),
                              child: Text(
                                dayLabel(day),
                                style: TextStyle(
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w800,
                                  color: c.text2,
                                ),
                              ),
                            ),
                            card,
                          ],
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
    );
  }

  /// 统计页带过来的筛选条件（成员/标签/账户），显示在合计卡片里，免得以为是全部账单。
  String _filterText(WidgetRef ref) {
    final parts = <String>[];
    if (query.memberId != null) {
      final members = ref.watch(membersProvider).value ?? const <Member>[];
      final myUuid = ref.watch(ledgerIdentityProvider).memberUuid;
      for (final m in members) {
        if (m.id == query.memberId) {
          parts.add('只看${memberDisplayName(m, myUuid)}');
        }
      }
    }
    if (query.tagId != null) {
      final tags = ref.watch(tagsProvider).value ?? const <Tag>[];
      for (final t in tags) {
        if (t.id == query.tagId) parts.add('#${t.name}');
      }
    }
    if (query.accountId != null) {
      final accounts = ref.watch(accountsProvider).value ?? const <Account>[];
      for (final a in accounts) {
        if (a.id == query.accountId) parts.add(a.name);
      }
    }
    return parts.join(' · ');
  }

  String _categoryPath(BillListItem item, Map<int, Category> byId) {
    final cat = item.category;
    if (cat == null) return '未分类';
    final parent = cat.parentId == null ? null : byId[cat.parentId];
    return parent == null ? cat.name : '${parent.name} / ${cat.name}';
  }
}
