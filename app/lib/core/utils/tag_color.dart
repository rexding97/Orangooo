/// 把用户输入的标签颜色规范成 `#RRGGBB`；留空或不合法返回空串（表示自动配色）。
String normalizeTagColorHex(String raw) {
  final s = raw.trim().toUpperCase();
  if (s.isEmpty) return '';
  final m = RegExp(r'^#?([0-9A-F]{6})$').firstMatch(s);
  if (m == null) return '';
  return '#${m.group(1)}';
}
