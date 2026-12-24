/// 告诉 AI 手机现在用哪个时区。东八区沿用 `Asia/Shanghai`，其余写成 `UTC-05:00`。
String aiTimezoneName(Duration offset) {
  if (offset == const Duration(hours: 8)) return 'Asia/Shanghai';
  final minutes = offset.inMinutes.abs();
  String two(int n) => n.toString().padLeft(2, '0');
  return 'UTC${offset.isNegative ? '-' : '+'}${two(minutes ~/ 60)}:${two(minutes % 60)}';
}

final _withOffset = RegExp(r'^(.*[T ]\d{2}:\d{2}.*)[+-]\d{2}:?\d{2}$');

/// AI 给的时间按「截图上或用户说的那个钟点」理解，忽略它附带的 `+08:00`：
/// AI 可能照抄示例里的时区，夏令时前后的偏移也和今天不同，换算反而会错几个小时。
/// 以 `Z` 结尾的是明确的 UTC 时间，仍换算成手机时间。
DateTime? parseAiTime(Object? raw) {
  if (raw is! String) return null;
  final text = raw.trim();
  return DateTime.tryParse(_withOffset.firstMatch(text)?.group(1) ?? text)?.toLocal();
}
