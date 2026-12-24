import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/router/app_router.dart';
import '../../core/theme/app_colors.dart';
import '../../core/widgets/candy_widgets.dart';
import '../../data/ledgers/ledger_contracts.dart';
import '../../data/ledgers/ledger_providers.dart';
import '../../sync/convert/convert_contracts.dart';
import 'ledger_widgets.dart';

enum _Stage { choose, planning, preview, running, done, failed }

/// 把一本账的账单并入另一本；来源账本不动。
class LedgerImportPage extends ConsumerStatefulWidget {
  const LedgerImportPage({super.key});

  @override
  ConsumerState<LedgerImportPage> createState() => _LedgerImportPageState();
}

class _LedgerImportPageState extends ConsumerState<LedgerImportPage> {
  _Stage _stage = _Stage.choose;
  String? _sourceId;
  String? _targetId;
  ImportPlan? _plan;
  String _error = '';

  /// 来源成员 → 目标成员；没有键表示还没选，值为 null 表示新建。
  final Map<String, String?> _members = {};

  @override
  void initState() {
    super.initState();
    _targetId = ref.read(ledgerManagerProvider).active.localId;
  }

  void _back() {
    switch (_stage) {
      case _Stage.running:
        showAppSnack(context, '正在并入，请等它做完');
      case _Stage.planning || _Stage.preview || _Stage.failed:
        setState(() => _stage = _Stage.choose);
      case _Stage.choose || _Stage.done:
        leavePage(context);
    }
  }

  Future<void> _preview() async {
    final (source, target) = (_sourceId!, _targetId!);
    setState(() {
      _stage = _Stage.planning;
      _plan = null;
      _members.clear();
    });
    try {
      final plan = await ref.read(ledgerImporterProvider).plan(sourceId: source, targetId: target);
      if (!mounted || _stage != _Stage.planning) return;
      setState(() {
        _plan = plan;
        _stage = _Stage.preview;
      });
    } catch (e) {
      _fail(e, '读取账本时出错了，请重试。');
    }
  }

  void _fail(Object e, String fallback) {
    if (!mounted || (_stage != _Stage.planning && _stage != _Stage.running)) return;
    setState(() {
      _error = friendlyError(e, fallback);
      _stage = _Stage.failed;
    });
  }

  Future<void> _run(LocalLedger source, LocalLedger target) async {
    final plan = _plan!;
    final shared = target.mode != LedgerMode.local;
    final ok = await confirmAction(
      context,
      title: '并入「${target.name}」？',
      message:
          '会往「${target.name}」加入 ${plan.newBills} 笔账单，并入后不能一键撤回。'
          '${shared ? '一起用这本账的人也会看到这些账单。' : ''}'
          '\n\n「${source.name}」保留不动。',
      confirmLabel: '开始并入',
    );
    if (!ok || !mounted) return;
    setState(() => _stage = _Stage.running);
    try {
      await ref
          .read(ledgerImporterProvider)
          .run(sourceId: source.localId, targetId: target.localId, members: Map.of(_members));
      if (mounted) setState(() => _stage = _Stage.done);
    } catch (e) {
      _fail(e, '并入没有完成，请重试。');
    }
  }

  Future<void> _activate(LocalLedger ledger) async {
    try {
      await ref.read(ledgerManagerProvider).activate(ledger.localId);
      if (mounted) context.go(AppRoutes.home);
    } catch (e) {
      if (mounted) showAppSnack(context, friendlyError(e, '切换失败，请重试。'));
    }
  }

  /// 弹出选项；点空白处关闭返回 null，选中返回只有一个元素的列表（元素本身可以是 null）。
  Future<List<String?>?> _pick(String title, List<(String?, String)> options) =>
      showCandySheet<List<String?>>(
        context,
        builder: (ctx) => ConstrainedBox(
          constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(ctx).height * 0.7),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                CardTitle(title),
                for (final (value, label) in options) ...[
                  const SizedBox(height: 8),
                  PageButton(
                    key: ValueKey('pick-${value ?? 'new'}'),
                    label: label,
                    onTap: () => Navigator.of(ctx).pop([value]),
                  ),
                ],
              ],
            ),
          ),
        ),
      );

  @override
  Widget build(BuildContext context) {
    final manager = ref.watch(ledgerManagerProvider);
    return PopScope(
      canPop: _stage == _Stage.choose || _stage == _Stage.done,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _back();
      },
      child: ListenableBuilder(
        listenable: manager,
        builder: (context, _) {
          LocalLedger? find(String? id) => manager.ledgers.where((l) => l.localId == id).firstOrNull;
          final source = find(_sourceId);
          final target = find(_targetId);
          return LedgerPageShell(
            title: '并入另一本账',
            onBack: _back,
            children: switch (_stage) {
              _Stage.choose => _choose(manager.ledgers, source, target),
              _Stage.planning => const [ProgressBlock(title: '正在比对两本账…')],
              _Stage.preview when source != null && target != null => _previewView(source, target),
              _Stage.running => const [
                ProgressBlock(title: '正在并入…', text: '会先备份目标账本，再写入。请不要关闭 App。'),
              ],
              _Stage.done when target != null => [
                StatusBlock(
                  icon: Icons.check_circle_outline_rounded,
                  color: context.colors.success,
                  title: '已并入「${target.name}」',
                  text: '「${source?.name ?? '来源账本'}」保留不动。确认没问题后，可以在「我的账本」里删掉它。',
                  children: [
                    if (target.localId != manager.active.localId)
                      PageButton(
                        key: const ValueKey('import-open-target'),
                        label: '打开「${target.name}」',
                        primary: true,
                        onTap: () => _activate(target),
                      ),
                    PageButton(label: '完成', onTap: () => leavePage(context)),
                  ],
                ),
              ],
              _Stage.failed => [
                StatusBlock(
                  icon: Icons.error_outline_rounded,
                  color: context.colors.danger,
                  title: '没有完成',
                  text: _error,
                  children: [
                    PageButton(
                      key: const ValueKey('import-retry'),
                      label: '重新开始',
                      primary: true,
                      onTap: () => setState(() => _stage = _Stage.choose),
                    ),
                  ],
                ),
              ],
              _ => const [StatusBlock(icon: Icons.menu_book_outlined, title: '这本账已经不在本机了')],
            },
          );
        },
      ),
    );
  }

  List<Widget> _choose(List<LocalLedger> all, LocalLedger? source, LocalLedger? target) {
    if (all.length < 2) {
      return const [
        StatusBlock(
          icon: Icons.merge_rounded,
          title: '本机只有一本账',
          text: '至少要有两本账才能合并。可以先新建、扫码加入，或把备份恢复成一本新账本。',
        ),
      ];
    }
    // 没传完或转化到一半的账本数据不完整，不能参与。
    final sources = all.where(
      (l) => l.localId != _targetId && (l.state == LedgerState.ready || l.state == LedgerState.archived),
    );
    final targets = all.where((l) => l.localId != _sourceId && l.writable);
    String label(LocalLedger l) => '${l.name}（${ledgerModeLabel(l.mode)}）';
    return [
      const BodyText('把一本账里的账单、图片加到另一本里。原来那本保留不动。'),
      const SizedBox(height: 12),
      LedgerCard(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const CardTitle('把哪本账'),
            const SizedBox(height: 8),
            PageButton(
              key: const ValueKey('import-source'),
              label: source == null ? '选择来源账本' : label(source),
              icon: Icons.upload_outlined,
              onTap: () async {
                final picked = await _pick('来源账本', [for (final l in sources) (l.localId, label(l))]);
                if (picked != null && mounted) setState(() => _sourceId = picked.single);
              },
            ),
            const SizedBox(height: 14),
            const CardTitle('并入哪本账'),
            const SizedBox(height: 8),
            PageButton(
              key: const ValueKey('import-target'),
              label: target == null ? '选择目标账本' : label(target),
              icon: Icons.download_outlined,
              onTap: () async {
                final picked = await _pick('目标账本', [for (final l in targets) (l.localId, label(l))]);
                if (picked != null && mounted) setState(() => _targetId = picked.single);
              },
            ),
          ],
        ),
      ),
      if (target != null && !target.writable) ...[
        const SizedBox(height: 10),
        const NoticeBox('目标账本现在不能记账，请换一本。', tone: NoticeTone.warning),
      ],
      const SizedBox(height: 14),
      PageButton(
        key: const ValueKey('import-preview'),
        label: '先预览',
        primary: true,
        onTap: source == null || target == null || !target.writable || source.localId == target.localId
            ? null
            : _preview,
      ),
    ];
  }

  List<Widget> _previewView(LocalLedger source, LocalLedger target) {
    final plan = _plan!;
    final nothing = plan.newBills == 0;
    final ready = plan.sourceMembers.keys.every(_members.containsKey);
    return [
      LedgerCard(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            CardTitle('「${source.name}」→「${target.name}」'),
            const SizedBox(height: 8),
            BodyText('新增 ${plan.newBills} 笔账单', strong: true),
            BodyText(
              '${plan.duplicateBills > 0 ? '${plan.duplicateBills} 笔已经有了，会跳过。\n' : ''}'
              '分类：${plan.matchedCategories} 个对上，新增 ${plan.newCategories} 个。\n'
              '标签：${plan.matchedTags} 个对上，新增 ${plan.newTags} 个。',
            ),
          ],
        ),
      ),
      if (nothing) ...[
        const SizedBox(height: 12),
        const NoticeBox('没有新账单可以并入。'),
      ] else ...[
        const SizedBox(height: 12),
        LedgerCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const CardTitle('这些账是谁记的'),
              const SizedBox(height: 4),
              const BodyText('为来源账本的每个人，选一位目标账本里的成员。'),
              for (final MapEntry(key: uuid, value: name) in plan.sourceMembers.entries) ...[
                const SizedBox(height: 10),
                BodyText('来源里的「$name」', strong: true),
                const SizedBox(height: 4),
                PageButton(
                  key: ValueKey('member-$uuid'),
                  label: !_members.containsKey(uuid)
                      ? '请选择'
                      : _members[uuid] == null
                      ? '新建成员「$name」'
                      : plan.targetMembers[_members[uuid]] ?? '请选择',
                  onTap: () async {
                    final picked = await _pick('「$name」对应谁', [
                      for (final MapEntry(key: id, value: label) in plan.targetMembers.entries)
                        (id, label),
                      (null, '新建成员「$name」'),
                    ]);
                    if (picked != null && mounted) setState(() => _members[uuid] = picked.single);
                  },
                ),
              ],
            ],
          ),
        ),
      ],
      const SizedBox(height: 14),
      PageButton(
        key: const ValueKey('import-run'),
        label: !nothing && !ready ? '请先选好每位成员' : '并入',
        primary: true,
        onTap: nothing || !ready ? null : () => _run(source, target),
      ),
    ];
  }
}
