import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../ai/ai_draft_store.dart';
import '../../ai/ai_import_job.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_tints.dart';
import '../../core/utils/format.dart';
import '../../core/utils/money.dart';
import '../../core/widgets/candy_widgets.dart';
import '../../data/database/tables.dart';
import '../../data/providers.dart';
import '../../data/repositories/models.dart';
import '../ledgers/ledger_widgets.dart';
import '../ledgers/ledger_writable.dart';

/// 回收站里的账单，跟着账单表变化刷新。
final deletedBillsProvider = StreamProvider.autoDispose<List<DeletedBill>>(
  (ref) => ref.watch(billRepositoryProvider).watchDeletedBills(),
);

/// 还能留多久的说法；[now] 测试时固定。
String trashLeftLabel(DateTime at, DateTime now) {
  final left = at.add(recycleBinKeep).difference(now);
  if (left.inHours >= 24) return '还留 ${(left.inMinutes / (24 * 60)).ceil()} 天';
  if (left.inMinutes >= 60) return '还留 ${left.inHours} 小时';
  return '不到 1 小时就清掉';
}

/// 回收站里一次识别叫什么：认出来的几笔，或者还没识别的几张截图。
String trashedDraftTitle(TrashedDraft t) {
  final drafts = [for (final d in t.json['drafts'] as List? ?? const []) Map<String, dynamic>.from(d as Map)];
  if (drafts.isEmpty) return '${t.images.length} 张还没识别的截图';
  String one(Map<String, dynamic> d) {
    final name = [d['title'], d['merchant']].map((v) => '${v ?? ''}'.trim()).firstWhere((v) => v.isNotEmpty, orElse: () => '');
    final cents = (d['amount_cents'] as num?)?.toInt() ?? 0;
    return [
      if (d['type'] == 'refund') '退款' else if (d['type'] == 'income') '收入',
      if (name.isNotEmpty) name,
      if (cents > 0) formatCents(cents, withSymbol: true),
    ].join(' ');
  }

  final first = one(drafts.first);
  final head = first.isEmpty ? '一笔没认全的' : first;
  return drafts.length == 1 ? head : '$head 等 ${drafts.length} 笔';
}

/// 「我的 › 回收站」：三天内删掉的账单、不要了的识别结果，都能在这里找回来。
class TrashPage extends ConsumerStatefulWidget {
  const TrashPage({super.key, this.now});

  /// 测试时把「现在」固定下来。
  final DateTime Function()? now;

  @override
  ConsumerState<TrashPage> createState() => _TrashPageState();
}

class _TrashPageState extends ConsumerState<TrashPage> {
  late final AiJobsController _jobs = ref.read(aiJobsProvider.notifier);
  List<TrashedDraft> _drafts = const [];
  final _busy = <String>{};

  DateTime get _now => (widget.now ?? DateTime.now)();

  @override
  void initState() {
    super.initState();
    _reload();
  }

  void _reload() => setState(() => _drafts = _jobs.trashed(now: _now));

  Future<void> _run(String id, Future<String?> Function() action) async {
    if (!_busy.add(id)) return;
    setState(() {});
    String? said;
    try {
      said = await action();
    } catch (e) {
      said = '没做成：$e';
    }
    if (!mounted) return;
    _busy.remove(id);
    _reload();
    if (said != null) showAppSnack(context, said);
  }

  Future<void> _restoreDraft(TrashedDraft t) => _run('draft-${t.key}', () async {
    final ok = await _jobs.restoreTrashed(t.key);
    return ok ? '放回去了，在首页的待核对里' : '这一份已经不在了';
  });

  Future<void> _dropDraft(TrashedDraft t) async {
    final c = context.colors;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: c.surface,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: Text('现在就删掉？', style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: c.text)),
        content: Text('截图和认出来的内容都会删掉，找不回来。相册里的原图不受影响。', style: TextStyle(fontSize: 12, color: c.text2, height: 1.5)),
        actions: [
          TextButton(onPressed: () => Navigator.of(ctx).pop(false), child: Text('留着', style: TextStyle(color: c.text2))),
          TextButton(
            key: const ValueKey('trash-drop-confirm'),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text('删掉', style: TextStyle(color: c.dangerInk, fontWeight: FontWeight.w800)),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    await _run('draft-${t.key}', () async {
      _jobs.deleteTrashed(t.key);
      return null;
    });
  }

  Future<void> _restoreBill(DeletedBill b) => _run('bill-${b.bill.id}', () async {
    final n = await ref.read(billRepositoryProvider).restoreBills([b.bill.id]);
    return n > 0 ? '「${b.title}」放回账本了，退款和图片一起回来' : '这笔已经不在回收站里了';
  });

  Widget _section(AppColors c, String title, String about) => Padding(
    padding: const EdgeInsets.fromLTRB(4, 14, 4, 6),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(title, style: TextStyle(fontSize: 13, fontWeight: FontWeight.w800, color: c.text)),
        const SizedBox(height: 2),
        Text(about, style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w600, color: c.text2, height: 1.45)),
      ],
    ),
  );

  Widget _row(
    AppColors c, {
    required String keyName,
    required Widget leading,
    required String title,
    required String detail,
    required DateTime at,
    required VoidCallback? onRestore,
    VoidCallback? onDrop,
  }) => Container(
    key: ValueKey(keyName),
    margin: const EdgeInsets.only(bottom: 8),
    padding: const EdgeInsets.fromLTRB(10, 9, 6, 9),
    decoration: BoxDecoration(
      color: c.surface,
      borderRadius: BorderRadius.circular(14),
      border: Border.all(color: c.border),
    ),
    child: Row(
      children: [
        leading,
        const SizedBox(width: 9),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                title,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w800, color: c.text, height: 1.3),
              ),
              const SizedBox(height: 2),
              Text(
                '$detail · ${trashLeftLabel(at, _now)}',
                style: TextStyle(fontSize: 10, fontWeight: FontWeight.w600, color: c.text2, height: 1.4),
              ),
            ],
          ),
        ),
        if (onDrop != null)
          IconButton(
            key: ValueKey('$keyName-drop'),
            tooltip: '现在就删掉',
            visualDensity: VisualDensity.compact,
            iconSize: 17,
            color: c.text2,
            icon: const Icon(Icons.delete_outline_rounded),
            onPressed: onDrop,
          ),
        TextButton(
          key: ValueKey('$keyName-restore'),
          onPressed: onRestore,
          style: TextButton.styleFrom(
            minimumSize: const Size(0, 30),
            padding: const EdgeInsets.symmetric(horizontal: 8),
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          ),
          child: Text(
            '放回去',
            style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w800, color: onRestore == null ? c.text2 : c.pInk),
          ),
        ),
      ],
    ),
  );

  Widget _thumb(AppColors c, TrashedDraft t) {
    final first = t.images.firstOrNull;
    return ClipRRect(
      borderRadius: BorderRadius.circular(9),
      child: SizedBox(
        width: 38,
        height: 38,
        child: first != null && File(first).existsSync()
            ? Image.file(File(first), fit: BoxFit.cover, cacheWidth: 120, errorBuilder: (_, _, _) => _icon(c, Icons.image_outlined))
            : _icon(c, Icons.image_outlined),
      ),
    );
  }

  Widget _icon(AppColors c, IconData icon) => Container(
    width: 38,
    height: 38,
    decoration: BoxDecoration(color: c.surface2, borderRadius: BorderRadius.circular(9)),
    child: Icon(icon, size: 19, color: c.text2),
  );

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final billsAsync = ref.watch(deletedBillsProvider);
    final bills = billsAsync.value ?? const <DeletedBill>[];
    final writable = ref.watch(ledgerReadOnlyReasonProvider) == null;
    final empty = _drafts.isEmpty && bills.isEmpty && !billsAsync.isLoading;
    return LedgerPageShell(
      title: '回收站',
      children: [
        NoticeBox(
          '删掉的账单、不要了的识别结果先放在这里，留三天，过后自己清掉。'
          '${writable ? '' : '这本账现在不能记账，先看看，恢复以后再放回去。'}',
          key: const ValueKey('trash-about'),
        ),
        if (empty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 60),
            child: Center(
              child: Text(
                '回收站是空的',
                key: const ValueKey('trash-empty'),
                style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: c.text2),
              ),
            ),
          ),
        if (_drafts.isNotEmpty) ...[
          _section(c, '不要了的识别（${_drafts.length}）', '放弃、丢弃、选了不记的截图和认出来的内容。只在这部手机上。放回去以后在首页的待核对里。'),
          for (final t in _drafts)
            _row(
              c,
              keyName: 'trash-draft-${t.key}',
              leading: _thumb(c, t),
              title: trashedDraftTitle(t),
              detail: '${t.at.month}月${t.at.day}日 ${timeLabel(t.at)} 丢的',
              at: t.at,
              onRestore: writable && !_busy.contains('draft-${t.key}') ? () => _restoreDraft(t) : null,
              onDrop: _busy.contains('draft-${t.key}') ? null : () => _dropDraft(t),
            ),
        ],
        if (bills.isNotEmpty) ...[
          _section(c, '删掉的账单（${bills.length}）', '连同它的退款和图片。合并时并掉的几笔也在这里。家人在别的手机上删的同样能找回。'),
          for (final b in bills)
            _row(
              c,
              keyName: 'trash-bill-${b.bill.id}',
              leading: _icon(
                c,
                b.bill.type == BillType.income ? Icons.south_west_rounded : Icons.receipt_long_outlined,
              ),
              title: '${b.title} ${formatCents(b.bill.amount, withSymbol: true)}',
              detail: '${b.bill.occurredAt.month}月${b.bill.occurredAt.day}日的账 · '
                  '${b.deletedAt.month}月${b.deletedAt.day}日 ${timeLabel(b.deletedAt)} 删的',
              at: b.deletedAt,
              onRestore: writable && !_busy.contains('bill-${b.bill.id}') ? () => _restoreBill(b) : null,
            ),
        ],
        const SizedBox(height: 24),
      ],
    );
  }
}
