import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../ai/ai_import_job.dart';
import '../../ai/bill_review.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_tints.dart';
import '../../core/utils/money.dart';
import '../../core/widgets/themed_svg.dart';
import '../ledgers/ledger_widgets.dart';

/// 主页顶部的 AI 识别任务条：识别中、失败的各占一行；
/// 等着核对的不管识别了几次，合成一行「N 笔待核对」。
class AiJobsStrip extends ConsumerWidget {
  const AiJobsStrip({super.key, required this.onOpen, required this.onReview});

  final void Function(int jobId) onOpen;
  final VoidCallback onReview;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final jobs = ref.watch(aiJobsProvider);
    if (jobs.isEmpty) return const SizedBox.shrink();
    final c = context.colors;
    final pending = [
      for (final job in jobs)
        if (job.reviewable) job,
    ];
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
      child: Column(
        children: [
          for (final job in jobs)
            if (!job.reviewable) _row(context, ref, c, job),
          if (pending.isNotEmpty) _pendingRow(context, ref, c, pending),
          if (jobs.any((job) => job.draftUnsaved))
            const Padding(
              padding: EdgeInsets.only(top: 6),
              child: NoticeBox(aiDraftUnsavedNotice, tone: NoticeTone.warning),
            ),
        ],
      ),
    );
  }

  Widget _pendingRow(BuildContext context, WidgetRef ref, AppColors c, List<AiJob> pending) {
    final entries = [for (final job in pending) for (final d in job.drafts!) ReviewEntry(job, d)];
    final fresh = pending.any((job) => !job.parked);
    return Material(
      color: fresh ? c.primarySoft : c.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: c.pLine),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        key: const ValueKey('ai-pending'),
        onTap: onReview,
        child: SizedBox(
          height: 46,
          child: Row(
            children: [
              const SizedBox(width: 12),
              Icon(Icons.fact_check_outlined, size: 19, color: c.pInk),
              const SizedBox(width: 8),
              Text(
                '${entries.length} 笔待核对',
                style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w800, color: c.text),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  entries.length == 1
                      ? '${entries.single.title} ${formatCents(entries.single.draft.amountCents, withSymbol: true)}'
                      : entries.map((e) => e.title).join('、'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: c.text2),
                ),
              ),
              if (pending.length == 1)
                IconButton(
                  key: ValueKey('ai-job-dismiss-${pending.single.id}'),
                  tooltip: '丢弃',
                  icon: Icon(Icons.close_rounded, size: 18, color: c.text2),
                  onPressed: () => _confirmDismiss(context, ref, pending.single),
                )
              else
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  child: Icon(Icons.chevron_right_rounded, size: 20, color: c.text2),
                ),
            ],
          ),
        ),
      ),
    );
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
        return '识别好了，没认出账单，点我查看';
      case AiJobStatus.failed:
        return job.errorCode == AiJobsController.heldCode ? job.errorMessage : '识别失败：${job.errorMessage}';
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
              ? '识别会停下来，已经选的图片不会记账（相册里的原图不受影响）。在回收站里留三天，可以找回来。'
              : (job.status == AiJobStatus.failed
                    ? '在回收站里留三天，可以找回来；过后就要重新选图识别。'
                    : '草稿还没保存。丢弃后在回收站里留三天，可以找回来；过后就要重新选图识别。'),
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
    if (ok == true) ref.read(aiJobsProvider.notifier).discard(job.id);
  }
}
