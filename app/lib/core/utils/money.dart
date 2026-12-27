// 金额统一以“分”为单位的整数存储和计算，避免浮点误差。

/// 净额 = 原金额 − 累计退款 − 已报销金额。
/// 支出与收入使用同一公式；报销只在状态为「已报销」时扣减。
/// 最低为 0：多端合并可能让扣减超过原金额，超出部分另行标「待核对」，不冲抵别的账单。
int computeNetAmountCents({
  required int amountCents,
  required int refundedCents,
  int reimbursedCents = 0,
}) {
  final net = amountCents - refundedCents - reimbursedCents;
  return net < 0 ? 0 : net;
}

/// 把“分”格式化为两位小数金额。
///
/// - 不带符号（用于输入框回填、发给 AI 的数据）：`1800 → 18.00`，`-1800 → -18.00`，不加千位分隔。
/// - 带符号（用于界面显示）：`123456 → ¥1,234.56`，`-1800 → -¥18.00`。
String formatCents(int cents, {bool withSymbol = false, String symbol = '¥'}) {
  final negative = cents < 0;
  final abs = cents.abs();
  final whole = abs ~/ 100;
  final fraction = (abs % 100).toString().padLeft(2, '0');
  if (!withSymbol) {
    final body = '$whole.$fraction';
    return negative ? '-$body' : body;
  }
  final digits = whole.toString();
  final grouped = StringBuffer();
  for (var i = 0; i < digits.length; i++) {
    if (i > 0 && (digits.length - i) % 3 == 0) grouped.write(',');
    grouped.write(digits[i]);
  }
  return '${negative ? '-' : ''}$symbol$grouped.$fraction';
}

/// 把用户输入的元（如 `18`、`18.5`、`18.50`）解析为分；非法输入或超出 int64 分返回 null。
int? parseYuanToCents(String input) {
  final text = input.trim();
  if (text.isEmpty) return null;
  if (!RegExp(r'^\d+(\.\d{0,2})?$').hasMatch(text)) return null;
  final parts = text.split('.');
  final yuan = int.tryParse(parts[0]);
  if (yuan == null) return null;
  final fen = parts.length == 1
      ? 0
      : int.parse(parts[1].padRight(2, '0'));
  // 分要能用有符号 64 位整数精确表示，超过就拒绝，不能回绕。
  const maxCents = 0x7fffffffffffffff;
  if (yuan > maxCents ~/ 100 ||
      (yuan == maxCents ~/ 100 && fen > maxCents % 100)) {
    return null;
  }
  return yuan * 100 + fen;
}

/// 把以元为单位的数字换成分；超出 int64 分或不是有限数返回 null。
int? yuanNumberToCents(num yuan) {
  final scaled = yuan.toDouble() * 100;
  if (!scaled.isFinite || scaled.abs() >= 9223372036854775808.0) return null;
  return scaled.round();
}
