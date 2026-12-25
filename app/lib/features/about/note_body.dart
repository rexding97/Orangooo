import 'package:material_ui/material_ui.dart';

import '../../core/theme/app_colors.dart';
import '../../core/theme/app_tints.dart';

/// 更新内容和公告的正文：认得「- 」列表（可以缩进一层）和 **粗体**，其他原样显示。
class NoteBody extends StatelessWidget {
  const NoteBody(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final style = TextStyle(fontSize: 12, height: 1.55, fontWeight: FontWeight.w600, color: c.text2);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (final line in text.split('\n'))
          if (line.trim().isNotEmpty) _line(line, style, c),
      ],
    );
  }

  static final _bullet = RegExp(r'^(\s*)[-*] (.*)$');

  Widget _line(String line, TextStyle style, AppColors c) {
    final m = _bullet.firstMatch(line);
    final body = Text.rich(TextSpan(children: noteSpans(m?[2] ?? line.trim(), c)), style: style);
    if (m == null) return Padding(padding: const EdgeInsets.only(top: 6), child: body);
    return Padding(
      padding: EdgeInsets.only(top: 4, left: m[1]!.isEmpty ? 0 : 14),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('•  ', style: style.copyWith(color: c.pInk)),
          Expanded(child: body),
        ],
      ),
    );
  }
}

/// `**粗体**` 加粗，反引号和链接只留文字。
List<TextSpan> noteSpans(String line, AppColors c) {
  final plain = line.replaceAllMapped(RegExp(r'\[([^\]]+)\]\([^)]*\)'), (m) => m[1]!).replaceAll('`', '');
  final parts = plain.split('**');
  return [
    for (final (i, part) in parts.indexed)
      if (part.isNotEmpty)
        TextSpan(
          text: part,
          // 有头没尾的 ** 不算粗体。
          style: i.isOdd && i < parts.length - 1 ? TextStyle(fontWeight: FontWeight.w800, color: c.text) : null,
        ),
  ];
}
