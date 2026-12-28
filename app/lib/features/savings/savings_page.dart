import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/utils/dates.dart';
import '../../core/router/app_router.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_tints.dart';
import '../../core/utils/money.dart';
import '../../core/widgets/candy_widgets.dart';
import '../../core/widgets/load_failure.dart';
import '../../data/database/app_database.dart';
import '../../data/repositories/edit_conflict.dart';
import '../../data/database/tables.dart';
import '../../data/providers.dart';
import '../../data/repositories/savings_repository.dart';
import '../add_bill/widgets/image_order_grid.dart';
import '../attachments/attachment_images.dart';
import '../ledgers/ledger_widgets.dart';

/// 存钱计划：目标 + 存入/取出流水 + 进度。
class SavingsPage extends ConsumerStatefulWidget {
  const SavingsPage({super.key});

  @override
  ConsumerState<SavingsPage> createState() => _SavingsPageState();
}

class _SavingsPageState extends ConsumerState<SavingsPage> {
  void _back() {
    if (context.canPop()) {
      context.pop();
    } else {
      context.go(AppRoutes.settings);
    }
  }

  String _date(DateTime d) => '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

  int? _daysLeft(DateTime? deadline) {
    if (deadline == null) return null;
    return calendarDaysBetween(DateTime.now(), deadline);
  }

  Future<void> _addGoal() => _askGoal();

  Future<void> _editGoal(SavingsGoalDetail detail) => _askGoal(detail);

  Future<void> _askGoal([SavingsGoalDetail? detail]) async {
    final goal = detail?.goal;
    final initialImages = detail?.attachments ?? const <Attachment>[];
    final nameCtrl = TextEditingController(text: goal?.name ?? '');
    final amountCtrl = TextEditingController(
      text: goal == null ? '' : formatCents(goal.targetAmount),
    );
    final noteCtrl = TextEditingController(text: goal?.note ?? '');
    final images = <DraftImage>[for (final a in initialImages) DraftImage.existing(a)];
    DateTime? deadline = goal?.deadline;
    String? error;
    var saving = false;
    await showDialog<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) {
          final c = ctx.colors;
          Future<void> submit() async {
            if (saving || !mounted) return;
            final name = nameCtrl.text.trim();
            if (name.isEmpty) {
              setDialogState(() => error = '给存钱目标起个名字吧');
              return;
            }
            final cents = parseYuanToCents(amountCtrl.text);
            if (cents == null || cents <= 0) {
              setDialogState(() => error = '请输入正确的目标金额');
              return;
            }
            final draft = List<DraftImage>.of(images);
            final note = noteCtrl.text.trim();
            setDialogState(() {
              saving = true;
              error = null;
            });
            FocusScope.of(ctx).unfocus();
            try {
              final repo = ref.read(savingsRepositoryProvider);
              final mediaStore = ref.read(mediaStoreProvider);
              final attachments = ref.read(attachmentRepositoryProvider);
              final ledger = goal == null ? await ref.read(ledgerRepositoryProvider).getDefaultLedger() : null;
              if (!mounted || !ctx.mounted) return;
              final color = (ref.read(savingsGoalsProvider).value?.length ?? 0) % 4;
              final imported = await importDraftImages(mediaStore: mediaStore, drafts: draft, kind: 'savings');
              if (!mounted || !ctx.mounted) return;
              await repo.db.transaction(() async {
                final int id;
                if (goal == null) {
                  id = await repo.createGoal(
                    ledgerId: ledger!.id, name: name, targetAmountCents: cents,
                    deadline: deadline, note: note, colorSlot: color,
                  );
                } else {
                  id = goal.id;
                  await repo.updateGoal(
                    id: id, expected: goal, name: name, targetAmountCents: cents, deadline: deadline, note: note,
                  );
                }
                await syncDraftAttachments(
                  repo: attachments, mediaStore: mediaStore,
                  ownerType: AttachmentOwnerType.savingsGoal, ownerId: id,
                  originals: initialImages, drafts: draft, kind: 'savings', imported: imported,
                );
              });
            } catch (e) {
              if (ctx.mounted) {
                setDialogState(() {
                  saving = false;
                  error = e is EditConflict ? e.message : (goal == null ? '新建目标失败，请重试' : '保存目标失败，请重试');
                });
              }
              return;
            }
            if (!mounted || !ctx.mounted) return;
            Navigator.of(ctx).pop();
            showAppSnack(context, goal == null ? '已新建存钱目标「$name」' : '已保存目标「$name」');
          }

          final dialog = AlertDialog(
            key: const ValueKey('savings-goal-dialog'),
            backgroundColor: c.surface,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
            title: Text(
              goal == null ? '新建存钱目标' : '编辑存钱目标',
              style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: c.text),
            ),
            content: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  TextField(
                    key: const ValueKey('savings-name-field'),
                    controller: nameCtrl,
                    autofocus: true,
                    maxLength: 20,
                    style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700, color: c.text),
                    decoration: const InputDecoration(
                      hintText: '例如：宝宝教育金 / 旅行基金',
                      counterText: '',
                    ),
                  ),
                  const SizedBox(height: 8),
                  TextField(
                    key: const ValueKey('savings-target-field'),
                    controller: amountCtrl,
                    keyboardType: const TextInputType.numberWithOptions(decimal: true),
                    style: TextStyle(fontSize: 14, fontWeight: FontWeight.w800, color: c.text),
                    decoration: const InputDecoration(
                      hintText: '目标金额（元）',
                      prefixText: '¥ ',
                    ),
                  ),
                  const SizedBox(height: 8),
                  TextField(
                    key: const ValueKey('savings-note-field'),
                    controller: noteCtrl,
                    maxLength: 40,
                    style: TextStyle(fontSize: 13, color: c.text),
                    decoration: const InputDecoration(
                      hintText: '备注（可选）',
                      counterText: '',
                    ),
                  ),
                  const SizedBox(height: 4),
                  Row(
                    children: [
                      Icon(Icons.flag_outlined, size: 15, color: c.text2),
                      const SizedBox(width: 5),
                      Expanded(
                        child: Text(
                          deadline == null ? '不设截止日期' : '目标日期 ${_date(deadline!)}',
                          style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: c.text2),
                        ),
                      ),
                      TextButton(
                        key: const ValueKey('savings-pick-date'),
                        onPressed: () async {
                          final now = DateTime.now();
                          final picked = await showDatePicker(
                            context: ctx,
                            initialDate: deadline ?? DateTime(now.year, now.month + 6, now.day),
                            firstDate: now,
                            lastDate: DateTime(now.year + 30),
                          );
                          if (picked != null) setDialogState(() => deadline = picked);
                        },
                        child: Text('选择日期', style: TextStyle(fontSize: 11, color: c.pInk)),
                      ),
                      if (deadline != null)
                        IconButton(
                          visualDensity: VisualDensity.compact,
                          onPressed: () => setDialogState(() => deadline = null),
                          icon: Icon(Icons.close_rounded, size: 16, color: c.text2),
                        ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  SizedBox(
                    width: 280,
                    child: PendingImagesEditor(
                      key: const ValueKey('savings-images-editor'),
                      images: images,
                      maxImages: 10,
                      title: '目标图片',
                      keyPrefix: 'savings-img',
                      fixedTileWidth: 58,
                      onChanged: (next) {
                        images
                          ..clear()
                          ..addAll(next);
                        setDialogState(() {});
                      },
                    ),
                  ),
                  if (error != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: Text(
                        error!,
                        style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: c.dangerInk),
                      ),
                    ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(),
                child: Text('取消', style: TextStyle(color: c.text2)),
              ),
              TextButton(
                key: const ValueKey('savings-goal-save'),
                onPressed: saving ? null : submit,
                child: Text(saving ? '保存中…' : '保存', style: TextStyle(color: c.pInk, fontWeight: FontWeight.w800)),
              ),
            ],
          );
          return PopScope<void>(
            canPop: !saving,
            child: AbsorbPointer(absorbing: saving, child: dialog),
          );
        },
      ),
    );
  }

  Future<void> _deleteGoal(SavingsGoalDetail detail) async {
    final c = context.colors;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: c.surface,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: Text(
          '删除存钱目标「${detail.goal.name}」？',
          style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: c.text),
        ),
        content: Text(
          '它下面的 ${detail.entries.length} 条存入/取出记录也会一起删除。',
          style: TextStyle(fontSize: 12, color: c.text2, height: 1.5),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text('取消', style: TextStyle(color: c.text2)),
          ),
          TextButton(
            key: const ValueKey('savings-delete-confirm'),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text('删除', style: TextStyle(color: c.dangerInk, fontWeight: FontWeight.w800)),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    try {
      await ref.read(savingsRepositoryProvider).deleteGoal(detail.goal.id);
      if (mounted) showAppSnack(context, '已删除存钱目标');
    } catch (_) {
      if (mounted) showAppSnack(context, '删除失败，请重试');
    }
  }

  Future<void> _openEntrySheet(SavingsGoalDetail detail, {required bool deposit}) async {
    final amountCtrl = TextEditingController();
    final noteCtrl = TextEditingController();
    String? error;
    var saving = false;
    await showDialog<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) {
          final c = ctx.colors;
          Future<void> submit() async {
            if (saving || !mounted) return;
            final cents = parseYuanToCents(amountCtrl.text);
            if (cents == null || cents <= 0) {
              setDialogState(() => error = '请输入正确的金额');
              return;
            }
            setDialogState(() {
              saving = true;
              error = null;
            });
            FocusScope.of(ctx).unfocus();
            try {
              await ref.read(savingsRepositoryProvider).addEntry(
                goalId: detail.goal.id,
                amountCents: deposit ? cents : -cents,
                occurredAt: DateTime.now(),
                note: noteCtrl.text.trim(),
              );
            } catch (e) {
              if (!ctx.mounted) return;
              setDialogState(() {
                saving = false;
                error = switch (e) {
                  SavingsBalanceError(:final availableCents) => availableCents <= 0
                      ? '已经没有可取的了'
                      : '最多能取出 ${formatCents(availableCents, withSymbol: true)}',
                  _ => '保存失败，请重试',
                };
              });
              return;
            }
            if (!mounted || !ctx.mounted) return;
            Navigator.of(ctx).pop();
            showAppSnack(context, '${deposit ? '已存入' : '已取出'} ${formatCents(cents, withSymbol: true)}');
          }

          final dialog = AlertDialog(
            key: const ValueKey('savings-entry-dialog'),
            backgroundColor: c.surface,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
            title: Text(
              '${deposit ? '存入' : '取出'} · ${detail.goal.name}',
              style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: c.text),
            ),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  key: const ValueKey('savings-entry-amount'),
                  controller: amountCtrl,
                  autofocus: true,
                  keyboardType: const TextInputType.numberWithOptions(decimal: true),
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800, color: c.text),
                  decoration: InputDecoration(
                    hintText: '金额（元）',
                    prefixText: '¥ ',
                    errorText: error,
                  ),
                  onSubmitted: (_) => submit(),
                ),
                const SizedBox(height: 8),
                TextField(
                  key: const ValueKey('savings-entry-note'),
                  controller: noteCtrl,
                  maxLength: 30,
                  style: TextStyle(fontSize: 13, color: c.text),
                  decoration: const InputDecoration(hintText: '备注（可选）', counterText: ''),
                ),
              ],
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(),
                child: Text('取消', style: TextStyle(color: c.text2)),
              ),
              TextButton(
                key: const ValueKey('savings-entry-save'),
                onPressed: saving ? null : submit,
                child: Text(
                  saving ? '保存中…' : (deposit ? '存入' : '取出'),
                  style: TextStyle(color: c.pInk, fontWeight: FontWeight.w800),
                ),
              ),
            ],
          );
          return PopScope<void>(
            canPop: !saving,
            child: AbsorbPointer(absorbing: saving, child: dialog),
          );
        },
      ),
    );
  }

  Future<void> _showEntries(SavingsGoalDetail detail) async {
    var deleting = false;
    var failed = false;
    await showCandySheet<void>(
      context,
      builder: (_) => StatefulBuilder(builder: (ctx, update) {
        final c = ctx.colors;
        return ConstrainedBox(
          constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(ctx).height * 0.65),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.only(left: 4, bottom: 8),
                child: Text(
                  '${detail.goal.name} · 流水 ${detail.entries.length} 条',
                  style: TextStyle(fontSize: 13, fontWeight: FontWeight.w800, color: c.text),
                ),
              ),
              if (failed)
                Text('删除失败，请重试', style: TextStyle(color: c.dangerInk)),
              if (detail.entries.isEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 20),
                  child: Text(
                    '还没有存入记录',
                    textAlign: TextAlign.center,
                    style: TextStyle(fontSize: 12, color: c.text2),
                  ),
                )
              else
                Flexible(
                  child: ListView.builder(
                    shrinkWrap: true,
                    itemCount: detail.entries.length,
                    itemBuilder: (_, i) {
                      final e = detail.entries[i];
                      final positive = e.amount >= 0;
                      return Padding(
                        key: ValueKey('savings-entry-${e.id}'),
                        padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 4),
                        child: Row(
                          children: [
                            Icon(
                              positive ? Icons.south_west_rounded : Icons.north_east_rounded,
                              size: 16,
                              color: positive ? c.successInk : c.warningInk,
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    '${positive ? '存入' : '取出'} ${formatCents(e.amount.abs(), withSymbol: true)}',
                                    style: TextStyle(fontSize: 12, fontWeight: FontWeight.w800, color: c.text),
                                  ),
                                  Text(
                                    '${_date(e.occurredAt)}${e.note.trim().isEmpty ? '' : ' · ${e.note.trim()}'}',
                                    style: TextStyle(fontSize: 9.5, fontWeight: FontWeight.w600, color: c.text2),
                                  ),
                                ],
                              ),
                            ),
                            IconButton(
                              visualDensity: VisualDensity.compact,
                              tooltip: '删除这条记录',
                              onPressed: () async {
                                if (deleting || !mounted) return;
                                deleting = true;
                                try {
                                  await ref.read(savingsRepositoryProvider).deleteEntry(e.id);
                                } catch (_) {
                                  deleting = false;
                                  if (ctx.mounted) update(() => failed = true);
                                  return;
                                }
                                if (ctx.mounted && ModalRoute.of(ctx)?.isCurrent == true) {
                                  Navigator.of(ctx).pop();
                                }
                              },
                              icon: Icon(Icons.delete_outline_rounded, size: 16, color: c.text2),
                            ),
                          ],
                        ),
                      );
                    },
                  ),
                ),
            ],
          ),
        );
      }),
    );
  }

  Future<void> _goalActions(SavingsGoalDetail detail) async {
    final action = await showCandySheet<String>(
      context,
      builder: (ctx) => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.only(left: 4, bottom: 8),
            child: Text(
              detail.goal.name,
              style: TextStyle(fontSize: 13, fontWeight: FontWeight.w800, color: ctx.colors.text),
            ),
          ),
          ListTile(
            key: const ValueKey('savings-action-edit'),
            leading: Icon(Icons.edit_outlined, color: ctx.colors.pInk),
            title: const Text('编辑目标'),
            onTap: () => Navigator.of(ctx).pop('edit'),
          ),
          ListTile(
            key: const ValueKey('savings-action-entries'),
            leading: Icon(Icons.receipt_long_outlined, color: ctx.colors.pInk),
            title: Text('查看流水（${detail.entries.length}）'),
            onTap: () => Navigator.of(ctx).pop('entries'),
          ),
          ListTile(
            key: const ValueKey('savings-action-delete'),
            leading: Icon(Icons.delete_outline_rounded, color: ctx.colors.dangerInk),
            title: Text('删除目标', style: TextStyle(color: ctx.colors.dangerInk)),
            onTap: () => Navigator.of(ctx).pop('delete'),
          ),
        ],
      ),
    );
    if (!mounted || action == null) return;
    switch (action) {
      case 'edit':
        await _editGoal(detail);
      case 'entries':
        await _showEntries(detail);
      case 'delete':
        await _deleteGoal(detail);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final async = ref.watch(savingsGoalsProvider);
    final goals = async.value ?? const <SavingsGoalDetail>[];
    final totalTarget = goals.fold<int>(0, (s, g) => s + g.targetCents);
    final totalSaved = goals.fold<int>(0, (s, g) => s + g.savedCents);
    final ratio = totalTarget <= 0 ? 0.0 : (totalSaved / totalTarget).clamp(0.0, 1.0);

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
                          '存钱计划',
                          style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800, color: c.text),
                        ),
                      ),
                    ),
                    if (!async.hasError)
                      CandyPillButton(
                        key: const ValueKey('savings-add'),
                        label: '新建目标',
                        height: 30,
                        onTap: _addGoal,
                      ),
                  ],
                ),
              ),
            ),
            Expanded(
              child: async.hasError
                  ? LoadFailure(
                      message: '存钱目标加载失败',
                      onRetry: () => ref.invalidate(savingsGoalsProvider),
                    )
                  : async.isLoading && goals.isEmpty
                  ? Center(child: CircularProgressIndicator(strokeWidth: 2.5, color: c.primary))
                  : ListView(
                      padding: const EdgeInsets.fromLTRB(16, 6, 16, 24),
                      children: [
                        Container(
                          key: const ValueKey('savings-summary'),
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
                              Text(
                                '全部存钱计划 · ${goals.length} 个目标',
                                style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: c.text2),
                              ),
                              const SizedBox(height: 4),
                              Text(
                                formatCents(totalSaved, withSymbol: true),
                                key: const ValueKey('savings-total-saved'),
                                style: TextStyle(fontSize: 26, fontWeight: FontWeight.w900, color: c.text, height: 1.15),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                '目标 ${formatCents(totalTarget, withSymbol: true)} · 还差 ${formatCents(totalTarget > totalSaved ? totalTarget - totalSaved : 0, withSymbol: true)}',
                                style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w800, color: c.pInk),
                              ),
                              const SizedBox(height: 8),
                              ClipRRect(
                                borderRadius: BorderRadius.circular(999),
                                child: SizedBox(
                                  height: 8,
                                  child: Stack(
                                    children: [
                                      Container(color: c.surface2),
                                      FractionallySizedBox(
                                        widthFactor: ratio <= 0 ? 0 : ratio,
                                        child: Container(color: c.primary),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(height: 14),
                        if (goals.isEmpty)
                          Container(
                            padding: const EdgeInsets.symmetric(vertical: 30, horizontal: 16),
                            decoration: BoxDecoration(
                              color: c.surface,
                              borderRadius: BorderRadius.circular(16),
                              border: Border.all(color: c.border),
                            ),
                            child: Text(
                              '还没有存钱目标，点右上角「新建目标」\n比如给宝宝存教育金、攒旅行基金～',
                              textAlign: TextAlign.center,
                              style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: c.text2, height: 1.55),
                            ),
                          )
                        else
                          for (final g in goals) _buildGoalCard(c, g),
                      ],
                    ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildGoalCard(AppColors c, SavingsGoalDetail g) {
    final saved = g.savedCents;
    final target = g.targetCents;
    final remaining = target - saved;
    final over = saved > target;
    final pct = (g.progress * 100).clamp(0, 100).toStringAsFixed(0);
    final days = _daysLeft(g.goal.deadline);
    final slot = g.goal.colorSlot % 4;
    String dueText = '';
    if (g.goal.deadline != null) {
      if (days == null) {
        dueText = '';
      } else if (days >= 0) {
        dueText = '目标 ${_date(g.goal.deadline!)} · 剩 $days 天';
      } else {
        dueText = '目标 ${_date(g.goal.deadline!)} · 已过 ${-days} 天';
      }
    }
    return Container(
      key: ValueKey('savings-goal-${g.goal.id}'),
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.fromLTRB(14, 12, 10, 10),
      decoration: BoxDecoration(
        color: c.surface,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: c.border),
        boxShadow: c.shadow1,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 34,
                height: 34,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: c.memberBg(slot).withValues(alpha: 0.25),
                  borderRadius: BorderRadius.circular(11),
                ),
                child: Icon(Icons.savings_outlined, size: 18, color: c.pInk),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Flexible(
                          child: Text(
                            g.goal.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w800, color: c.text),
                          ),
                        ),
                        if (g.isCompleted) ...[
                          const SizedBox(width: 6),
                          CandyTag('已达成', background: c.successTint),
                        ],
                      ],
                    ),
                    if (dueText.isNotEmpty || g.goal.note.trim().isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.only(top: 2),
                        child: Text(
                          [
                            if (dueText.isNotEmpty) dueText,
                            if (g.goal.note.trim().isNotEmpty) g.goal.note.trim(),
                          ].join(' · '),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 9.5, fontWeight: FontWeight.w600, color: c.text2),
                        ),
                      ),
                  ],
                ),
              ),
              IconButton(
                key: ValueKey('savings-more-${g.goal.id}'),
                visualDensity: VisualDensity.compact,
                tooltip: '更多',
                onPressed: () => _goalActions(g),
                icon: Icon(Icons.more_horiz_rounded, size: 19, color: c.text2),
              ),
            ],
          ),
          if (g.attachments.isNotEmpty) ...[
            const SizedBox(height: 8),
            AttachImg(
              key: ValueKey('savings-images-${g.goal.id}'),
              attachments: g.attachments,
            ),
          ],
          const SizedBox(height: 8),
          Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Text(
                formatCents(saved, withSymbol: true),
                key: ValueKey('savings-saved-${g.goal.id}'),
                style: TextStyle(fontSize: 18, fontWeight: FontWeight.w900, color: c.text, height: 1.1),
              ),
              const SizedBox(width: 5),
              Text(
                '/ ${formatCents(target, withSymbol: true)}',
                style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w700, color: c.text2),
              ),
              const Spacer(),
              Text(
                over ? '已超额' : '还差 ${formatCents(remaining, withSymbol: true)}',
                style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w800, color: c.pInk),
              ),
            ],
          ),
          if (g.overdrawnCents > 0) ...[
            const SizedBox(height: 6),
            NoticeBox(
              '取出的比存入的多 ${formatCents(g.overdrawnCents, withSymbol: true)}，待核对',
              key: ValueKey('savings-overdrawn-${g.goal.id}'),
              tone: NoticeTone.warning,
            ),
          ],
          const SizedBox(height: 6),
          Row(
            children: [
              Expanded(
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(999),
                  child: SizedBox(
                    height: 8,
                    child: Stack(
                      children: [
                        Container(color: c.surface2),
                        FractionallySizedBox(
                          widthFactor: g.progress <= 0 ? 0 : g.progress,
                          child: Container(color: g.isCompleted ? c.success : c.primary),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Text(
                '$pct%',
                style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w800, color: c.pInk),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: _goalButton(
                  c,
                  key: ValueKey('savings-deposit-${g.goal.id}'),
                  label: '存入',
                  icon: Icons.add_rounded,
                  filled: true,
                  onTap: () => _openEntrySheet(g, deposit: true),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: _goalButton(
                  c,
                  key: ValueKey('savings-withdraw-${g.goal.id}'),
                  label: '取出',
                  icon: Icons.remove_rounded,
                  filled: false,
                  onTap: saved > 0 ? () => _openEntrySheet(g, deposit: false) : null,
                ),
              ),
              if (g.entries.isNotEmpty) ...[
                const SizedBox(width: 8),
                GestureDetector(
                  key: ValueKey('savings-entries-${g.goal.id}'),
                  behavior: HitTestBehavior.opaque,
                  onTap: () => _showEntries(g),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
                    child: Text(
                      '流水 ${g.entries.length}',
                      style: TextStyle(fontSize: 10, fontWeight: FontWeight.w700, color: c.text2),
                    ),
                  ),
                ),
              ],
            ],
          ),
        ],
      ),
    );
  }

  Widget _goalButton(
    AppColors c, {
    required Key key,
    required String label,
    required IconData icon,
    required bool filled,
    VoidCallback? onTap,
  }) {
    final enabled = onTap != null;
    return Opacity(
      opacity: enabled ? 1 : 0.45,
      child: InkWell(
        key: key,
        onTap: onTap,
        borderRadius: BorderRadius.circular(10),
        child: Container(
          height: 34,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: filled ? c.primarySoft : c.surface2,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: filled ? c.pLine : c.border),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 15, color: filled ? c.pInk : c.text2),
              const SizedBox(width: 3),
              Text(
                label,
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w800,
                  color: filled ? c.pInk : c.text2,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}


class AttachImg extends StatelessWidget {
  const AttachImg({super.key, required this.attachments});

  final List<Attachment> attachments;

  @override
  Widget build(BuildContext context) {
    return AttachmentImageStrip(
      attachments: attachments,
      height: 58,
      thumbWidth: 70,
    );
  }
}
