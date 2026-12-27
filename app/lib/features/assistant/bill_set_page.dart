import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/utils/dates.dart';
import '../../ai/assistant_api.dart';
import '../../ai/assistant_query_runner.dart';
import '../../ai/bill_export.dart';
import '../../core/router/app_router.dart';
import '../../core/services/backup_file_service.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_tints.dart';
import '../../core/utils/format.dart';
import '../../core/utils/money.dart';
import '../../core/widgets/candy_widgets.dart';
import '../../core/widgets/option_sheet.dart';
import '../../core/widgets/tag_picker_sheet.dart';
import '../../data/database/app_database.dart';
import '../../data/database/tables.dart';
import '../../data/providers.dart';
import '../../data/repositories/models.dart';
import '../categories/category_grid_picker.dart';
import '../home/widgets/bill_card.dart';
import '../image_viewer/fullscreen_image_viewer.dart';

typedef _RangeArg = ({DateTime start, DateTime end});

final _rangeBillsProvider = StreamProvider.autoDispose
    .family<List<BillListItem>, _RangeArg>(
      (ref, arg) =>
          ref.watch(billRepositoryProvider).watchBillList(start: arg.start, end: arg.end),
    );

String _md(DateTime d) => '${d.month}月${d.day}日';

/// 时间段的简短写法：「12月1日–12月23日」，跨年时带上年份。
String assistantRangeText(AssistantRange r) {
  if (r.isAll) return '全部时间';
  final now = DateTime.now();
  final crossYear = r.start.year != r.end.year || r.start.year != now.year;
  String text(DateTime d) => crossYear ? '${d.year}年${_md(d)}' : _md(d);
  return r.start == r.end ? text(r.start) : '${text(r.start)}–${text(r.end)}';
}

/// 助手回答里点开的一组账单。先看当时查到的那几笔，改了条件就按新条件实时筛。
class AssistantBillSetPage extends ConsumerStatefulWidget {
  const AssistantBillSetPage({super.key, required this.query, required this.billIds});

  final AssistantQuery query;
  final List<int> billIds;

  @override
  ConsumerState<AssistantBillSetPage> createState() => _AssistantBillSetPageState();
}

class _AssistantBillSetPageState extends ConsumerState<AssistantBillSetPage> {
  late AssistantQuery _query = widget.query;

  /// 还没动过条件：只看当时那几笔（就算分类已经被改掉也还在）。
  late Set<int>? _fixed = widget.billIds.toSet();

  AssistantRange get _range => _query.ranges.first;

  void _set(AssistantQuery q) => setState(() {
    _query = q;
    _fixed = null;
  });

  Future<void> _export(List<BillListItem> items, AssistantBillMatcher matcher) async {
    final now = DateTime.now();
    final file = File(
      '${Directory.systemTemp.path}/bills-${now.millisecondsSinceEpoch}.csv',
    );
    try {
      await file.writeAsString(billsToCsv(items, matcher));
      final saved = await BackupFileService.saveFileFromPath(
        name: '账单_${now.year}${two(now.month)}${two(now.day)}_${items.length}笔.csv',
        sourcePath: file.path,
        mimeType: 'text/csv',
      );
      if (saved && mounted) showAppSnack(context, '已导出 ${items.length} 笔');
    } catch (e) {
      if (mounted) showAppSnack(context, '导出失败：$e');
    } finally {
      if (await file.exists()) await file.delete();
    }
  }

  Future<void> _openRangeMenu() async {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final presets = {
      'all': AssistantRange.all(),
      'month': AssistantRange(label: '本月', start: DateTime(now.year, now.month), end: today),
      'last-month': AssistantRange(
        label: '上个月',
        start: DateTime(now.year, now.month - 1),
        end: DateTime(now.year, now.month, 0),
      ),
      'year': AssistantRange(label: '今年', start: DateTime(now.year), end: today),
    };
    final key = await showOptionSheet<String>(
      context,
      title: '时间',
      options: [...presets.keys, 'custom'],
      keyOf: (k) => 'bill-set-range-$k',
      labelOf: (k) => presets[k]?.label ?? '自己选日期…',
      subtitleOf: (k) =>
          presets[k] == null || presets[k]!.isAll ? '' : assistantRangeText(presets[k]!),
    );
    if (key == null || !mounted) return;
    var range = presets[key];
    if (range == null) {
      final picked = await showDateRangePicker(
        context: context,
        firstDate: DateTime(2000),
        lastDate: DateTime(2100),
        initialDateRange: _range.isAll
            ? DateTimeRange(start: DateTime(now.year, now.month), end: today)
            : DateTimeRange(start: _range.start, end: _range.end),
      );
      if (picked == null || !mounted) return;
      range = AssistantRange(label: '所选日期', start: picked.start, end: picked.end);
    }
    _set(_query.copyWith(ranges: [range]));
  }

  Future<void> _pickType() async {
    const labels = {'expense': '支出', 'income': '收入', 'all': '收支都看'};
    final picked = await showOptionSheet<String>(
      context,
      title: '类型',
      options: labels.keys.toList(),
      keyOf: (t) => 'bill-set-type-$t',
      labelOf: (t) => labels[t]!,
      selected: (t) => t == _query.type,
    );
    if (picked != null && mounted) _set(_query.copyWith(type: picked));
  }

  Future<void> _pickCategory(List<Category> categories) async {
    final picked = await showCategoryPickSheet(
      context,
      title: '分类',
      categories: categories,
      kind: _query.type == 'income' ? CategoryKind.income : CategoryKind.expense,
      allowKindSwitch: _query.type == 'all',
      keyPrefix: 'bill-set-category',
    );
    if (picked == null || !mounted) return;
    final parent = categories.where((c) => c.id == picked.parentId).firstOrNull;
    _set(
      _query.copyWith(
        categories: [parent == null ? picked.name : '${parent.name}/${picked.name}'],
        flags: [for (final f in _query.flags) if (f != 'no_category') f],
      ),
    );
  }

  Future<void> _pickTags(List<Tag> tags) async {
    final picked = await showTagPickerSheet(
      context,
      initialSelected: {for (final t in tags) if (_query.tags.contains(t.name)) t.id},
      keyPrefix: 'bill-set-tag',
      confirmKey: 'bill-set-tag-confirm',
      title: '标签（符合一个就算）',
    );
    if (picked == null || !mounted) return;
    _set(
      _query.copyWith(
        tags: [for (final t in tags) if (picked.contains(t.id)) t.name],
        flags: [for (final f in _query.flags) if (f != 'no_tag') f],
      ),
    );
  }

  Future<void> _pickName(String title, List<String> names, List<String> current, void Function(String) apply) async {
    final picked = await showOptionSheet<String>(
      context,
      title: title,
      options: names,
      keyOf: (n) => 'bill-set-name-$n',
      labelOf: (n) => n,
      selected: current.contains,
    );
    if (picked != null && mounted) apply(picked);
  }

  Future<void> _editKeyword() async {
    final ctrl = TextEditingController(text: _query.keywords.join(' '));
    final text = await showDialog<String>(
      context: context,
      builder: (ctx) {
        final c = ctx.colors;
        return AlertDialog(
          backgroundColor: c.surface,
          title: const Text('关键词'),
          content: TextField(
            key: const ValueKey('bill-set-keyword-field'),
            controller: ctrl,
            autofocus: true,
            decoration: const InputDecoration(hintText: '多个词用空格隔开，符合一个就算'),
            onSubmitted: (v) => Navigator.of(ctx).pop(v),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.of(ctx).pop(), child: const Text('取消')),
            TextButton(
              key: const ValueKey('bill-set-keyword-ok'),
              onPressed: () => Navigator.of(ctx).pop(ctrl.text),
              child: const Text('确定'),
            ),
          ],
        );
      },
    );
    if (text == null || !mounted) return;
    _set(
      _query.copyWith(
        keywords: text.split(RegExp(r'\s+')).where((k) => k.isNotEmpty).toList(),
      ),
    );
  }

  Widget _chip(String key, String empty, String value, VoidCallback onTap, {VoidCallback? onClear}) {
    final c = context.colors;
    final active = value.isNotEmpty;
    return Material(
      color: active ? c.primarySoft : c.surface,
      shape: StadiumBorder(side: BorderSide(color: active ? c.pLine : c.border)),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        key: ValueKey('bill-set-filter-$key'),
        onTap: onTap,
        child: Padding(
          padding: EdgeInsets.fromLTRB(11, 7, active && onClear != null ? 5 : 11, 7),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 190),
                child: Text(
                  active ? value : empty,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w700,
                    color: active ? c.pInk : c.text2,
                  ),
                ),
              ),
              if (active && onClear != null)
                InkResponse(
                  key: ValueKey('bill-set-clear-$key'),
                  radius: 16,
                  onTap: onClear,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 5),
                    child: Icon(Icons.close_rounded, size: 14, color: c.pInk),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final categories = ref.watch(categoriesProvider).value ?? const <Category>[];
    final tags = ref.watch(tagsProvider).value ?? const <Tag>[];
    final accounts = ref.watch(accountsProvider).value ?? const <Account>[];
    final members = ref.watch(membersProvider).value ?? const <Member>[];
    final fixed = _fixed;
    final arg = fixed != null
        ? (start: DateTime(2000), end: DateTime(9999))
        : (start: _range.start, end: nextDay(_range.end));
    final async = ref.watch(_rangeBillsProvider(arg));
    final matcher = AssistantBillMatcher(categories: categories, tags: tags, accounts: accounts);
    final items = [
      for (final it in async.value ?? const <BillListItem>[])
        if (fixed != null ? fixed.contains(it.bill.id) : matcher.matches(it, _query)) it,
    ];
    final summary = summarizeBillItems(items);
    final gone = fixed == null || !async.hasValue ? 0 : fixed.length - items.length;
    final byId = {for (final cat in categories) cat.id: cat};
    final q = _query;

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
                      icon: Icons.chevron_left_rounded,
                      tooltip: '返回',
                      onTap: () => Navigator.of(context).pop(),
                    ),
                    Expanded(
                      child: Text(
                        '${items.length} 笔账单',
                        key: const ValueKey('bill-set-title'),
                        textAlign: TextAlign.center,
                        style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800, color: c.text),
                      ),
                    ),
                    CandyIconButton(
                      key: const ValueKey('bill-set-export'),
                      icon: Icons.ios_share_rounded,
                      tooltip: '导出表格',
                      onTap: items.isEmpty ? null : () => _export(items, matcher),
                    ),
                  ],
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 2, 16, 8),
              child: Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  _chip(
                    'range',
                    '全部时间',
                    _range.isAll ? '' : assistantRangeText(_range),
                    _openRangeMenu,
                    onClear: () => _set(q.copyWith(ranges: [AssistantRange.all()])),
                  ),
                  _chip(
                    'type',
                    '收支都看',
                    switch (q.type) { 'income' => '收入', 'all' => '', _ => '支出' },
                    _pickType,
                  ),
                  _chip(
                    'category',
                    '分类',
                    q.categories.join('、'),
                    () => _pickCategory(categories),
                    onClear: () => _set(q.copyWith(categories: const [])),
                  ),
                  _chip(
                    'tag',
                    '标签',
                    q.tags.join('、'),
                    () => _pickTags(tags),
                    onClear: () => _set(q.copyWith(tags: const [])),
                  ),
                  _chip(
                    'member',
                    '成员',
                    q.members.join('、'),
                    () => _pickName(
                      '成员',
                      [for (final m in members) m.name],
                      q.members,
                      (n) => _set(q.copyWith(members: [n])),
                    ),
                    onClear: () => _set(q.copyWith(members: const [])),
                  ),
                  _chip(
                    'account',
                    '账户',
                    q.accounts.join('、'),
                    () => _pickName(
                      '账户',
                      [for (final a in accounts) if (!a.archived) a.name],
                      q.accounts,
                      (n) => _set(q.copyWith(accounts: [n])),
                    ),
                    onClear: () => _set(q.copyWith(accounts: const [])),
                  ),
                  _chip(
                    'keyword',
                    '关键词',
                    q.keywords.isEmpty ? '' : '「${q.keywords.join('」或「')}」',
                    _editKeyword,
                    onClear: () => _set(q.copyWith(keywords: const [])),
                  ),
                  for (final k in q.excludeKeywords)
                    _chip(
                      'exclude-$k',
                      '',
                      '不含「$k」',
                      () {},
                      onClear: () => _set(
                        q.copyWith(excludeKeywords: [...q.excludeKeywords]..remove(k)),
                      ),
                    ),
                  for (final f in q.flags)
                    _chip(
                      'flag-$f',
                      '',
                      assistantFlagLabels[f]!,
                      () {},
                      onClear: () => _set(q.copyWith(flags: [...q.flags]..remove(f))),
                    ),
                  if (q.minCents != null || q.maxCents != null)
                    _chip(
                      'amount',
                      '',
                      [
                        if (q.minCents != null) '至少 ${formatCents(q.minCents!, withSymbol: true)}',
                        if (q.maxCents != null) '最多 ${formatCents(q.maxCents!, withSymbol: true)}',
                      ].join('，'),
                      () {},
                      onClear: () => _set(q.copyWith(clearAmount: true)),
                    ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 0, 18, 8),
              child: Text(
                [
                  if (summary.expenseNetCents != 0 || q.type != 'income')
                    '支出 ${formatCents(summary.expenseNetCents, withSymbol: true)}',
                  if (summary.incomeCents != 0)
                    '收入 ${formatCents(summary.incomeCents, withSymbol: true)}',
                  if (gone > 0) '有 $gone 笔后来删掉了',
                ].join(' · '),
                key: const ValueKey('bill-set-summary'),
                style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: c.text2),
              ),
            ),
            Expanded(
              child: !async.hasValue
                  ? const SizedBox.shrink()
                  : items.isEmpty
                  ? Center(child: Text('没有符合条件的账单', style: TextStyle(color: c.text2)))
                  : ListView.builder(
                      padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
                      itemCount: items.length,
                      itemBuilder: (context, i) {
                        final item = items[i];
                        return BillCard(
                          key: ValueKey('bill-set-bill-${item.bill.id}'),
                          showDate: true,
                          item: item,
                          categoryPath: item.category == null
                              ? '未分类'
                              : categoryPathName(item.category!, byId.values),
                          onTap: () => context.push(AppRoutes.billDetailPath(item.bill.id)),
                          onThumbTap: (n) => openImageViewer(
                            context,
                            attachments: item.attachments,
                            mediaStore: ref.read(mediaStoreProvider),
                            initialIndex: n,
                          ),
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 批量修改 / 删除之前，从找到的账单里去掉不想动的几笔。返回留下的；直接返回不改。
class AssistantBillPickPage extends ConsumerStatefulWidget {
  const AssistantBillPickPage({
    super.key,
    required this.title,
    required this.billIds,
    required this.selected,
  });

  final String title;
  final List<int> billIds;
  final Set<int> selected;

  @override
  ConsumerState<AssistantBillPickPage> createState() => _AssistantBillPickPageState();
}

class _AssistantBillPickPageState extends ConsumerState<AssistantBillPickPage> {
  late final Set<int> _selected = {...widget.selected};

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final categories = ref.watch(categoriesProvider).value ?? const <Category>[];
    final wanted = widget.billIds.toSet();
    final items = [
      for (final it
          in ref
                  .watch(_rangeBillsProvider((start: DateTime(2000), end: DateTime(9999))))
                  .value ??
              const <BillListItem>[])
        if (wanted.contains(it.bill.id)) it,
    ];
    final all = items.isNotEmpty && items.every((it) => _selected.contains(it.bill.id));
    return Scaffold(
      backgroundColor: c.bg,
      body: SafeArea(
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14),
              child: SizedBox(
                height: 46,
                child: Row(
                  children: [
                    CandyIconButton(
                      icon: Icons.chevron_left_rounded,
                      tooltip: '返回',
                      onTap: () => Navigator.of(context).pop(),
                    ),
                    Expanded(
                      child: Text(
                        widget.title,
                        textAlign: TextAlign.center,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800, color: c.text),
                      ),
                    ),
                    TextButton(
                      key: const ValueKey('bill-pick-all'),
                      onPressed: () => setState(() {
                        if (all) {
                          _selected.clear();
                        } else {
                          _selected.addAll(items.map((it) => it.bill.id));
                        }
                      }),
                      child: Text(all ? '全不选' : '全选'),
                    ),
                  ],
                ),
              ),
            ),
            Expanded(
              child: ListView.builder(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
                itemCount: items.length,
                itemBuilder: (context, i) {
                  final item = items[i];
                  final id = item.bill.id;
                  return BillCard(
                    key: ValueKey('bill-pick-$id'),
                    item: item,
                    showDate: true,
                    selectionMode: true,
                    selected: _selected.contains(id),
                    categoryPath: item.category == null
                        ? '未分类'
                        : categoryPathName(item.category!, categories),
                    onTap: () => setState(() {
                      if (!_selected.remove(id)) _selected.add(id);
                    }),
                  );
                },
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 6, 16, 12),
              child: SizedBox(
                width: double.infinity,
                child: FilledButton(
                  key: const ValueKey('bill-pick-done'),
                  onPressed: _selected.isEmpty
                      ? null
                      : () => Navigator.of(context).pop({..._selected}),
                  child: Text(_selected.isEmpty ? '至少留一笔' : '只处理选中的 ${_selected.length} 笔'),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
