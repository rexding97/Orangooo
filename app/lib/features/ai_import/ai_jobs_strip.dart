import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../ai/ai_import_job.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_tints.dart';
import '../../core/widgets/themed_svg.dart';

/// 主页顶部的 AI 识别任务条：识别中 / 待确认 / 失败，点一下进入草稿页。
class AiJobsStrip extends ConsumerWidget {
  const AiJobsStrip({super.key, required this.onOpen});

  final void Function(int jobId) onOpen;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final jobs = ref.watch(aiJobsProvider);
    if (jobs.isEmpty) return const SizedBox.shrink();
    final c = context.colors;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
      child: Column(
        children: [for (final job in jobs) _row(context, ref, c, job)],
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
        final drafts = job.drafts;
        final count = drafts?.length ?? job.response?.drafts.length ?? 0;
        final dup = drafts?.where((d) => d.duplicate != null).length ?? 0;
        final base = count == 0
            ? '识别好了，没认出账单，点我查看'
            : (count == 1
                  ? '识别好了，点我确认'
                  : '识别出 $count 条，点我确认');
        return dup > 0 ? '$base（$dup 条疑似重复）' : base;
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
