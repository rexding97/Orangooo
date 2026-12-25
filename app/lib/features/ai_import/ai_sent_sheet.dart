import 'package:material_ui/material_ui.dart';

import '../../core/theme/app_colors.dart';
import '../../core/theme/app_tints.dart';

final _hidden = RegExp('〔[^〔〕\n]+〕');

/// 查看截图文字发给 AI 时的样子，一张图一段；遮住或换成代号的部分高亮。
Future<void> showAiSentSheet(BuildContext context, List<String> sent) {
  final c = context.colors;
  return showModalBottomSheet<void>(
    context: context,
    backgroundColor: c.bg,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
    ),
    builder: (_) => DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.7,
      maxChildSize: 1,
      builder: (_, scroll) => SelectionArea(
        child: ListView(
          key: const ValueKey('ai-sent-list'),
          controller: scroll,
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 2),
              child: Text(
                '识别文字',
                style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800, color: c.text),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(2, 4, 2, 12),
              child: Text(
                '标色处已遮住再发给 AI。分类、账户、规则和相似账单也会遮后一起发。',
                style: TextStyle(fontSize: 12, color: c.text2, height: 1.4),
              ),
            ),
            for (final (i, text) in sent.indexed)
              Container(
                margin: const EdgeInsets.only(bottom: 10),
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(
                  color: c.surface,
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(color: c.border),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (sent.length > 1)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 6),
                        child: Text(
                          '图 ${i + 1}',
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w800,
                            color: c.pInk,
                          ),
                        ),
                      ),
                    Text.rich(
                      TextSpan(children: _spans(c, text)),
                      style: TextStyle(fontSize: 13, color: c.text, height: 1.6),
                    ),
                  ],
                ),
              ),
          ],
        ),
      ),
    ),
  );
}

List<InlineSpan> _spans(AppColors c, String text) {
  final spans = <InlineSpan>[];
  var at = 0;
  for (final m in _hidden.allMatches(text)) {
    if (m.start > at) spans.add(TextSpan(text: text.substring(at, m.start)));
    spans.add(
      TextSpan(
        text: m[0]!.substring(1, m[0]!.length - 1),
        style: TextStyle(
          fontWeight: FontWeight.w800,
          color: c.pInk,
          backgroundColor: c.primarySoft,
        ),
      ),
    );
    at = m.end;
  }
  spans.add(TextSpan(text: text.substring(at)));
  return spans;
}
