import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../ai/ai_import_job.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_tints.dart';
import '../../core/utils/money.dart';
import '../../core/widgets/candy_widgets.dart';
import '../../core/widgets/themed_svg.dart';

/// 主页顶部的 AI 识别任务条：识别中 / 待确认 / 失败，点一下进入草稿页。
/// 先留着的（包括重启前没确认的）合成一行「有 N 笔待核对」。
class AiJobsStrip extends ConsumerWidget {
  const AiJobsStrip({super.key, required this.onOpen});

  final void Function(int jobId) onOpen;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final jobs = ref.watch(aiJobsProvider);
    if (jobs.isEmpty) return const SizedBox.shrink();
    final c = context.colors;
    final parked = [
      for (final job in jobs)
        if (job.parked && job.status == AiJobStatus.ready) job,
    ];
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
      child: Column(
        children: [for (final job in jobs)
            if (!parked.contains(job)) _row(context, ref, c, job),
          if (parked.isNotEmpty) _parkedRow(context, ref, c, parked),
        ],
      ),
    );
  }

  static int _count(List<AiJob> jobs) => jobs.fold(0, (sum, j) => sum + (j.drafts?.length ?? 0));

  Widget _parkedRow(BuildContext context, WidgetRef ref, AppColors c, List<AiJob> parked) {
    final single = parked.length == 1;
    return Material(
      color: c.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: c.pLine),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        key: const ValueKey('ai-parked'),
        onTap: () => single ? onOpen(parked.single.id) : _pickParked(context),
        child: SizedBox(
          height: 46,
          child: Row(
            children: [
              const SizedBox(width: 12),
              Icon(Icons.fact_check_outlined, size: 19, color: c.pInk),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '${_count(parked)} 笔待核对',
                  style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w800, color: c.text),
                ),
              ),
              if (single)
                IconButton(
                  key: ValueKey('ai-job-dismiss-${parked.single.id}'),
                  tooltip: '丢弃',
                  icon: Icon(Icons.close_rounded, size: 18, color: c.text2),
                  onPressed: () => _confirmDismiss(context, ref, parked.single),
                )
              else
                Padding(
                  padding: const EdgeInsets.only(right: 10),
                  child: Icon(Icons.chevron_right_rounded, size: 20, color: c.text2),
                ),
            ],
          ),
        ),
      ),
    );
  }

  /// 有好几次识别都留着时，先选看哪一次。
  Future<void> _pickParked(BuildContext context) async {
    final id = await showCandySheet<int>(
      context,
      builder: (ctx) => Consumer(
        builder: (ctx, ref, _) {
          final c = ctx.colors;
          final parked = [
            for (final j in ref.watch(aiJobsProvider))
              if (j.parked && j.status == AiJobStatus.ready) j,
          ];
          return ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 440),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(4, 0, 4, 8),
                  child: Text(
                    '${_count(parked)} 笔待核对',
                    style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800, color: c.text),
                  ),
                ),
                Flexible(
                  child: ListView(
                    shrinkWrap: true,
                    children: [
                      for (final job in parked)
                        ListTile(
                          key: ValueKey('ai-parked-${job.id}'),
                          contentPadding: EdgeInsets.zero,
                          leading: ClipRRect(
                            borderRadius: BorderRadius.circular(9),
                            child: Image.file(
                              File(job.imagePaths.first),
                              width: 40,
                              height: 50,
                              cacheWidth: 120,
                              fit: BoxFit.cover,
                              alignment: Alignment.topCenter,
                              errorBuilder: (_, _, _) =>
                                  Container(width: 40, height: 50, color: c.surface2),
                            ),
                          ),
                          title: Text(
                            _parkedTitle(job),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 14,
                              fontWeight: FontWeight.w700,
                              color: c.text,
                            ),
                          ),
                          subtitle: Text(
                            '${job.createdAt.month}月${job.createdAt.day}日',
                            style: TextStyle(fontSize: 11, color: c.text2),
                          ),
                          trailing: IconButton(
                            key: ValueKey('ai-job-dismiss-${job.id}'),
                            tooltip: '丢弃',
                            icon: Icon(Icons.close_rounded, size: 18, color: c.text2),
                            onPressed: () => _confirmDismiss(ctx, ref, job),
                          ),
                          onTap: () => Navigator.of(ctx).pop(job.id),
                        ),
                    ],
                  ),
                ),
              ],
      ),
    );
  },
      ),
    );
    if (id != null) onOpen(id);
  }

  static String _parkedTitle(AiJob job) {
    final drafts = job.drafts!;
    if (drafts.isEmpty) return '没有账单了';
    final d = drafts.first;
    final name = [
      d.title,
      d.merchant,
      d.note,
    ].map((s) => s.trim()).firstWhere((s) => s.isNotEmpty, orElse: () => '未命名账单');
    final first = '$name ${formatCents(d.amountCents, withSymbol: true)}';
    return drafts.length == 1 ? first : '$first 等 ${drafts.length} 笔';
  }

  String _statusText(AiJob job) {
    final n = job.imagePaths.length;
    switch (job.status) {
      case AiJobStatus.queued:
        return '排队中 · $n 张图';
      case AiJobStatus.preparing:
      case AiJobStatus.uploading:
        return '正在上传 · $n 张图';
      case AiJobStatus.recognizing:
        return '正在识别 · $n 张图，可以先做别的';
      case AiJobStatus.ready:
        final drafts = job.drafts;
        final count = drafts?.length ?? job.response?.drafts.length ?? 0;
        final dup = drafts?.where((d) => d.duplicate != null).length ?? 0;
        final base = count == 0
            ? '识别好了，没认出账单，点我查看'
            : (count == 1
                  ? '识别好了，点我确认'
                  : '识别出 $count 条，点我确认');
        return dup > 0 ? '$base（$dup 条重复）' : base;
      case AiJobStatus.failed:
        return '识别失败：${job.errorMessage}';
    }
  }

  Widget _row(BuildContext context, WidgetRef ref, AppColors c, AiJob job) {
    final ready = job.status == AiJobStatus.ready;
    final failed = job.status == AiJobStatus.failed;
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Material(
        color: ready ? c.primarySoft : (failed ? c.dangerTint : c.surface),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(14),
          side: BorderSide(color: ready ? c.pLine : c.border),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: ValueKey('ai-job-${job.id}'),
          onTap: () => onOpen(job.id),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 4, 8),
            child: Row(
              children: [
                SizedBox(
                  width: 18,
                  height: 18,
                  child: job.active
                      ? CircularProgressIndicator(
                          strokeWidth: 2.2,
                          color: c.primary,
                        )
                      : failed
                          ? Icon(Icons.error_outline_rounded, size: 18, color: c.dangerInk)
                          : const TujiIcon(size: 18),
                ),
                const SizedBox(width: 9),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '图记',
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w800,
                          color: c.text,
                        ),
                      ),
                      Text(
                        _statusText(job),
                        key: ValueKey('ai-job-status-${job.id}'),
                        // 失败原因多给一行，别把关键信息截掉。
                        maxLines: failed ? 2 : 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 10.5,
                          fontWeight: FontWeight.w600,
                          color: failed ? c.dangerInk : c.text2,
                        ),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  key: ValueKey('ai-job-dismiss-${job.id}'),
                  tooltip: job.active ? '取消识别' : '丢弃',
                  visualDensity: VisualDensity.compact,
                  icon: Icon(Icons.close_rounded, size: 18, color: c.text2),
                  onPressed: () => _confirmDismiss(context, ref, job),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _confirmDismiss(
    BuildContext context,
    WidgetRef ref,
    AiJob job,
  ) async {
    final c = context.colors;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: c.surface,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: Text(
          job.active ? '取消这次识别？' : '丢弃这次识别结果？',
          style: TextStyle(
            fontSize: 15,
            fontWeight: FontWeight.w800,
            color: c.text,
          ),
        ),
        content: Text(
          job.active
              ? '识别会停下来，已经选的图片不会记账（相册里的原图不受影响）。'
              : (job.status == AiJobStatus.failed
                    ? '丢弃后需要重新选图识别。'
                    : '草稿还没保存，丢弃后需要重新选图识别。'),
          style: TextStyle(fontSize: 12, color: c.text2, height: 1.5),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text('再想想', style: TextStyle(color: c.text2)),
          ),
          TextButton(
            key: const ValueKey('ai-job-dismiss-confirm'),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text(
              job.active ? '取消识别' : '丢弃',
              style: TextStyle(color: c.dangerInk, fontWeight: FontWeight.w800),
            ),
          ),
        ],
      ),
    );
    if (ok == true) ref.read(aiJobsProvider.notifier).remove(job.id);
  }
}
