import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/router/app_router.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_tints.dart';
import '../../core/utils/money.dart';
import '../../core/widgets/candy_widgets.dart';
import '../../core/widgets/load_failure.dart';
import '../../data/database/app_database.dart';
import '../../data/database/tables.dart';
import '../../data/providers.dart';
import '../../data/recurring/recurring_schedule.dart';

/// 周期记账规则管理：查看、暂停/恢复、编辑、删除（已生成的账单保留）。
class RecurringManagementPage extends ConsumerStatefulWidget {
  const RecurringManagementPage({super.key});

  @override
  ConsumerState<RecurringManagementPage> createState() =>
      _RecurringManagementPageState();
}

class _RecurringManagementPageState
    extends ConsumerState<RecurringManagementPage> {
  void _back() {
    if (context.canPop()) {
      context.pop();
    } else {
      context.go(AppRoutes.settings);
    }
  }

  Future<void> _toggle(RecurringRule rule, bool enabled) async {
    try {
      await ref.read(recurringRepositoryProvider).setRuleEnabled(rule.id, enabled);
      if (mounted) {
        showAppSnack(context, enabled ? '已恢复周期记账' : '已暂停周期记账，之后不再生成新账单');
      }
    } catch (e) {
      if (mounted) showAppSnack(context, '操作失败：$e');
    }
  }

  Future<void> _edit(RecurringRule rule) async {
    // 账户流可能还没回来（页面没监听时 read 拿到的是 loading），等一下拿最新值。
    final accounts = ref.read(accountsProvider).value ??
        await ref.read(accountsProvider.future).catchError((_) => const <Account>[]);
    if (!mounted) return;
    final activeAccounts = accounts
        .where((a) => !a.archived)
        .toList();
    final draft = await showDialog<_RuleEditDraft>(
      context: context,
      builder: (_) => _RuleEditDialog(rule: rule, accounts: activeAccounts),
    );
    if (draft == null || !mounted) return;
    try {
      await ref.read(recurringRepositoryProvider).updateRule(
            id: rule.id,
            frequency: draft.frequency,
            everyN: draft.everyN,
            startDate: draft.startDate,
            endDate: draft.endDate,
            type: rule.type,
            amountCents: draft.amountCents,
            categoryId: rule.categoryId,
            account: draft.account,
            accountId: draft.accountId,
            note: draft.note,
            merchant: rule.merchant,
            title: draft.title,
            memberId: rule.memberId,
          );
      if (mounted) showAppSnack(context, '周期规则已更新，已生成的账单不受影响');
    } catch (e) {
      if (mounted) showAppSnack(context, '保存失败：$e');
    }
  }

  Future<void> _delete(RecurringRule rule) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) {
        final cc = ctx.colors;
        return AlertDialog(
          backgroundColor: cc.surface,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(22),
            side: BorderSide(color: cc.border),
          ),
          title: Text(
            '删除这条周期规则？',
            style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800, color: cc.text),
          ),
          content: Text(
            '删除后不再生成新的周期账单；已经生成的账单会保留，不受影响。',
            style: TextStyle(fontSize: 12.5, height: 1.55, fontWeight: FontWeight.w600, color: cc.text2),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: Text('取消', style: TextStyle(color: cc.text2, fontWeight: FontWeight.w700)),
            ),
            FilledButton(
              key: const ValueKey('rule-delete-confirm'),
              style: FilledButton.styleFrom(
                backgroundColor: cc.danger,
                foregroundColor: cc.surface,
              ),
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text('删除规则', style: TextStyle(fontWeight: FontWeight.w800)),
            ),
          ],
        );
      },
    );
    if (confirmed != true || !mounted) return;
    try {
      await ref.read(recurringRepositoryProvider).softDeleteRule(rule.id);
      if (mounted) showAppSnack(context, '已删除周期规则，已生成的账单保留');
    } catch (e) {
      if (mounted) showAppSnack(context, '删除失败：$e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final rulesAsync = ref.watch(recurringRulesProvider);
    final categories = ref.watch(categoriesProvider).value ?? const <Category>[];
    ref.watch(accountsProvider); // 保持账户流活跃，编辑弹窗打开时直接有账户可选
    final byId = {for (final cat in categories) cat.id: cat};
    final rules = rulesAsync.value ?? const <RecurringRule>[];

    return Scaffold(
      backgroundColor: c.bg,
      body: SafeArea(
        bottom: false,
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
                      onTap: _back,
                    ),
                    Expanded(
                      child: Center(
                        child: Text(
                          '周期记账',
                          style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800, color: c.text),
                        ),
                      ),
                    ),
                    const SizedBox(width: 36),
                  ],
                ),
              ),
            ),
            Expanded(
              child: rulesAsync.hasError
                  ? LoadFailure(
                      message: '周期记账规则加载失败',
                      onRetry: () => ref.invalidate(recurringRulesProvider),
                    )
                  : rulesAsync.isLoading && rulesAsync.value == null
                  ? Center(
                      child: SizedBox(
                        width: 26,
                        height: 26,
                        child: CircularProgressIndicator(strokeWidth: 3, color: c.primary),
                      ),
                    )
                  : rules.isEmpty
                      ? _EmptyRules(c)
                      : ListView(
                          padding: const EdgeInsets.fromLTRB(16, 6, 16, 24),
                          children: [
                            Padding(
                              padding: const EdgeInsets.only(left: 4, bottom: 8),
                              child: Text(
                                '到期的期次会在启动 App 和每次同步后自动补齐；同一期在两台手机上只会生成一笔。',
                                style: TextStyle(
                                  fontSize: 10.5,
                                  height: 1.5,
                                  fontWeight: FontWeight.w600,
                                  color: c.text2,
                                ),
                              ),
                            ),
                            for (final rule in rules)
                              _RuleCard(
                                rule: rule,
                                category: rule.categoryId == null
                                    ? null
                                    : byId[rule.categoryId],
                                onToggle: (v) => _toggle(rule, v),
                                onEdit: () => _edit(rule),
                                onDelete: () => _delete(rule),
                              ),
                          ],
                        ),
            ),
          ],
        ),
      ),
    );
  }
}

String recurringFrequencyName(RecurringFrequency f) {
  switch (f) {
    case RecurringFrequency.daily:
      return '每天';
    case RecurringFrequency.weekly:
      return '每周';
    case RecurringFrequency.monthly:
      return '每月';
    case RecurringFrequency.yearly:
      return '每年';
  }
}

String recurringFrequencyUnit(RecurringFrequency f) {
  switch (f) {
    case RecurringFrequency.daily:
      return '天';
    case RecurringFrequency.weekly:
      return '周';
    case RecurringFrequency.monthly:
      return '个月';
    case RecurringFrequency.yearly:
      return '年';
  }
}

String recurringScheduleLabel(RecurringRule rule) {
  final base = rule.everyN == 1
      ? recurringFrequencyName(rule.frequency)
      : '每 ${rule.everyN} ${recurringFrequencyUnit(rule.frequency)}';
  final start = occurrenceDateKey(dateOnly(rule.startDate));
  final end = rule.endDate == null
      ? '不设结束'
      : '至 ${occurrenceDateKey(dateOnly(rule.endDate!))}';
  return '$base · $start 起 · $end';
}

/// 今天之后的下一期日期；规则已到结束日期时返回 null。
/// 到期（今天及以前）的期次会在启动 / 同步时自动补齐，所以「下一期」从明天算起。
DateTime? recurringNextOccurrence(RecurringRule rule, DateTime now) {
  final today = dateOnly(now);
  final start = dateOnly(rule.startDate);
  final end = rule.endDate == null ? null : dateOnly(rule.endDate!);
  final step = rule.everyN < 1 ? 1 : rule.everyN;
  var index = 0;
  if (start.isBefore(today)) {
    // 先粗略跳到今天附近，避免很早开始的每日规则逐期循环。
    final days = today.difference(start).inDays;
    final approxDays = switch (rule.frequency) {
      RecurringFrequency.daily => step,
      RecurringFrequency.weekly => 7 * step,
      RecurringFrequency.monthly => 28 * step,
      RecurringFrequency.yearly => 365 * step,
    };
    index = (days ~/ approxDays) - 1;
    if (index < 0) index = 0;
  }
  for (var guard = 0; guard < 400; guard++, index++) {
    final d = recurringOccurrenceAt(
      frequency: rule.frequency,
      everyN: step,
      startDate: start,
      index: index,
    );
    if (end != null && d.isAfter(end)) return null;
    if (d.isAfter(today)) return d;
  }
  return null;
}

class _EmptyRules extends StatelessWidget {
  const _EmptyRules(this.c);

  final AppColors c;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 76,
              height: 76,
              decoration: BoxDecoration(color: c.primarySoft, shape: BoxShape.circle),
              child: Icon(Icons.event_repeat_rounded, size: 34, color: c.pInk),
            ),
            const SizedBox(height: 12),
            Text(
              '还没有周期记账规则',
              style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w800, color: c.text),
            ),
            const SizedBox(height: 6),
            Text(
              '在「记一笔」页面打开「设为周期」，保存后会在这里看到，可随时暂停或修改。',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 11, height: 1.55, fontWeight: FontWeight.w600, color: c.text2),
            ),
          ],
        ),
      ),
    );
  }
}

class _RuleCard extends StatelessWidget {
  const _RuleCard({
    required this.rule,
    required this.category,
    required this.onToggle,
    required this.onEdit,
    required this.onDelete,
  });

  final RecurringRule rule;
  final Category? category;
  final ValueChanged<bool> onToggle;
  final VoidCallback onEdit;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final title = rule.title.trim().isNotEmpty
        ? rule.title.trim()
        : (category?.name ?? '周期账单');
    final amountText = rule.type == BillType.expense
        ? '-${formatCents(rule.amount, withSymbol: true)}'
        : '+${formatCents(rule.amount, withSymbol: true)}';
    final next = recurringNextOccurrence(rule, DateTime.now());
    final ended = next == null;
    final meta = <String>[
      if (category != null && category!.name != title) category!.name,
      if (rule.account.trim().isNotEmpty) rule.account.trim(),
    ];
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.fromLTRB(13, 11, 13, 9),
      decoration: BoxDecoration(
        color: c.surface,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: c.border),
        boxShadow: c.shadow1,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  title,
                  key: ValueKey('rule-title-${rule.id}'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w800, color: c.text),
                ),
              ),
              const SizedBox(width: 6),
              Text(
                amountText,
                style: TextStyle(fontSize: 14, fontWeight: FontWeight.w800, color: c.text),
              ),
            ],
          ),
          if (meta.isNotEmpty) ...[
            const SizedBox(height: 2),
            Text(
              meta.join(' · '),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w700, color: c.text2),
            ),
          ],
          const SizedBox(height: 4),
          Text(
            recurringScheduleLabel(rule),
            style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w600, color: c.text2),
          ),
          const SizedBox(height: 2),
          Text(
            ended
                ? '已到结束日期，不会再生成新账单'
                : rule.enabled
                    ? '下一期：${occurrenceDateKey(next)}'
                    : '已暂停 · 恢复后从 ${occurrenceDateKey(next)} 这期继续',
            key: ValueKey('rule-next-${rule.id}'),
            style: TextStyle(
              fontSize: 10.5,
              fontWeight: FontWeight.w700,
              color: ended || !rule.enabled ? c.text2 : c.pInk,
            ),
          ),
          if (rule.note.trim().isNotEmpty) ...[
            const SizedBox(height: 2),
            Text(
              rule.note.trim(),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w600, color: c.text2),
            ),
          ],
          const SizedBox(height: 7),
          Row(
            children: [
              if (ended)
                Padding(
                  padding: const EdgeInsets.only(right: 6),
                  child: CandyTag('已结束', background: c.surface2),
                )
              else if (!rule.enabled)
                Padding(
                  padding: const EdgeInsets.only(right: 6),
                  child: CandyTag('已暂停', background: c.surface2),
                ),
              CandySwitch(
                key: ValueKey('rule-enabled-${rule.id}'),
                value: rule.enabled,
                onChanged: onToggle,
                label: rule.enabled ? '周期记账已开启' : '周期记账已暂停',
              ),
              const Spacer(),
              TextButton(
                key: ValueKey('rule-edit-${rule.id}'),
                onPressed: onEdit,
                style: TextButton.styleFrom(
                  minimumSize: const Size(44, 40),
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                child: Text('编辑', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w800, color: c.pInk)),
              ),
              TextButton(
                key: ValueKey('rule-delete-${rule.id}'),
                onPressed: onDelete,
                style: TextButton.styleFrom(
                  minimumSize: const Size(44, 40),
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                child: Text('删除', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w800, color: c.dangerInk)),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _RuleEditDraft {
  const _RuleEditDraft({
    required this.frequency,
    required this.everyN,
    required this.startDate,
    required this.endDate,
    required this.amountCents,
    required this.note,
    required this.title,
    required this.accountId,
    required this.account,
  });

  final RecurringFrequency frequency;
  final int everyN;
  final DateTime startDate;
  final DateTime? endDate;
  final int amountCents;
  final String note;
  final String title;
  final int? accountId;
  final String account;
}

class _RuleEditDialog extends StatefulWidget {
  const _RuleEditDialog({required this.rule, required this.accounts});

  final RecurringRule rule;
  final List<Account> accounts;

  @override
  State<_RuleEditDialog> createState() => _RuleEditDialogState();
}

class _RuleEditDialogState extends State<_RuleEditDialog> {
  late RecurringFrequency _frequency;
  late int _everyN;
  late DateTime _startDate;
  DateTime? _endDate;
  late final TextEditingController _amountCtrl;
  late final TextEditingController _noteCtrl;
  late final TextEditingController _titleCtrl;
  int? _accountId;
  String _account = '';
  String? _error;

  @override
  void initState() {
    super.initState();
    final rule = widget.rule;
    _frequency = rule.frequency;
    _everyN = rule.everyN < 1 ? 1 : rule.everyN;
    _startDate = dateOnly(rule.startDate);
    _endDate = rule.endDate == null ? null : dateOnly(rule.endDate!);
    _amountCtrl = TextEditingController(text: formatCents(rule.amount));
    _noteCtrl = TextEditingController(text: rule.note);
    _titleCtrl = TextEditingController(text: rule.title);
    _accountId = rule.accountId;
    _account = rule.account;
    var matched = false;
    for (final a in widget.accounts) {
      if (a.id == rule.accountId) matched = true;
    }
    if (!matched) {
      _accountId = null;
      for (final a in widget.accounts) {
        if (a.name == rule.account) {
          _accountId = a.id;
          _account = a.name;
          matched = true;
          break;
        }
      }
    }
    // 没有匹配的账户就保持「不指定」，不再悄悄选上第一个账户。
    // （账户文本是老数据/已删除账户时原样保留，用户点「不指定」才清空。）
  }

  @override
  void dispose() {
    _amountCtrl.dispose();
    _noteCtrl.dispose();
    _titleCtrl.dispose();
    super.dispose();
  }

  Future<void> _pickDate({required bool isStart}) async {
    final initial = isStart ? _startDate : (_endDate ?? _startDate);
    final picked = await showDatePicker(
      context: context,
      initialDate: initial,
      firstDate: DateTime(2000),
      lastDate: DateTime(2100),
    );
    if (picked == null || !mounted) return;
    setState(() {
      if (isStart) {
        _startDate = dateOnly(picked);
      } else {
        _endDate = dateOnly(picked);
      }
      _error = null;
    });
  }

  void _save() {
    final cents = parseYuanToCents(_amountCtrl.text);
    if (cents == null || cents <= 0) {
      setState(() => _error = '请输入正确的金额');
      return;
    }
    if (_endDate != null && _endDate!.isBefore(_startDate)) {
      setState(() => _error = '结束日期不能早于开始日期');
      return;
    }
    Navigator.of(context).pop(
      _RuleEditDraft(
        frequency: _frequency,
        everyN: _everyN,
        startDate: _startDate,
        endDate: _endDate,
        amountCents: cents,
        note: _noteCtrl.text.trim(),
        title: _titleCtrl.text.trim(),
        accountId: _accountId,
        account: _account,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return AlertDialog(
      backgroundColor: c.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(22),
        side: BorderSide(color: c.border),
      ),
      title: Text(
        '编辑周期规则',
        style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800, color: c.text),
      ),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              key: const ValueKey('rule-edit-amount'),
              controller: _amountCtrl,
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
              style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: c.text),
              decoration: InputDecoration(
                labelText: '金额（元）',
                labelStyle: TextStyle(fontSize: 11, color: c.text2),
                isDense: true,
                border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
              ),
            ),
            if (widget.accounts.isNotEmpty) ...[
              const SizedBox(height: 10),
              Text('账户', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: c.text2)),
              const SizedBox(height: 4),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  _choiceChip(
                    c,
                    key: const ValueKey('rule-edit-account-none'),
                    label: _accountId == null && _account.trim().isNotEmpty
                        ? '不指定（原：${_account.trim()}）'
                        : '不指定',
                    active: _accountId == null,
                    onTap: () => setState(() {
                      _accountId = null;
                      _account = '';
                    }),
                  ),
                  for (final a in widget.accounts)
                    _choiceChip(
                      c,
                      key: ValueKey('rule-edit-account-${a.id}'),
                      label: a.name,
                      active: _accountId == a.id,
                      onTap: () => setState(() {
                        _accountId = a.id;
                        _account = a.name;
                      }),
                    ),
                ],
              ),
            ],
            const SizedBox(height: 10),
            Text('重复', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: c.text2)),
            const SizedBox(height: 4),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final f in RecurringFrequency.values)
                  _choiceChip(
                    c,
                    key: ValueKey('rule-edit-freq-${f.name}'),
                    label: recurringFrequencyName(f),
                    active: _frequency == f,
                    onTap: () => setState(() => _frequency = f),
                  ),
              ],
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                Text('每', style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700, color: c.text2)),
                const SizedBox(width: 6),
                _stepButton(c, key: const ValueKey('rule-edit-every-dec'), icon: Icons.remove_rounded, onTap: () {
                  if (_everyN > 1) setState(() => _everyN--);
                }),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  child: Text(
                    '$_everyN ${recurringFrequencyUnit(_frequency)}',
                    style: TextStyle(fontSize: 12, fontWeight: FontWeight.w800, color: c.text),
                  ),
                ),
                _stepButton(c, key: const ValueKey('rule-edit-every-inc'), icon: Icons.add_rounded, onTap: () {
                  if (_everyN < 99) setState(() => _everyN++);
                }),
              ],
            ),
            const SizedBox(height: 10),
            Text('起止日期（点日期可修改）', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: c.text2)),
            const SizedBox(height: 4),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                _dateButton(c, key: const ValueKey('rule-edit-start-date'), label: '开始 ${occurrenceDateKey(_startDate)}', onTap: () => _pickDate(isStart: true)),
                _dateButton(c, key: const ValueKey('rule-edit-end-date'), label: _endDate == null ? '不设结束（点此设置）' : '结束 ${occurrenceDateKey(_endDate!)}', onTap: () => _pickDate(isStart: false)),
                if (_endDate != null)
                  _dateButton(c, key: const ValueKey('rule-edit-end-clear'), label: '清除结束', onTap: () => setState(() => _endDate = null)),
              ],
            ),
            const SizedBox(height: 10),
            TextField(
              key: const ValueKey('rule-edit-title'),
              controller: _titleCtrl,
              maxLength: 20,
              style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: c.text),
              decoration: InputDecoration(
                labelText: '标题（可选，留空显示分类名）',
                counterText: '',
                labelStyle: TextStyle(fontSize: 11, color: c.text2),
                isDense: true,
                border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
              ),
            ),
            const SizedBox(height: 10),
            TextField(
              key: const ValueKey('rule-edit-note'),
              controller: _noteCtrl,
              style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: c.text),
              decoration: InputDecoration(
                labelText: '备注（可选）',
                labelStyle: TextStyle(fontSize: 11, color: c.text2),
                isDense: true,
                border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
              ),
            ),
            if (_error != null) ...[
              const SizedBox(height: 8),
              Text(_error!, style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: c.dangerInk)),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text('取消', style: TextStyle(color: c.text2, fontWeight: FontWeight.w700)),
        ),
        FilledButton(
          key: const ValueKey('rule-edit-save'),
          style: FilledButton.styleFrom(backgroundColor: c.primary, foregroundColor: c.onPrimary),
          onPressed: _save,
          child: const Text('保存', style: TextStyle(fontWeight: FontWeight.w800)),
        ),
      ],
    );
  }

  Widget _choiceChip(AppColors c, {required Key key, required String label, required bool active, required VoidCallback onTap}) {
    return Material(
      color: active ? c.primary : c.surface2,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(999),
        side: BorderSide(color: active ? c.primary : c.border),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        key: key,
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 7),
          child: Text(
            label,
            style: TextStyle(fontSize: 11, fontWeight: FontWeight.w800, color: active ? c.onPrimary : c.text2),
          ),
        ),
      ),
    );
  }

  Widget _stepButton(AppColors c, {required Key key, required IconData icon, required VoidCallback onTap}) {
    return Material(
      color: c.surface2,
      shape: const CircleBorder(),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        key: key,
        onTap: onTap,
        child: SizedBox(width: 34, height: 34, child: Icon(icon, size: 17, color: c.text)),
      ),
    );
  }

  Widget _dateButton(AppColors c, {required Key key, required String label, required VoidCallback onTap}) {
    return Material(
      color: c.surface2,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(10),
        side: BorderSide(color: c.border),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        key: key,
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
          child: Text(label, style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: c.text)),
        ),
      ),
    );
  }
}
