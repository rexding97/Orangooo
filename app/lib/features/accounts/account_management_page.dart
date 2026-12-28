import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../ai/agent_actions.dart';
import '../../core/router/app_router.dart';
import '../../core/theme/theme_controller.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_tints.dart';
import '../../core/utils/account_kind_ui.dart';
import '../../core/utils/money.dart';
import '../../core/widgets/candy_widgets.dart';
import '../../core/widgets/drag_effects.dart';
import '../../core/widgets/load_failure.dart';
import '../../data/database/app_database.dart';
import '../../data/database/tables.dart';
import '../../data/ledgers/ledger_providers.dart';
import '../../data/providers.dart';
import '../../sync/member_label.dart';

class _AccountDraft {
  const _AccountDraft({
    required this.name,
    required this.kind,
    required this.note,
    required this.memberId,
    required this.initialBalanceCents,
    required this.colorSlot,
  });

  /// 没选过就是 null：新建时自动轮一个，编辑时不动。
  final int? colorSlot;
  final String name;
  final AccountKind kind;
  final String note;
  final int? memberId;
  final int initialBalanceCents;
}

class _AccountDragPayload {
  const _AccountDragPayload(this.accountId);

  final int accountId;
}

/// 资产账户管理：列表、新建/编辑、长按拖动排序、停用、删除（有引用时可先迁移）。
class AccountManagementPage extends ConsumerStatefulWidget {
  const AccountManagementPage({super.key});

  @override
  ConsumerState<AccountManagementPage> createState() =>
      _AccountManagementPageState();
}

class _AccountManagementPageState extends ConsumerState<AccountManagementPage> {
  int? _draggingAccountId;

  String _err(Object e) {
    var s = e.toString();
    for (final prefix in ['Bad state: ', 'Invalid argument(s): ', 'Exception: ']) {
      if (s.startsWith(prefix)) {
        s = s.substring(prefix.length);
        break;
      }
    }
    return s;
  }

  void _back() {
    if (context.canPop()) {
      context.pop();
    } else {
      context.go(AppRoutes.settings);
    }
  }

  Future<void> _openEdit([Account? account]) async {
    final members = ref.read(membersProvider).value ?? const <Member>[];
    final myMemberUuid = ref.read(ledgerIdentityProvider).memberUuid;
    final draft = await showDialog<_AccountDraft>(
      context: context,
      builder: (_) => _AccountEditDialog(
        initial: account,
        members: members,
        myMemberUuid: myMemberUuid,
      ),
    );
    if (draft == null || !mounted) return;
    try {
      final repo = ref.read(accountRepositoryProvider);
      if (account == null) {
        final ledger = await ref.read(ledgerRepositoryProvider).getDefaultLedger();
        final existing = await repo.getAccounts();
        await repo.createAccount(
          ledgerId: ledger.id,
          name: draft.name,
          kind: draft.kind,
          note: draft.note,
          memberId: draft.memberId,
          initialBalanceCents: draft.initialBalanceCents,
          colorSlot: draft.colorSlot ?? existing.length % AccountKindIcon.colorCount,
        );
        if (mounted) showAppSnack(context, '已新建账户「${draft.name}」');
      } else {
        await repo.updateAccount(
          id: account.id,
          name: draft.name,
          kind: draft.kind,
          note: draft.note,
          memberId: draft.memberId,
          initialBalanceCents: draft.initialBalanceCents,
          colorSlot: draft.colorSlot,
        );
        if (mounted) {
          showAppSnack(
            context,
            draft.name == account.name
                ? '已保存账户「${draft.name}」'
                : '已保存；关联账单里的账户名也已同步改名',
          );
        }
      }
    } catch (e) {
      if (mounted) showAppSnack(context, '保存账户失败：${_err(e)}');
    }
  }

  Future<void> _toggleArchived(Account account) async {
    try {
      await ref
          .read(accountRepositoryProvider)
          .setArchived(account.id, !account.archived);
      if (mounted) {
        showAppSnack(
          context,
          account.archived ? '已重新启用账户「${account.name}」' : '已停用账户「${account.name}」，记账时不再出现',
        );
      }
    } catch (e) {
      if (mounted) showAppSnack(context, '操作失败：${_err(e)}');
    }
  }

  Future<void> _deleteAccount(Account account) async {
    final repo = ref.read(accountRepositoryProvider);
    var billCount = 0;
    var ruleCount = 0;
    try {
      billCount = await repo.countBillsUsingAccount(account.id);
      ruleCount = await repo.countRulesUsingAccount(account.id);
    } catch (e) {
      if (mounted) showAppSnack(context, '读取引用数量失败：${_err(e)}');
      return;
    }
    if (!mounted) return;

    if (billCount == 0 && ruleCount == 0) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) {
          final c = ctx.colors;
          return AlertDialog(
            backgroundColor: c.surface,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
            title: Text(
              '删除账户「${account.name}」？',
              style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: c.text),
            ),
            content: Text(
              '这个账户没有关联的账单或周期规则，删除后不可恢复。',
              style: TextStyle(fontSize: 12, color: c.text2, height: 1.5),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(false),
                child: Text('取消', style: TextStyle(color: c.text2)),
              ),
              TextButton(
                key: const ValueKey('account-delete-confirm'),
                onPressed: () => Navigator.of(ctx).pop(true),
                child: Text(
                  '删除',
                  style: TextStyle(color: c.dangerInk, fontWeight: FontWeight.w800),
                ),
              ),
            ],
          );
        },
      );
      if (ok != true || !mounted) return;
      try {
        await repo.deleteAccount(account.id);
        if (mounted) showAppSnack(context, '已删除账户「${account.name}」');
      } catch (e) {
        if (mounted) showAppSnack(context, '删除账户失败：${_err(e)}');
      }
      return;
    }

    final parts = <String>[
      if (billCount > 0) '$billCount 笔账单',
      if (ruleCount > 0) '$ruleCount 条周期规则',
    ];
    final action = await showDialog<String>(
      context: context,
      builder: (ctx) {
        final c = ctx.colors;
        return AlertDialog(
          backgroundColor: c.surface,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
          title: Text(
            '账户「${account.name}」还有 ${parts.join('、')} 在使用',
            style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: c.text),
          ),
          content: Text(
            '可以直接停用（历史账单照常显示，记账时不再出现），也可以先把它们迁移到另一个账户再删除。',
            style: TextStyle(fontSize: 12, color: c.text2, height: 1.5),
          ),
          actions: [
            TextButton(
              key: const ValueKey('account-delete-cancel'),
              onPressed: () => Navigator.of(ctx).pop(),
              child: Text('取消', style: TextStyle(color: c.text2)),
            ),
            TextButton(
              key: const ValueKey('account-delete-archive'),
              onPressed: () => Navigator.of(ctx).pop('archive'),
              child: Text(
                '改为停用',
                style: TextStyle(color: c.pInk, fontWeight: FontWeight.w800),
              ),
            ),
            TextButton(
              key: const ValueKey('account-delete-migrate'),
              onPressed: () => Navigator.of(ctx).pop('migrate'),
              child: Text(
                '迁移并删除',
                style: TextStyle(color: c.dangerInk, fontWeight: FontWeight.w800),
              ),
            ),
          ],
        );
      },
    );
    if (!mounted || action == null) return;
    if (action == 'archive') {
      if (!account.archived) await _toggleArchived(account);
      return;
    }
    if (action == 'migrate') {
      final all = ref.read(accountsProvider).value ?? const <Account>[];
      final targets = all
          .where((a) => a.id != account.id && !a.archived)
          .toList();
      if (targets.isEmpty) {
        showAppSnack(context, '没有其他可用账户，请先新建一个账户再迁移');
        return;
      }
      final targetId = await showCandySheet<int>(
        context,
        builder: (ctx) => Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Text(
                '把 ${parts.join('、')} 迁移到…',
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w800,
                  color: ctx.colors.text,
                ),
              ),
            ),
            for (final t in targets)
              InkWell(
                key: ValueKey('account-migrate-target-${t.id}'),
                onTap: () => Navigator.of(ctx).pop(t.id),
                borderRadius: BorderRadius.circular(12),
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 6),
                  child: Row(
                    children: [
                      AccountKindIcon(t.kind, size: 24, colorSlot: t.colorSlot),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          t.name,
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w700,
                            color: ctx.colors.text,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            const SizedBox(height: 4),
          ],
        ),
      );
      if (targetId == null || !mounted) return;
      try {
        final moved = await repo.migrateAccount(fromId: account.id, toId: targetId);
        await repo.deleteAccount(account.id);
        if (mounted) {
          final target = all.firstWhere((a) => a.id == targetId);
          showAppSnack(
            context,
            '已迁移 $moved 笔账单到「${target.name}」并删除账户「${account.name}」',
          );
        }
      } catch (e) {
        if (mounted) showAppSnack(context, '迁移失败：${_err(e)}');
      }
    }
  }

  Future<void> _openActions(Account account) async {
    final action = await showCandySheet<String>(
      context,
      builder: (ctx) {
        final c = ctx.colors;
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(4, 0, 4, 8),
              child: Row(
                children: [
                  AccountKindIcon(account.kind, size: 32, colorSlot: account.colorSlot),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          account.name,
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w800,
                            color: c.text,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          '${accountKindLabel(account.kind)}${account.note.trim().isEmpty ? '' : ' · ${account.note.trim()}'}${account.archived ? ' · 已停用' : ''}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 9.5,
                            fontWeight: FontWeight.w600,
                            color: c.text2,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            _ActionRow(
              icon: Icons.receipt_long_outlined,
              label: '查看账单',
              subtitle: '按「本月 / 全部」看支出、收入和结余',
              onTap: () => Navigator.of(ctx).pop('detail'),
            ),
            _ActionRow(
              icon: Icons.edit_outlined,
              label: '编辑账户',
              subtitle: '改名会同步更新关联账单里的账户名',
              onTap: () => Navigator.of(ctx).pop('edit'),
            ),
            _ActionRow(
              icon: account.archived
                  ? Icons.visibility_outlined
                  : Icons.visibility_off_outlined,
              label: account.archived ? '重新启用' : '停用账户',
              subtitle: account.archived
                  ? '重新出现在记账的账户选择里'
                  : '停用后记账时不再出现，历史账单照常显示',
              onTap: () => Navigator.of(ctx).pop('toggle'),
            ),
            _ActionRow(
              icon: Icons.delete_outline_rounded,
              label: '删除账户',
              subtitle: '有账单引用时可先迁移，或改为停用',
              danger: true,
              onTap: () => Navigator.of(ctx).pop('delete'),
            ),
            const SizedBox(height: 4),
            _ActionRow(
              icon: Icons.close_rounded,
              label: '取消',
              onTap: () => Navigator.of(ctx).pop(),
            ),
          ],
        );
      },
    );
    if (!mounted || action == null) return;
    switch (action) {
      case 'detail':
        context.push(AppRoutes.accountDetailPath(account.id));
      case 'edit':
        await _openEdit(account);
      case 'toggle':
        await _toggleArchived(account);
      case 'delete':
        await _deleteAccount(account);
    }
  }

  Future<void> _reorder(int draggedId, int targetId) async {
    final all = ref.read(accountsProvider).value ?? const <Account>[];
    final active = all.where((a) => !a.archived).toList();
    final ids = active.map((a) => a.id).toList();
    final oldIndex = ids.indexOf(draggedId);
    final targetIndex = ids.indexOf(targetId);
    if (oldIndex < 0 || targetIndex < 0 || oldIndex == targetIndex) return;
    ids.removeAt(oldIndex);
    ids.insert(targetIndex.clamp(0, ids.length), draggedId);
    try {
      await ref.read(accountRepositoryProvider).reorderAccounts(ids);
    } catch (e) {
      if (mounted) showAppSnack(context, '拖动排序失败：${_err(e)}');
    }
  }

  /// 记一笔没选账户、AI 也没认出账户时用哪个。
  Widget _buildDefaultAccount(AppColors c, List<Account> active) {
    final prefs = ref.read(sharedPreferencesProvider);
    final savedId = prefs.getInt(AgentActionExecutor.defaultAccountKey);
    final current = active.any((a) => a.id == savedId) ? savedId : null;
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 0, 4, 10),
      child: Row(
        children: [
          Text(
            '默认账户',
            style: TextStyle(fontSize: 13, fontWeight: FontWeight.w800, color: c.text),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: DropdownButton<int?>(
              key: const ValueKey('default-account'),
              value: current,
              isExpanded: true,
              underline: const SizedBox.shrink(),
              style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: c.pInk),
              items: [
                const DropdownMenuItem<int?>(value: null, child: Text('列表里的第一个')),
                for (final a in active) DropdownMenuItem<int?>(value: a.id, child: Text(a.name)),
              ],
              onChanged: (id) async {
                if (id == null) {
                  await prefs.remove(AgentActionExecutor.defaultAccountKey);
                } else {
                  await prefs.setInt(AgentActionExecutor.defaultAccountKey, id);
                }
                if (mounted) setState(() {});
              },
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final async = ref.watch(accountsProvider);
    final all = async.value ?? const <Account>[];
    final active = all.where((a) => !a.archived).toList();
    final archived = all.where((a) => a.archived).toList();
    final members = ref.watch(membersProvider).value ?? const <Member>[];
    final memberById = {for (final m in members) m.id: m};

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
                      onTap: _back,
                    ),
                    Expanded(
                      child: Center(
                        child: Text(
                          '资产账户',
                          style: TextStyle(
                            fontSize: 17,
                            fontWeight: FontWeight.w800,
                            color: c.text,
                          ),
                        ),
                      ),
                    ),
                    CandyPillButton(
                      label: '完成',
                      height: 30,
                      onTap: _back,
                    ),
                  ],
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 2, 20, 8),
              child: Text(
                '点账户查看账单和概览，点右侧「⋯」编辑 / 停用 / 删除；长按可拖动排序。',
                style: TextStyle(
                  fontSize: 10,
                  fontWeight: FontWeight.w600,
                  color: c.text2,
                  height: 1.45,
                ),
              ),
            ),
            Expanded(
              child: async.hasError
                  ? LoadFailure(
                      message: '账户加载失败',
                      onRetry: () => ref.invalidate(accountsProvider),
                    )
                  : async.isLoading && all.isEmpty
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
                  : ListView(
                      padding: const EdgeInsets.fromLTRB(16, 0, 16, 20),
                      children: [
                        if (active.isNotEmpty) _buildDefaultAccount(c, active),
                        if (active.isEmpty && archived.isEmpty)
                          Padding(
                            padding: const EdgeInsets.symmetric(vertical: 50),
                            child: Text(
                              '还没有账户，点下面新建一个吧',
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                                color: c.text2,
                              ),
                            ),
                          ),
                        for (final account in active)
                          _buildRow(
                            account,
                            member: account.memberId == null
                                ? null
                                : memberById[account.memberId],
                            draggable: true,
                          ),
                        if (archived.isNotEmpty) ...[
                          const SizedBox(height: 12),
                          Padding(
                            padding: const EdgeInsets.only(left: 4, bottom: 6),
                            child: Text(
                              '已停用（记账时不再出现，历史账单照常显示）',
                              style: TextStyle(
                                fontSize: 10,
                                fontWeight: FontWeight.w700,
                                color: c.text2,
                              ),
                            ),
                          ),
                          for (final account in archived)
                            _buildRow(
                              account,
                              member: account.memberId == null
                                  ? null
                                  : memberById[account.memberId],
                              draggable: false,
                            ),
                        ],
                        const SizedBox(height: 10),
                        GestureDetector(
                          key: const ValueKey('add-account-button'),
                          behavior: HitTestBehavior.opaque,
                          onTap: () => _openEdit(),
                          child: Container(
                            height: 40,
                            decoration: BoxDecoration(
                              color: c.pTint,
                              borderRadius: BorderRadius.circular(12),
                              border: Border.all(color: c.pLine),
                            ),
                            child: Center(
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(Icons.add_rounded, size: 16, color: c.pInk),
                                  const SizedBox(width: 4),
                                  Text(
                                    '新建账户',
                                    style: TextStyle(
                                      fontSize: 12,
                                      fontWeight: FontWeight.w800,
                                      color: c.pInk,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildRow(
    Account account, {
    required Member? member,
    required bool draggable,
  }) {
    final c = context.colors;
    final row = _AccountRow(
      account: account,
      memberLabel: member?.name ?? '共用',
      onTap: () => context.push(AppRoutes.accountDetailPath(account.id)),
      onActions: () => _openActions(account),
    );
    if (!draggable) {
      return Padding(
        key: ValueKey('account-row-${account.id}'),
        padding: const EdgeInsets.only(bottom: 8),
        child: row,
      );
    }
    return Padding(
      key: ValueKey('account-row-${account.id}'),
      padding: const EdgeInsets.only(bottom: 8),
      child: DragTarget<_AccountDragPayload>(
        onWillAcceptWithDetails: (details) => details.data.accountId != account.id,
        onAcceptWithDetails: (details) => _reorder(details.data.accountId, account.id),
        builder: (context, candidates, rejected) {
          final hovering = candidates.isNotEmpty;
          final rejectedActive = rejected.isNotEmpty && !hovering;
          final anyDragging =
              _draggingAccountId != null && _draggingAccountId != account.id;
          return LongPressDraggable<_AccountDragPayload>(
            data: _AccountDragPayload(account.id),
            delay: const Duration(milliseconds: 240),
            onDragStarted: () {
              HapticFeedback.selectionClick();
              if (mounted) setState(() => _draggingAccountId = account.id);
            },
            onDragEnd: (_) {
              if (mounted) setState(() => _draggingAccountId = null);
            },
            feedback: Material(
              color: Colors.transparent,
              child: DragLiftFeedback(
                radius: 12,
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                  decoration: BoxDecoration(
                    color: c.surface,
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: c.primary, width: 1.5),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      AccountKindIcon(account.kind, size: 22, colorSlot: account.colorSlot),
                      const SizedBox(width: 5),
                      Text(
                        account.name,
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w800,
                          color: c.text,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            childWhenDragging: Opacity(opacity: 0.28, child: row),
            child: DragTargetShell(
              hovering: hovering,
              rejected: rejectedActive,
              anyDragging: anyDragging,
              radius: 14,
              padding: const EdgeInsets.all(1.5),
              hoverScale: 1.025,
              child: row,
            ),
          );
        },
      ),
    );
  }
}

class _AccountRow extends StatelessWidget {
  const _AccountRow({
    required this.account,
    required this.memberLabel,
    required this.onTap,
    required this.onActions,
  });

  final Account account;
  final String memberLabel;
  final VoidCallback onTap;
  final VoidCallback onActions;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final note = account.note.trim();
    return Material(
      color: c.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: c.border),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(10, 7, 4, 7),
          child: Row(
            children: [
              AccountKindIcon(account.kind, size: 36, colorSlot: account.colorSlot),
              const SizedBox(width: 9),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Flexible(
                          child: Text(
                            account.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w800,
                              color: account.archived ? c.text2 : c.text,
                            ),
                          ),
                        ),
                        if (account.archived) ...[
                          const SizedBox(width: 5),
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                            decoration: BoxDecoration(
                              color: c.surface2,
                              borderRadius: BorderRadius.circular(999),
                            ),
                            child: Text(
                              '已停用',
                              style: TextStyle(
                                fontSize: 8.5,
                                fontWeight: FontWeight.w800,
                                color: c.text2,
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                    const SizedBox(height: 2),
                    Text(
                      // 期初余额放在备注前面：备注较长时被截断的是备注，而不是金额。
                      '${accountKindLabel(account.kind)} · $memberLabel · 期初 ${formatCents(account.initialBalance, withSymbol: true)}${note.isEmpty ? '' : ' · $note'}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 9.5,
                        fontWeight: FontWeight.w600,
                        color: c.text2,
                      ),
                    ),
                  ],
                ),
              ),
              GestureDetector(
                key: ValueKey('account-actions-${account.id}'),
                behavior: HitTestBehavior.opaque,
                onTap: onActions,
                child: Tooltip(
                  message: '编辑 / 停用 / 删除',
                  child: Padding(
                    padding: const EdgeInsets.all(11),
                    child: Icon(Icons.more_horiz_rounded, size: 19, color: c.text2),
                  ),
                ),
              ),
              Icon(
                Icons.drag_indicator_rounded,
                size: 14,
                color: c.text2.withValues(alpha: 0.45),
              ),
              const SizedBox(width: 2),
            ],
          ),
        ),
      ),
    );
  }
}

class _AccountEditDialog extends StatefulWidget {
  const _AccountEditDialog({
    this.initial,
    required this.members,
    required this.myMemberUuid,
  });

  final Account? initial;
  final List<Member> members;
  final String? myMemberUuid;

  @override
  State<_AccountEditDialog> createState() => _AccountEditDialogState();
}

class _AccountEditDialogState extends State<_AccountEditDialog> {
  late final TextEditingController _nameCtrl;
  late final TextEditingController _noteCtrl;
  late final TextEditingController _balanceCtrl;
  late AccountKind _kind;
  int? _memberId;
  String? _error;
  int? _colorSlot;

  @override
  void initState() {
    super.initState();
    final initial = widget.initial;
    _nameCtrl = TextEditingController(text: initial?.name ?? '');
    _noteCtrl = TextEditingController(text: initial?.note ?? '');
    _balanceCtrl = TextEditingController(
      text: initial == null || initial.initialBalance == 0
          ? ''
          : formatCents(initial.initialBalance),
    );
    _kind = initial?.kind ?? AccountKind.wechat;
    _memberId = initial?.memberId;
    _colorSlot = initial == null ? null : initial.colorSlot % AccountKindIcon.colorCount;
  }

  @override
  void dispose() {
    _nameCtrl.dispose();
    _noteCtrl.dispose();
    _balanceCtrl.dispose();
    super.dispose();
  }

  int? _parseSignedCents(String input) {
    final t = input.trim();
    if (t.isEmpty) return 0;
    final negative = t.startsWith('-');
    final body = negative ? t.substring(1).trim() : t;
    final cents = parseYuanToCents(body);
    if (cents == null) return null;
    return negative ? -cents : cents;
  }

  void _save() {
    final name = _nameCtrl.text.trim();
    if (name.isEmpty) {
      setState(() => _error = '请填写账户名称');
      return;
    }
    final balance = _parseSignedCents(_balanceCtrl.text);
    if (balance == null) {
      setState(() => _error = '期初余额格式不正确，例如 100、-50.5');
      return;
    }
    Navigator.of(context).pop(
      _AccountDraft(
        name: name,
        kind: _kind,
        note: _noteCtrl.text.trim(),
        memberId: _memberId,
        initialBalanceCents: balance,
        colorSlot: _colorSlot,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final isEdit = widget.initial != null;
    return AlertDialog(
      backgroundColor: c.surface,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(22)),
      title: Text(
        isEdit ? '编辑账户' : '新建账户',
        style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800, color: c.text),
      ),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              key: const ValueKey('account-name-field'),
              controller: _nameCtrl,
              autofocus: !isEdit,
              style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: c.text),
              decoration: InputDecoration(
                labelText: '账户名称',
                hintText: '例如：微信支付、招行储蓄卡',
                labelStyle: TextStyle(fontSize: 11, color: c.text2),
                isDense: true,
                border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
              ),
            ),
            const SizedBox(height: 10),
            Text('类型', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: c.text2)),
            const SizedBox(height: 4),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final kind in AccountKind.values)
                  _ChoiceChip(
                    key: ValueKey('account-kind-${kind.name}'),
                    label: accountKindLabel(kind),
                    leading: AccountKindIcon(kind, size: 24),
                    active: _kind == kind,
                    onTap: () => setState(() => _kind = kind),
                  ),
              ],
            ),
            const SizedBox(height: 10),
            Text('颜色（同类型的几个账户靠它分开）', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: c.text2)),
            const SizedBox(height: 4),
            Wrap(
              spacing: 10,
              children: [
                for (var slot = 0; slot < AccountKindIcon.colorCount; slot++)
                  Semantics(
                    container: true,
                    button: true,
                    selected: _colorSlot == slot,
                    label: '颜色 ${slot + 1}',
                    child: InkWell(
                      key: ValueKey('account-color-$slot'),
                      customBorder: const CircleBorder(),
                      onTap: () => setState(() => _colorSlot = slot),
                      child: Container(
                        padding: const EdgeInsets.all(3),
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          border: Border.all(
                            color: _colorSlot == slot ? c.primary : Colors.transparent,
                            width: 2,
                          ),
                        ),
                        child: AccountKindIcon(_kind, size: 34, colorSlot: slot),
                      ),
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 10),
            TextField(
              key: const ValueKey('account-note-field'),
              controller: _noteCtrl,
              style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: c.text),
              decoration: InputDecoration(
                labelText: '备注（可选，如卡号尾号）',
                hintText: '例如：招行 1234',
                labelStyle: TextStyle(fontSize: 11, color: c.text2),
                isDense: true,
                border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
              ),
            ),
            const SizedBox(height: 10),
            Text('归属成员', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: c.text2)),
            const SizedBox(height: 4),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                _ChoiceChip(
                  key: const ValueKey('account-member-shared'),
                  label: '共用',
                  active: _memberId == null,
                  onTap: () => setState(() => _memberId = null),
                ),
                for (final m in widget.members)
                  _ChoiceChip(
                    key: ValueKey('account-member-${m.id}'),
                    label: memberDisplayName(m, widget.myMemberUuid),
                    active: _memberId == m.id,
                    onTap: () => setState(() => _memberId = m.id),
                  ),
              ],
            ),
            const SizedBox(height: 10),
            TextField(
              key: const ValueKey('account-initial-balance'),
              controller: _balanceCtrl,
              keyboardType: const TextInputType.numberWithOptions(decimal: true, signed: true),
              style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: c.text),
              decoration: InputDecoration(
                labelText: '期初余额（元，可为负，可不填）',
                hintText: '0.00',
                labelStyle: TextStyle(fontSize: 11, color: c.text2),
                isDense: true,
                border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
              ),
            ),
            if (_error != null) ...[
              const SizedBox(height: 8),
              Text(
                _error!,
                style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: c.dangerInk),
              ),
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
          key: const ValueKey('account-edit-save'),
          style: FilledButton.styleFrom(
            backgroundColor: c.primary,
            foregroundColor: c.onPrimary,
          ),
          onPressed: _save,
          child: const Text('保存', style: TextStyle(fontWeight: FontWeight.w800)),
        ),
      ],
    );
  }
}

class _ChoiceChip extends StatelessWidget {
  const _ChoiceChip({
    super.key,
    required this.label,
    required this.active,
    required this.onTap,
    this.leading,
  });

  final String label;
  final Widget? leading;
  final bool active;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Material(
      color: active ? c.primary : c.surface2,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(999),
        side: BorderSide(color: active ? c.primary : c.border),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: EdgeInsets.fromLTRB(leading == null ? 11 : 5, leading == null ? 7 : 4, 11, leading == null ? 7 : 4),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (leading != null) ...[leading!, const SizedBox(width: 5)],
              Text(
                label,
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w700,
                  color: active ? c.onPrimary : c.text,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ActionRow extends StatelessWidget {
  const _ActionRow({
    required this.icon,
    required this.label,
    this.subtitle,
    this.danger = false,
    this.onTap,
  });

  final IconData icon;
  final String label;
  final String? subtitle;
  final bool danger;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final fg = danger ? c.dangerInk : c.text;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(12),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 10),
        child: Row(
          children: [
            Container(
              width: 30,
              height: 30,
              decoration: BoxDecoration(
                color: danger ? c.dangerTint : c.surface2,
                borderRadius: BorderRadius.circular(9),
              ),
              child: Icon(icon, size: 17, color: fg),
            ),
            const SizedBox(width: 9),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    label,
                    style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w800, color: fg),
                  ),
                  if (subtitle != null) ...[
                    const SizedBox(height: 1),
                    Text(
                      subtitle!,
                      style: TextStyle(fontSize: 9.5, fontWeight: FontWeight.w600, color: c.text2),
                    ),
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
