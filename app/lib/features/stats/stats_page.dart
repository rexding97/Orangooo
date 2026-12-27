import 'dart:math' as math;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/icons/category_icon.dart';
import '../../core/router/app_router.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_tints.dart';
import '../../core/utils/account_kind_ui.dart';
import '../../core/utils/tag_style.dart';
import '../../core/widgets/candy_widgets.dart';
import '../../data/database/app_database.dart';
import '../../data/ledgers/ledger_providers.dart';
import '../../data/providers.dart';
import '../../sync/member_label.dart';
import '../ledgers/ledger_writable.dart';
import 'stats_category_bills_page.dart';
import 'stats_charts.dart';
import 'stats_models.dart';
import 'stats_providers.dart';
import 'stats_widgets.dart';

/// 统计页：月/年切换 + 成员/标签/账户筛选 + 收支总览（含与上期对比）
/// + 分类占比（环形图 + 排行，可展开二级、可下钻账单）+ 趋势柱状图 + 成员对比。
/// 所有金额都是净额（原金额 − 退款 − 已报销），与主页口径一致。
class StatsPage extends ConsumerStatefulWidget {
  const StatsPage({super.key, this.filter = const {}});

  /// 打开时就带好的条件：month=2026-11 或 year=2026，kind=income，member / tag / account 是编号。
  final Map<String, String> filter;

  @override
  ConsumerState<StatsPage> createState() => _StatsPageState();
}

class _StatsPageState extends ConsumerState<StatsPage> {
  late StatsPeriod _period = _initialPeriod();
  late StatsKind _kind = widget.filter['kind'] == 'income' ? StatsKind.income : StatsKind.expense;
  late int? _memberId = _filterId('member');
  late int? _tagId = _filterId('tag');
  late int? _accountId = _filterId('account');
  final Set<int> _expanded = <int>{};
  int? _selectedBar;
  bool _summaryExpanded = false;

  /// 切换周期/筛选时新数据到达前继续显示上一份，避免整页闪空。
  StatsSnapshot? _lastSnapshot;

  int? _filterId(String key) => int.tryParse(widget.filter[key] ?? '');

  /// 只看到今天为止：以后的月份没有账。
  StatsPeriod _initialPeriod() {
    final month = DateTime.tryParse('${widget.filter['month']}-01');
    final year = int.tryParse(widget.filter['year'] ?? '');
    final mode = month == null && year != null ? StatsMode.year : StatsMode.month;
    final current = StatsPeriod.current(mode);
    final wanted = month != null
        ? StatsPeriod(mode, month)
        : (year != null ? StatsPeriod(mode, DateTime(year)) : current);
    return wanted.start.isAfter(current.start) ? current : wanted;
  }

  StatsQuery get _query => (
    period: _period,
    memberId: _memberId,
    tagId: _tagId,
    accountId: _accountId,
  );

  void _update(VoidCallback change) {
    setState(() {
      change();
      _expanded.clear();
      _selectedBar = null;
    });
  }

  void _setPeriod(StatsPeriod p) {
    final current = StatsPeriod.current(p.mode);
    final clamped = p.start.isAfter(current.start) ? current : p;
    _update(() => _period = clamped);
  }

  void _back() {
    if (context.canPop()) {
      context.pop();
    } else {
      context.go(AppRoutes.home);
    }
  }

  String _prevName() => _period.mode == StatsMode.month ? '上月' : '去年';

  bool get _hasFilter =>
      _memberId != null || _tagId != null || _accountId != null;

  void _clearFilters() => _update(() {
    _memberId = null;
    _tagId = null;
    _accountId = null;
  });

  // ---------------------------------------------------------------- 选择器

  Future<void> _pickPeriod() async {
    final c = context.colors;
    final now = DateTime.now();
    final current = StatsPeriod.current(_period.mode, now);
    // 列到最早那笔账单为止，至少一年。
    final first = await ref.read(billRepositoryProvider).getFirstBillDate();
    if (!mounted) return;
    final years = first == null ? 0 : now.year - first.year;
    final count = _period.mode == StatsMode.month
        ? math.max(12, first == null ? 0 : years * 12 + now.month - first.month + 1)
        : math.max(1, years + 1);
    final options = [for (var i = 0; i < count; i++) current.shift(-i)];
    final picked = await showModalBottomSheet<StatsPeriod>(
      context: context,
      backgroundColor: c.surface,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: SizedBox(
          height: 420,
          child: ListView(
            children: [
              for (final p in options)
                ListTile(
                  key: ValueKey(
                    p.mode == StatsMode.month
                        ? 'stats-period-option-${p.anchor.year}-${p.anchor.month}'
                        : 'stats-period-option-${p.anchor.year}',
                  ),
                  title: Text(
                    p.mode == StatsMode.month
                        ? '${p.anchor.year}年${p.anchor.month}月${p == current ? '（本月）' : ''}'
                        : '${p.anchor.year}年${p == current ? '（今年）' : ''}',
                    style: TextStyle(
                      fontWeight: FontWeight.w700,
                      color: p == _period ? c.pInk : c.text,
                    ),
                  ),
                  onTap: () => Navigator.of(ctx).pop(p),
                ),
            ],
          ),
        ),
      ),
    );
    if (picked != null && mounted) _setPeriod(picked);
  }

  Future<void> _pickTag(List<Tag> tags) async {
    final idSet = {for (final t in tags) t.id};
    final tops = tags
        .where((t) => t.parentId == null || !idSet.contains(t.parentId))
        .toList();
    // 返回 -1 表示「不限」。
    final picked = await showCandySheet<int>(
      context,
      builder: (ctx) => ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.of(ctx).size.height * 0.6,
        ),
        child: ListView(
          shrinkWrap: true,
          children: [
            _sheetTitle(ctx, '按标签筛选'),
            StatsOptionTile(
              key: const ValueKey('stats-tag-option-all'),
              label: '不限标签',
              selected: _tagId == null,
              onTap: () => Navigator.of(ctx).pop(-1),
            ),
            for (final top in tops) ...[
              StatsOptionTile(
                key: ValueKey('stats-tag-option-${top.id}'),
                label: tagLabel(top.name, emoji: top.emoji),
                subtitle: tags.any((t) => t.parentId == top.id)
                    ? '包含下面的二级标签'
                    : null,
                selected: _tagId == top.id,
                onTap: () => Navigator.of(ctx).pop(top.id),
              ),
              for (final child in tags.where((t) => t.parentId == top.id))
                StatsOptionTile(
                  key: ValueKey('stats-tag-option-${child.id}'),
                  label: tagLabel(child.name, parentName: top.name, emoji: child.emoji),
                  indent: 22,
                  selected: _tagId == child.id,
                  onTap: () => Navigator.of(ctx).pop(child.id),
                ),
            ],
            if (tops.isEmpty)
              Padding(
                padding: const EdgeInsets.all(16),
                child: Text(
                  '还没有标签，可以在「我的 → 标签管理」里添加',
                  style: TextStyle(fontSize: 12, color: ctx.colors.text2),
                ),
              ),
          ],
        ),
      ),
    );
    if (picked == null || !mounted) return;
    _update(() => _tagId = picked == -1 ? null : picked);
  }

  Future<void> _pickAccount(List<Account> accounts) async {
    final picked = await showCandySheet<int>(
      context,
      builder: (ctx) => ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.of(ctx).size.height * 0.6,
        ),
        child: ListView(
          shrinkWrap: true,
          children: [
            _sheetTitle(ctx, '按账户筛选'),
            StatsOptionTile(
              key: const ValueKey('stats-account-option-all'),
              label: '不限账户',
              selected: _accountId == null,
              onTap: () => Navigator.of(ctx).pop(-1),
            ),
            for (final a in accounts)
              StatsOptionTile(
                key: ValueKey('stats-account-option-${a.id}'),
                label: a.name,
                subtitle: a.note,
                leading: AccountKindIcon(a.kind, size: 25, colorSlot: a.colorSlot),
                selected: _accountId == a.id,
                onTap: () => Navigator.of(ctx).pop(a.id),
              ),
          ],
        ),
      ),
    );
    if (picked == null || !mounted) return;
    _update(() => _accountId = picked == -1 ? null : picked);
  }

  Widget _sheetTitle(BuildContext ctx, String text) => Padding(
    padding: const EdgeInsets.fromLTRB(10, 2, 10, 6),
    child: Text(
      text,
      style: TextStyle(
        fontSize: 15,
        fontWeight: FontWeight.w800,
        color: ctx.colors.text,
      ),
    ),
  );

  void _openCategory(CategoryShare share, {SubCategoryShare? sub}) {
    final kindName = _kind == StatsKind.expense ? '支出' : '收入';
    String title;
    int? subId;
    if (sub == null) {
      title = share.name;
    } else if (sub.category == null) {
      title = '${share.name}（直接记）';
      subId = share.id;
    } else {
      title = '${share.name} / ${sub.category!.name}';
      subId = sub.category!.id;
    }
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => StatsCategoryBillsPage(
          query: _query,
          kind: _kind,
          topCategoryId: share.id,
          subCategoryId: subId,
          title: '$title · $kindName',
        ),
      ),
    );
  }

  // ---------------------------------------------------------------- build

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final snapAsync = ref.watch(statsSnapshotProvider(_query));
    final snap = snapAsync.value;
    if (snap != null) _lastSnapshot = snap;
    final shown = snap ?? _lastSnapshot;
    final members = ref.watch(membersProvider).value ?? const <Member>[];
    final myUuid = ref.watch(ledgerIdentityProvider).memberUuid;

    return Scaffold(
      backgroundColor: c.bg,
      body: SafeArea(
        bottom: false,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _header(c),
            _periodBar(c),
            const SizedBox(height: 8),
            _filterRow(c, members, myUuid),
            _activeFilterBar(c, members, myUuid),
            const SizedBox(height: 6),
            Expanded(
              child: snapAsync.hasError && shown == null
                  ? Center(
                      child: Padding(
                        padding: const EdgeInsets.all(24),
                        child: Text(
                          '统计加载失败：${snapAsync.error}',
                          style: TextStyle(fontSize: 12, color: c.text2),
                        ),
                      ),
                    )
                  : shown == null
                  ? Center(
                      child: SizedBox(
                        width: 26,
                        height: 26,
                        child: CircularProgressIndicator(
                          strokeWidth: 3,
                          color: c.primary,
                        ),
                      ),
                    )
                  // 换周期/筛选时新数据还没到：先显示旧数据但调淡，免得误读成新周期的数字。
                  : AnimatedOpacity(
                      opacity: snap == null ? 0.45 : 1,
                      duration: const Duration(milliseconds: 120),
                      child: ListView(
                        key: const ValueKey('stats-list'),
                        padding: const EdgeInsets.fromLTRB(16, 4, 16, 32),
                        children: [
                          _overview(c, shown),
                          const SizedBox(height: 14),
                          Row(
                            children: [
                              StatsSegmented<StatsKind>(
                                value: _kind,
                                items: const [
                                  (
                                    StatsKind.expense,
                                    '支出',
                                    ValueKey('stats-kind-expense'),
                                  ),
                                  (
                                    StatsKind.income,
                                    '收入',
                                    ValueKey('stats-kind-income'),
                                  ),
                                ],
                                onChanged: (k) => _update(() => _kind = k),
                              ),
                              const Spacer(),
                              Text(
                                '${_kind == StatsKind.expense ? '支出' : '收入'}共 ${shown.of(_kind).count} 笔',
                                style: TextStyle(
                                  fontSize: 10.5,
                                  fontWeight: FontWeight.w700,
                                  color: c.text2,
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 10),
                          _categorySection(c, shown.of(_kind)),
                          // 没有账单时趋势图和成员对比全是 0，不显示，避免一屏空图表。
                          if (shown.of(_kind).count > 0) ...[
                            const SizedBox(height: 14),
                            _trendSection(c, shown.of(_kind)),
                            if (_memberId == null && members.length > 1) ...[
                              const SizedBox(height: 14),
                              _memberSection(c, shown, myUuid),
                            ],
                          ],
                        ],
                      ),
                    ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _header(AppColors c) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 14),
    child: SizedBox(
      height: 46,
      child: Row(
        children: [
          CandyIconButton(
            key: const ValueKey('stats-back'),
            icon: Icons.chevron_left_rounded,
            tooltip: '返回',
            onTap: _back,
          ),
          Expanded(
            child: Center(
              child: Text(
                '统计',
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
  );

  Widget _periodBar(AppColors c) {
    final canNext = _period.canGoNext();
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 2, 12, 0),
      child: Row(
        children: [
          StatsSegmented<StatsMode>(
            value: _period.mode,
            items: const [
              (StatsMode.month, '月', ValueKey('stats-mode-month')),
              (StatsMode.year, '年', ValueKey('stats-mode-year')),
            ],
            onChanged: (m) => _setPeriod(_period.withMode(m)),
          ),
          const Spacer(),
          StatsArrow(
            key: const ValueKey('stats-period-prev'),
            icon: Icons.chevron_left_rounded,
            onTap: () => _setPeriod(_period.shift(-1)),
          ),
          GestureDetector(
            key: const ValueKey('stats-period-label'),
            behavior: HitTestBehavior.opaque,
            onTap: _pickPeriod,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    _period.label(),
                    style: TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w900,
                      color: c.text,
                    ),
                  ),
                  Icon(Icons.expand_more_rounded, size: 16, color: c.text2),
                ],
              ),
            ),
          ),
          StatsArrow(
            key: const ValueKey('stats-period-next'),
            icon: Icons.chevron_right_rounded,
            onTap: canNext ? () => _setPeriod(_period.shift(1)) : null,
          ),
        ],
      ),
    );
  }

  Widget _filterRow(AppColors c, List<Member> members, String? myUuid) {
    final tags = ref.watch(tagsProvider).value ?? const <Tag>[];
    final accounts = ref.watch(accountsProvider).value ?? const <Account>[];
    Tag? tag;
    for (final t in tags) {
      if (t.id == _tagId) tag = t;
    }
    Account? account;
    for (final a in accounts) {
      if (a.id == _accountId) account = a;
    }
    return SizedBox(
      height: 30,
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 16),
        children: [
          StatsFilterPill(
            key: const ValueKey('stats-member-all'),
            label: '全部成员',
            active: _memberId == null,
            onTap: () => _update(() => _memberId = null),
          ),
          for (final m in members) ...[
            const SizedBox(width: 6),
            StatsFilterPill(
              key: ValueKey('stats-member-filter-${m.id}'),
              label: memberDisplayName(m, myUuid),
              leading: MiniAvatar(
                name: memberAvatarName(m, myUuid),
                slot: m.colorSlot,
                size: 18,
              ),
              active: _memberId == m.id,
              onTap: () => _update(() => _memberId = m.id),
            ),
          ],
          const SizedBox(width: 6),
          StatsFilterPill(
            key: const ValueKey('stats-filter-tag'),
            label: tag == null ? '标签' : tagLabel(tag.name, emoji: tag.emoji),
            leading: Icon(
              Icons.sell_outlined,
              size: 13,
              color: tag == null ? c.text2 : c.bg,
            ),
            trailingIcon: Icons.expand_more_rounded,
            active: tag != null,
            onTap: () => _pickTag(tags),
          ),
          const SizedBox(width: 6),
          StatsFilterPill(
            key: const ValueKey('stats-filter-account'),
            label: account == null ? '账户' : account.name,
            leading: Icon(
              Icons.account_balance_wallet_outlined,
              size: 13,
              color: account == null ? c.text2 : c.bg,
            ),
            trailingIcon: Icons.expand_more_rounded,
            active: account != null,
            onTap: () => _pickAccount(accounts),
          ),
        ],
      ),
    );
  }

  /// 有筛选时在筛选条下面说清楚「现在看的是哪部分」，并给一个一键清除。
  /// 标签/账户胶囊在窄屏上常被横向滚出屏幕，光靠胶囊变色不容易发现。
  Widget _activeFilterBar(AppColors c, List<Member> members, String? myUuid) {
    if (!_hasFilter) return const SizedBox.shrink();
    final tags = ref.watch(tagsProvider).value ?? const <Tag>[];
    final accounts = ref.watch(accountsProvider).value ?? const <Account>[];
    final parts = <String>[
      for (final m in members)
        if (m.id == _memberId) '只看${memberDisplayName(m, myUuid)}',
      for (final t in tags)
        if (t.id == _tagId) tagLabel(t.name, emoji: t.emoji),
      for (final a in accounts)
        if (a.id == _accountId) a.name,
    ];
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 8, 0),
      child: Row(
        children: [
          Icon(Icons.filter_alt_outlined, size: 14, color: c.pInk),
          const SizedBox(width: 4),
          Expanded(
            child: Text(
              '筛选中：${parts.join(' · ')}',
              key: const ValueKey('stats-filter-summary'),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w700,
                color: c.pInk,
              ),
            ),
          ),
          TextButton(
            key: const ValueKey('stats-filter-clear'),
            onPressed: _clearFilters,
            style: TextButton.styleFrom(
              minimumSize: const Size(56, 36),
              padding: const EdgeInsets.symmetric(horizontal: 8),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            child: Text(
              '清除',
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w800,
                color: c.text2,
              ),
            ),
          ),
        ],
      ),
    );
  }

  // ---------------------------------------------------------------- 总览

  Widget _overview(AppColors c, StatsSnapshot s) {
    final sum = s.summary;
    final prev = s.previousSummary;
    return Container(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [c.pTint2, c.surface],
        ),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: c.pLine.withValues(alpha: 0.6)),
        boxShadow: c.shadow1,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  '${_period.label()}${_period.mode == StatsMode.month ? '' : '全年'}支出',
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w700,
                    color: c.text2,
                  ),
                ),
              ),
              GestureDetector(
                key: const ValueKey('stats-summary-toggle'),
                behavior: HitTestBehavior.opaque,
                onTap: () => setState(() => _summaryExpanded = !_summaryExpanded),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 2),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        _summaryExpanded
                            ? '收起'
                            : (sum.discountCents > 0
                                ? '展开 · 优惠 ${statsMoneyShort(sum.discountCents)}'
                                : '展开收支'),
                        style: TextStyle(
                          fontSize: 10,
                          fontWeight: FontWeight.w700,
                          color: c.text2,
                        ),
                      ),
                      Icon(
                        _summaryExpanded
                            ? Icons.keyboard_arrow_up_rounded
                            : Icons.keyboard_arrow_down_rounded,
                        size: 16,
                        color: c.text2,
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 2),
          FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.centerLeft,
            child: Text(
              statsMoney(sum.expenseNetCents),
              key: const ValueKey('stats-expense-total'),
              style: TextStyle(
                fontSize: 28,
                fontWeight: FontWeight.w900,
                color: c.text,
                height: 1.15,
              ),
            ),
          ),
          const SizedBox(height: 4),
          _compareChip(
            c,
            key: const ValueKey('stats-expense-compare'),
            current: sum.expenseNetCents,
            previous: prev.expenseNetCents,
            kindName: '支出',
            sameSpan: s.previousIsSameSpan,
            upIsGood: false,
          ),
          const SizedBox(height: 12),
          Container(height: 1, color: c.lineSoft),
          const SizedBox(height: 10),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: _miniStat(
                  c,
                  label: '收入',
                  value: statsMoney(sum.incomeCents),
                  valueKey: const ValueKey('stats-income-total'),
                  color: c.successInk,
                  footer: _compareChip(
                    c,
                    key: const ValueKey('stats-income-compare'),
                    current: sum.incomeCents,
                    previous: prev.incomeCents,
                    kindName: '收入',
                    sameSpan: s.previousIsSameSpan,
                    upIsGood: true,
                    compact: true,
                  ),
                ),
              ),
              Container(width: 1, height: 40, color: c.lineSoft),
              const SizedBox(width: 12),
              Expanded(
                child: _miniStat(
                  c,
                  label: '结余',
                  value: statsMoney(sum.balanceCents),
                  valueKey: const ValueKey('stats-balance'),
                  color: sum.balanceCents < 0 ? c.dangerInk : c.pInk,
                  footer: Text(
                    sum.refundedCents + sum.reimbursedCents > 0
                        ? '已扣退款/报销 ${statsMoneyShort(sum.refundedCents + sum.reimbursedCents - sum.overCents)}'
                        : '共 ${sum.billCount} 笔',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 10,
                      fontWeight: FontWeight.w600,
                      color: c.text2,
                    ),
                  ),
                ),
              ),
            ],
          ),
          if (_summaryExpanded) ...[
            const SizedBox(height: 10),
            Container(
              key: const ValueKey('stats-summary-details'),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              decoration: BoxDecoration(
                color: c.surface.withValues(alpha: 0.75),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: c.border),
              ),
              child: Column(
                children: [
                  _summaryDetailRow(c, '支出（净额）', statsMoney(sum.expenseNetCents)),
                  const SizedBox(height: 4),
                  _summaryDetailRow(
                    c,
                    '商品优惠',
                    statsMoney(sum.discountCents),
                    key: const ValueKey('stats-discount-total'),
                    highlight: sum.discountCents > 0,
                  ),
                  const SizedBox(height: 4),
                  _summaryDetailRow(c, '退款', statsMoney(sum.refundedCents)),
                  const SizedBox(height: 4),
                  _summaryDetailRow(c, '报销', statsMoney(sum.reimbursedCents)),
                  const SizedBox(height: 4),
                  _summaryDetailRow(c, '收入', statsMoney(sum.incomeCents)),
                  const SizedBox(height: 4),
                  _summaryDetailRow(c, '结余', statsMoney(sum.balanceCents)),
                  if (sum.discountCents > 0) ...[
                    const SizedBox(height: 6),
                    Align(
                      alignment: Alignment.centerLeft,
                      child: Text(
                        '优惠合计来自带「优惠」的账单，只统计原价与实付的差额。',
                        style: TextStyle(
                          fontSize: 9,
                          fontWeight: FontWeight.w600,
                          color: c.text2,
                          height: 1.35,
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _summaryDetailRow(
    AppColors c,
    String label,
    String value, {
    Key? key,
    bool highlight = false,
  }) {
    return Row(
      children: [
        Expanded(
          child: Text(
            label,
            style: TextStyle(
              fontSize: 10.5,
              fontWeight: FontWeight.w700,
              color: highlight ? c.pInk : c.text2,
            ),
          ),
        ),
        Text(
          value,
          key: key,
          style: TextStyle(
            fontSize: 11.5,
            fontWeight: FontWeight.w800,
            color: highlight ? c.pInk : c.text,
          ),
        ),
      ],
    );
  }

  Widget _miniStat(
    AppColors c, {
    required String label,
    required String value,
    required Key valueKey,
    required Color color,
    required Widget footer,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          style: TextStyle(
            fontSize: 10.5,
            fontWeight: FontWeight.w700,
            color: c.text2,
          ),
        ),
        const SizedBox(height: 2),
        FittedBox(
          fit: BoxFit.scaleDown,
          alignment: Alignment.centerLeft,
          child: Text(
            value,
            key: valueKey,
            style: TextStyle(
              fontSize: 16,
              fontWeight: FontWeight.w800,
              color: color,
            ),
          ),
        ),
        const SizedBox(height: 2),
        footer,
      ],
    );
  }

  /// 「比上月(同期)多 ¥xx / 少 ¥xx / 与上月持平 / 上月没有支出」。
  /// 本期还没过完时和上期「同期」比（1 日到今天），避免拿半个月去比整月。
  /// 颜色只做辅助，文案本身说明方向。
  Widget _compareChip(
    AppColors c, {
    required Key key,
    required int current,
    required int previous,
    required String kindName,
    required bool sameSpan,
    required bool upIsGood,
    bool compact = false,
  }) {
    final prevName = '${_prevName()}${sameSpan ? '同期' : ''}';
    final delta = current - previous;
    final String text;
    final IconData icon;
    final Color fg;
    if (previous == 0) {
      // 上期没数据时「比上月多 ¥全部」没有意义。
      text = current == 0 ? '$prevName也没有$kindName' : '$prevName没有$kindName';
      icon = Icons.horizontal_rule_rounded;
      fg = c.text2;
    } else if (delta == 0) {
      text = '与$prevName持平';
      icon = Icons.horizontal_rule_rounded;
      fg = c.text2;
    } else {
      final up = delta > 0;
      final money = compact
          ? statsMoneyShort(delta.abs())
          : statsMoney(delta.abs());
      text = '比$prevName${up ? '多' : '少'} $money';
      icon = up ? Icons.arrow_upward_rounded : Icons.arrow_downward_rounded;
      fg = up == upIsGood ? c.successInk : c.dangerInk;
    }
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: compact ? 11 : 13, color: fg),
        const SizedBox(width: 2),
        Flexible(
          child: Text(
            text,
            key: key,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: compact ? 10 : 11,
              fontWeight: FontWeight.w700,
              color: fg,
            ),
          ),
        ),
      ],
    );
  }

  // ---------------------------------------------------------------- 分类占比

  Widget _categorySection(AppColors c, KindBreakdown b) {
    final kindName = _kind == StatsKind.expense ? '支出' : '收入';
    final cats = b.categories;
    if (cats.isEmpty) {
      return StatsCard(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            StatsSectionTitle('$kindName构成'),
            const SizedBox(height: 22),
            Icon(Icons.pie_chart_outline_rounded, size: 34, color: c.pLine),
            const SizedBox(height: 6),
            Text(
              _hasFilter
                  ? '筛选条件下，${_period.label()}还没有$kindName'
                  : '${_period.label()}还没有$kindName',
              key: const ValueKey('stats-category-empty'),
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: c.text2,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              _hasFilter ? '可以清除筛选再看看' : '换个${_period.unitName}份看看，或者去记一笔',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 11, color: c.text2),
            ),
            const SizedBox(height: 8),
            Center(
              child: TextButton(
                key: const ValueKey('stats-empty-action'),
                onPressed: _hasFilter
                    ? _clearFilters
                    : ref.watch(ledgerReadOnlyReasonProvider) != null
                    ? null
                    : () => context.push(AppRoutes.billNew),
                child: Text(
                  _hasFilter ? '清除筛选' : '记一笔',
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w800,
                    color: c.pInk,
                  ),
                ),
              ),
            ),
            const SizedBox(height: 6),
          ],
        ),
      );
    }

    // 环形图：前 maxSlices 名单独上色，其余合并为「其他」。
    final slices = <DonutSlice>[];
    var otherCents = 0;
    for (var i = 0; i < cats.length; i++) {
      final v = cats[i].cents;
      if (v <= 0) continue;
      if (i < maxSlices) {
        slices.add(DonutSlice(v.toDouble(), seriesColor(c, i)));
      } else {
        otherCents += v;
      }
    }
    if (otherCents > 0) {
      slices.add(DonutSlice(otherCents.toDouble(), otherSliceColor(c)));
    }

    final top = cats.first;
    return StatsCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          StatsSectionTitle(
            '$kindName构成',
            trailing: Text(
              '点分类看明细',
              style: TextStyle(fontSize: 10, color: c.text2),
            ),
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              DonutChart(
                key: const ValueKey('stats-donut'),
                slices: slices,
                center: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      '总$kindName',
                      style: TextStyle(
                        fontSize: 10,
                        fontWeight: FontWeight.w700,
                        color: c.text2,
                      ),
                    ),
                    FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text(
                        statsMoneyShort(b.totalCents),
                        style: TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w900,
                          color: c.text,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    for (var i = 0; i < cats.length && i < 4; i++)
                      _legendLine(c, cats[i], b, seriesColor(c, i)),
                    if (cats.length > 4)
                      Padding(
                        padding: const EdgeInsets.only(top: 2),
                        child: Text(
                          '…等 ${cats.length} 个分类',
                          style: TextStyle(fontSize: 10, color: c.text2),
                        ),
                      ),
                    if (cats.length > 1) ...[
                      const SizedBox(height: 6),
                      Text(
                        '「${top.name}」${_kind == StatsKind.expense ? '花得最多' : '收入最多'}，占 ${_pct(b.shareOf(top))}',
                        style: TextStyle(
                          fontSize: 10.5,
                          fontWeight: FontWeight.w700,
                          color: c.pInk,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Container(height: 1, color: c.lineSoft),
          const SizedBox(height: 4),
          for (var i = 0; i < cats.length; i++)
            _categoryRow(
              c,
              cats[i],
              b,
              i < maxSlices ? seriesColor(c, i) : otherSliceColor(c),
            ),
        ],
      ),
    );
  }

  Widget _legendLine(
    AppColors c,
    CategoryShare share,
    KindBreakdown b,
    Color color,
  ) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2.5),
      child: Row(
        children: [
          Container(
            width: 8,
            height: 8,
            decoration: BoxDecoration(color: color, shape: BoxShape.circle),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              share.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w700,
                color: c.text,
              ),
            ),
          ),
          Text(
            _pct(b.shareOf(share)),
            style: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w700,
              color: c.text2,
            ),
          ),
        ],
      ),
    );
  }

  String _pct(double v) {
    final p = v * 100;
    if (p > 0 && p < 0.1) return '<0.1%';
    // 99.6% 不要四舍五入成 100%，否则和其他分类加起来超过 100%。
    if (p >= 99.5 && p < 100) {
      return '${p >= 99.9 ? '>99.9' : p.toStringAsFixed(1)}%';
    }
    return '${p.toStringAsFixed(p >= 10 ? 0 : 1)}%';
  }

  Widget _categoryIcon(AppColors c, Category? cat, {double size = 34}) {
    if (cat == null) {
      return Container(
        width: size,
        height: size,
        decoration: BoxDecoration(color: c.surface2, shape: BoxShape.circle),
        child: Icon(
          Icons.help_outline_rounded,
          size: size * 0.5,
          color: c.text2,
        ),
      );
    }
    return CategoryIcon(
      iconRef: cat.iconRef,
      iconType: cat.iconType,
      size: size,
    );
  }

  Widget _categoryRow(
    AppColors c,
    CategoryShare share,
    KindBreakdown b,
    Color color,
  ) {
    final expanded = _expanded.contains(share.id);
    final ratio = b.shareOf(share);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        InkWell(
          key: ValueKey('stats-cat-row-${share.id}'),
          borderRadius: BorderRadius.circular(12),
          onTap: () {
            if (share.hasBreakdown) {
              setState(() {
                if (!_expanded.remove(share.id)) _expanded.add(share.id);
              });
            } else {
              _openCategory(share);
            }
          },
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Row(
              children: [
                _categoryIcon(c, share.topCategory),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Flexible(
                            child: Text(
                              share.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.w800,
                                color: c.text,
                              ),
                            ),
                          ),
                          const SizedBox(width: 6),
                          Text(
                            share.cents > 0
                                ? '${_pct(ratio)} · ${share.count}笔'
                                // 净额 ≤ 0：退款/报销抵掉了，占比没意义。
                                : '${share.count}笔 · 已退款/报销',
                            style: TextStyle(
                              fontSize: 10,
                              fontWeight: FontWeight.w600,
                              color: c.text2,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 5),
                      ClipRRect(
                        borderRadius: BorderRadius.circular(999),
                        child: SizedBox(
                          height: 5,
                          child: Stack(
                            children: [
                              Container(color: c.surface2),
                              FractionallySizedBox(
                                widthFactor: ratio.clamp(0.0, 1.0),
                                child: Container(color: color),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 12),
                Text(
                  statsMoney(share.cents),
                  key: ValueKey('stats-cat-amount-${share.id}'),
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w800,
                    color: c.text,
                  ),
                ),
                const SizedBox(width: 2),
                Icon(
                  share.hasBreakdown
                      ? (expanded
                            ? Icons.expand_less_rounded
                            : Icons.expand_more_rounded)
                      : Icons.chevron_right_rounded,
                  size: 18,
                  color: c.text2,
                ),
              ],
            ),
          ),
        ),
        if (expanded) _subBreakdown(c, share),
      ],
    );
  }

  Widget _subBreakdown(AppColors c, CategoryShare share) {
    return Container(
      margin: const EdgeInsets.only(left: 44, bottom: 6),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: c.sheet,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final sub in share.children)
            InkWell(
              key: ValueKey(
                'stats-cat-sub-${share.id}-${sub.category?.id ?? 'direct'}',
              ),
              onTap: () => _openCategory(share, sub: sub),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 7),
                child: Row(
                  children: [
                    if (sub.category != null)
                      _categoryIcon(c, sub.category, size: 22)
                    else
                      Icon(
                        Icons.subdirectory_arrow_right_rounded,
                        size: 18,
                        color: c.text2,
                      ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        sub.category?.name ?? '直接记在「${share.name}」',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                          color: c.text,
                        ),
                      ),
                    ),
                    Text(
                      '${sub.count}笔  ',
                      style: TextStyle(fontSize: 10, color: c.text2),
                    ),
                    Text(
                      statsMoney(sub.cents),
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w800,
                        color: c.text,
                      ),
                    ),
                    Icon(Icons.chevron_right_rounded, size: 16, color: c.text2),
                  ],
                ),
              ),
            ),
          InkWell(
            key: ValueKey('stats-cat-all-${share.id}'),
            onTap: () => _openCategory(share),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Text(
                    '查看「${share.name}」全部 ${share.count} 笔',
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w800,
                      color: c.pInk,
                    ),
                  ),
                  Icon(Icons.chevron_right_rounded, size: 15, color: c.pInk),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  // ---------------------------------------------------------------- 趋势

  Widget _trendSection(AppColors c, KindBreakdown b) {
    final isMonth = _period.mode == StatsMode.month;
    final values = b.buckets;
    var maxIdx = -1;
    for (var i = 0; i < values.length; i++) {
      if (values[i] > 0 && (maxIdx < 0 || values[i] > values[maxIdx])) {
        maxIdx = i;
      }
    }
    final elapsed = _period.elapsedBuckets();
    final avg = elapsed <= 0 ? 0 : (b.totalCents / elapsed).round();
    final sel = _selectedBar ?? (maxIdx >= 0 ? maxIdx : null);
    final kindName = _kind == StatsKind.expense ? '支出' : '收入';
    final barColor = _kind == StatsKind.expense ? c.primary : c.success;

    String bucketName(int i) =>
        isMonth ? '${_period.anchor.month}月${i + 1}日' : '${i + 1}月';

    final n = values.length;
    String? axisLabel(int i) {
      if (!isMonth) return '${i + 1}月';
      final d = i + 1;
      if (d == 1 || d == n || (d % 5 == 0 && d <= n - 2)) return '$d';
      return null;
    }

    return StatsCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          StatsSectionTitle(
            isMonth ? '每日$kindName' : '每月$kindName',
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 12,
                  height: 0,
                  decoration: BoxDecoration(
                    border: Border(top: BorderSide(color: c.text2, width: 1.2)),
                  ),
                ),
                const SizedBox(width: 4),
                Text(
                  '${isMonth ? '日均' : '月均'} ${statsMoneyShort(avg)}',
                  key: const ValueKey('stats-trend-average'),
                  style: TextStyle(
                    fontSize: 10.5,
                    fontWeight: FontWeight.w700,
                    color: c.text2,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 8),
          ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 20),
            child: sel == null
                // 有账单但净额都 ≤ 0（全被退款/报销抵掉）时才会走到这里。
                ? Text(
                    '$kindName都被退款/报销抵掉了',
                    style: TextStyle(fontSize: 11, color: c.text2),
                  )
                : Row(
                    children: [
                      Text(
                        '${bucketName(sel)}  ${statsMoney(values[sel])}',
                        key: const ValueKey('stats-trend-caption'),
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w800,
                          color: c.text,
                        ),
                      ),
                      if (sel == maxIdx) ...[
                        const SizedBox(width: 6),
                        CandyTag(
                          '最高',
                          background: c.pTint2,
                          foreground: c.pInk,
                        ),
                      ],
                      if (_selectedBar == null) ...[
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            '点柱子看${isMonth ? '每天' : '每月'}',
                            textAlign: TextAlign.right,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 10, color: c.text2),
                          ),
                        ),
                      ],
                    ],
                  ),
          ),
          const SizedBox(height: 6),
          TrendBarChart(
            key: const ValueKey('stats-trend-chart'),
            values: values,
            selectedIndex: sel,
            averageCents: avg,
            axisLabelOf: axisLabel,
            color: barColor,
            onSelect: (i) {
              if (i != _selectedBar) setState(() => _selectedBar = i);
            },
          ),
        ],
      ),
    );
  }

  // ---------------------------------------------------------------- 成员对比

  Widget _memberSection(AppColors c, StatsSnapshot s, String? myUuid) {
    final isExpense = _kind == StatsKind.expense;
    int valueOf(MemberShare m) => isExpense ? m.expenseCents : m.incomeCents;
    final rows = s.members;
    final maxV = rows.fold<int>(0, (m, r) => valueOf(r) > m ? valueOf(r) : m);
    final total = rows.fold<int>(
      0,
      (t, r) => t + (valueOf(r) > 0 ? valueOf(r) : 0),
    );
    return StatsCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          StatsSectionTitle('成员对比 · ${isExpense ? '支出' : '收入'}'),
          const SizedBox(height: 8),
          for (final r in rows)
            Padding(
              key: ValueKey('stats-member-${r.removed ? 'removed' : r.member?.id ?? 0}'),
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Row(
                children: [
                  MiniAvatar(
                    name: r.removed ? '删' : memberAvatarName(r.member, myUuid),
                    slot: r.member?.colorSlot ?? 1,
                    size: 26,
                  ),
                  const SizedBox(width: 10),
                  SizedBox(
                    width: 44,
                    child: Text(
                      r.removed ? '已删除' : memberDisplayName(r.member, myUuid),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w800,
                        color: c.text,
                      ),
                    ),
                  ),
                  Expanded(
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(999),
                      child: SizedBox(
                        height: 8,
                        child: Stack(
                          children: [
                            Container(color: c.surface2),
                            FractionallySizedBox(
                              widthFactor: maxV <= 0
                                  ? 0
                                  : (valueOf(r) / maxV).clamp(0.0, 1.0),
                              child: Container(
                                color: c.memberBg(r.member?.colorSlot ?? 1),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      Text(
                        statsMoney(valueOf(r)),
                        key: ValueKey(
                          'stats-member-amount-${r.removed ? 'removed' : r.member?.id ?? 0}',
                        ),
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w800,
                          color: c.text,
                        ),
                      ),
                      Text(
                        total <= 0 || valueOf(r) <= 0
                            ? '0%'
                            : _pct(valueOf(r) / total),
                        style: TextStyle(fontSize: 9.5, color: c.text2),
                      ),
                    ],
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}
