import 'package:material_ui/material_ui.dart';

import '../../ai/ai_import_job.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_tints.dart';
import '../../core/utils/format.dart';
import '../../core/utils/money.dart';
import 'bill_peek_sheet.dart';

/// 疑似重复的已有账单：直接列出来对照，点标题或任意一笔都从底部拉出全部。
class DuplicateBills extends StatelessWidget {
  const DuplicateBills({super.key, required this.matches, this.onClosed, this.trailing});

  final List<AiDuplicateMatch> matches;

  /// 看完关掉时调用：可能在里面把账单改了或删了。
  final VoidCallback? onClosed;

  /// 标题右边的开关。
  final Widget? trailing;

  static const _inline = 2;

  Future<void> _open(BuildContext context, AiDuplicateMatch? first) async {
    await showBillPeek(context, [
      ?first?.billId,
      for (final m in matches)
        if (m != first) m.billId,
    ]);
    onClosed?.call();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final strong = matches.first.strong;
    final ink = strong ? c.dangerInk : c.warningInk;
    // 只多一笔时直接列出来，比「还有 1 笔」省一次点击。
    final shown = matches.length <= _inline + 1 ? matches.length : _inline;
    final more = matches.length - shown;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(6, 0, 6, 6),
      decoration: BoxDecoration(
        color: c.surface2,
        borderRadius: BorderRadius.circular(16),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 36),
            child: Row(
              children: [
                Expanded(
                  child: InkWell(
                    key: const ValueKey('duplicate-bills-title'),
                    borderRadius: BorderRadius.circular(11),
                    onTap: () => _open(context, null),
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(minHeight: 36),
                      child: Row(
                        children: [
                          const SizedBox(width: 6),
                          Icon(Icons.copy_rounded, size: 15, color: ink),
                          const SizedBox(width: 6),
                          Flexible(
                            child: Text.rich(
                              TextSpan(
                                text: '可能重复',
                                children: [
                                  TextSpan(
                                    text: '  ${matches.first.reason}',
                                    style: TextStyle(fontWeight: FontWeight.w600, color: c.text2),
                                  ),
                                ],
                              ),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w800, color: ink),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Text(
                            '点开对比',
                            style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w800, color: c.pInk),
                          ),
                          const SizedBox(width: 6),
                        ],
                      ),
                    ),
                  ),
                ),
                ?trailing,
              ],
            ),
          ),
          for (final (i, m) in matches.take(shown).indexed)
            Padding(
              padding: EdgeInsets.only(top: i == 0 ? 0 : 4),
              child: Material(
                color: c.surface,
                borderRadius: BorderRadius.circular(11),
                clipBehavior: Clip.antiAlias,
                child: InkWell(
                  key: ValueKey('duplicate-bill-${m.billId}'),
                  onTap: () => _open(context, m),
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(11, 7, 5, 7),
                    child: Row(
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                m.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 13,
                                  fontWeight: FontWeight.w800,
                                  color: c.text,
                                ),
                              ),
                              const SizedBox(height: 1),
                              Text(
                                [shortDateTime(m.occurredAt), ?m.memberName].join(' · '),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 11,
                                  fontWeight: FontWeight.w600,
                                  color: c.text2,
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 8),
                        Text(
                          formatCents(m.amountCents, withSymbol: true),
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w800,
                            color: c.text,
                          ),
                        ),
                        Icon(Icons.chevron_right_rounded, size: 18, color: c.text2),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          if (more > 0)
            InkWell(
              key: const ValueKey('duplicate-bills-all'),
              borderRadius: BorderRadius.circular(11),
              onTap: () => _open(context, null),
              child: SizedBox(
                height: 34,
                child: Center(
                  child: Text(
                    '还有 $more 笔',
                    style: TextStyle(fontSize: 12, fontWeight: FontWeight.w800, color: ink),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}
