import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/theme/app_colors.dart';
import '../../core/theme/app_tints.dart';
import '../../core/utils/format.dart';
import '../../core/widgets/candy_widgets.dart';
import '../../data/ledgers/ledger_providers.dart';
import '../../data/providers.dart';
import '../../p2p/conflict_fields.dart';
import '../../p2p/p2p_contracts.dart';
import '../ledgers/ledger_widgets.dart';

/// 两人同时改同一条时被盖掉的内容，可以找回。
class ConflictsPage extends ConsumerStatefulWidget {
  const ConflictsPage({super.key});

  @override
  ConsumerState<ConflictsPage> createState() => _ConflictsPageState();
}

class _ConflictsPageState extends ConsumerState<ConflictsPage> {
  /// 打开页面时还没看过的；标记已看以后仍显示「新」，不然一闪就没了。
  Set<int> _fresh = const {};
  int? _busy;

  @override
  void initState() {
    super.initState();
    final service = ref.read(p2pLedgerServiceProvider);
    if (service == null) return;
    _fresh = {for (final e in service.conflicts) if (e.state == ConflictState.fresh) e.id};
    if (_fresh.isEmpty) return;
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => unawaited(service.markConflictsSeen().catchError((_) {})),
    );
  }

  Future<void> _restore(P2pLedgerService service, ConflictEntry entry) async {
    final ok = await confirmAction(
      context,
      title: entry.keptDeleted ? '恢复这条记录？' : '改用这一版？',
      message: entry.keptDeleted
          ? '这条已经被删除。恢复后会重新出现，并同步到其他设备。'
          : '整条记录会换成被盖掉的那一版，并同步到其他设备。',
      confirmLabel: entry.keptDeleted ? '恢复' : '用这一版',
      danger: false,
    );
    if (!ok || !mounted) return;
    setState(() => _busy = entry.id);
    try {
      await service.restoreConflict(entry.id);
      if (mounted) showAppSnack(context, entry.keptDeleted ? '已恢复' : '已改用这一版');
    } catch (e) {
      if (mounted) showAppSnack(context, friendlyError(e, '没有成功，请重试。'));
    } finally {
      if (mounted) setState(() => _busy = null);
    }
  }

  Map<String, String> _names() => {
    for (final c in ref.watch(categoriesProvider).value ?? const []) c.uuid: c.name,
    for (final t in ref.watch(tagsProvider).value ?? const []) t.uuid: t.name,
    for (final m in ref.watch(membersProvider).value ?? const []) m.uuid: m.name,
    for (final t in ref.watch(itemTypesProvider).value ?? const []) t.uuid: t.name,
  };

  @override
  Widget build(BuildContext context) {
    final service = ref.watch(p2pLedgerServiceProvider);
    if (service == null) {
      return const LedgerPageShell(title: '冲突记录', children: [NotP2pBlock()]);
    }
    final names = _names();
    return ListenableBuilder(
      listenable: service,
      builder: (context, _) {
        final conflicts = service.conflicts;
        return LedgerPageShell(
          title: '冲突记录',
          children: conflicts.isEmpty
              ? const [
                  StatusBlock(
                    icon: Icons.task_alt_rounded,
                    title: '没有冲突',
                    text: '两人同时改同一条记录时，较晚的一版生效，另一版会留在这里，可以找回。',
                  ),
                ]
              : [
                  const BodyText('两人同时改了同一条，较晚的一版已生效。被盖掉的在这里，需要时可以换回来。'),
                  const SizedBox(height: 12),
                  for (final entry in conflicts) ...[
                    _ConflictCard(
                      key: ValueKey('conflict-${entry.id}'),
                      entry: entry,
                      fresh: _fresh.contains(entry.id) || entry.state == ConflictState.fresh,
                      names: names,
                      busy: _busy == entry.id,
                      onRestore: _busy != null ? null : () => _restore(service, entry),
                    ),
                    const SizedBox(height: 10),
                  ],
                  const BodyText('这里只有这台手机发现的冲突，其他手机上的可能不一样。'),
                ],
        );
      },
    );
  }
}

class _ConflictCard extends StatelessWidget {
  const _ConflictCard({
    super.key,
    required this.entry,
    required this.fresh,
    required this.names,
    required this.busy,
    required this.onRestore,
  });

  final ConflictEntry entry;
  final bool fresh;
  final Map<String, String> names;
  final bool busy;
  final VoidCallback? onRestore;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final (:fields, :onlyHidden) = conflictFields(entry, (uuid) => names[uuid]);
    final restored = entry.state == ConflictState.restored;
    return LedgerCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          CardTitle(conflictTitle(entry)),
          const SizedBox(height: 5),
          Wrap(
            spacing: 6,
            runSpacing: 4,
            children: [
              if (restored)
                CandyTag('已换回', background: c.successTint, foreground: c.successInk)
              else if (fresh)
                CandyTag('新', background: c.pTint2, foreground: c.pInk),
              if (entry.keptDeleted) CandyTag('已被删除', background: c.dangerTint, foreground: c.dangerInk),
              CandyTag(shortDateTime(entry.createdAt)),
            ],
          ),
          const SizedBox(height: 10),
          BodyText(
            entry.keptDeleted
                ? '「${deviceName(entry.lostDeviceName)}」改过它，但另一台手机把它删除了。被盖掉的内容：'
                : '「${deviceName(entry.lostDeviceName)}」上的修改被盖掉了。不一样的地方：',
          ),
          const SizedBox(height: 8),
          if (onlyHidden)
            const BodyText('只有显示顺序之类的细节不同。')
          else
            for (final f in fields) _FieldRow(f, deleted: entry.keptDeleted),
          if (!restored) ...[
            const SizedBox(height: 10),
            PageButton(
              key: ValueKey('conflict-restore-${entry.id}'),
              label: busy ? '请稍候…' : (entry.keptDeleted ? '恢复' : '用被盖掉的这一版'),
              icon: Icons.restore_rounded,
              onTap: onRestore,
            ),
          ],
        ],
      ),
    );
  }
}

class _FieldRow extends StatelessWidget {
  const _FieldRow(this.field, {required this.deleted});

  final ConflictField field;
  final bool deleted;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    // 上下排而不是左右两列，长备注和大字体都放得下。
    TextSpan line(String head, String value, Color color) => TextSpan(
      children: [
        TextSpan(text: head, style: TextStyle(color: c.text2)),
        TextSpan(text: value, style: TextStyle(color: color, fontWeight: FontWeight.w800)),
      ],
    );
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(color: c.surface2, borderRadius: BorderRadius.circular(10)),
      child: Text.rich(
        TextSpan(
          children: deleted
              ? [line('${field.label}：', field.lost, c.text)]
              : [
                  line('${field.label}\n', '', c.text2),
                  line('被盖掉的：', field.lost, c.pInk),
                  line('\n现在的：', field.kept, c.text),
                ],
        ),
        style: const TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, height: 1.5),
      ),
    );
  }
}
