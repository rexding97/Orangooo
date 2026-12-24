import 'dart:math' as math;

import 'package:uuid/uuid.dart';

import '../database/tables.dart';

/// 同步协议 3.6 规定的周期账单 UUIDv5 命名空间。
const String recurringUuidNamespace = '6ba7b811-9dad-11d1-80b4-00c04fd430c8';

const _uuid = Uuid();

/// 只保留年月日（本地日期 00:00）。
DateTime dateOnly(DateTime d) => DateTime(d.year, d.month, d.day);

/// 本地日期 → `yyyy-MM-dd`。
String occurrenceDateKey(DateTime d) {
  String two(int n) => n.toString().padLeft(2, '0');
  return '${d.year.toString().padLeft(4, '0')}-${two(d.month)}-${two(d.day)}';
}

DateTime? tryParseOccurrenceDateKey(String key) {
  final m = RegExp(r'^(\d{4})-(\d{2})-(\d{2})$').firstMatch(key.trim());
  if (m == null) return null;
  final y = int.parse(m.group(1)!);
  final mo = int.parse(m.group(2)!);
  final d = int.parse(m.group(3)!);
  final dt = DateTime(y, mo, d);
  if (dt.year != y || dt.month != mo || dt.day != d) return null;
  return dt;
}

int daysInMonth(int year, int month) => DateTime(year, month + 1, 0).day;

/// 确定性账单 uuid：`UUIDv5(namespace, "<rule.uuid>|<yyyy-MM-dd>")`。
String recurringBillUuid(String ruleUuid, String occurrence) =>
    _uuid.v5(recurringUuidNamespace, '$ruleUuid|$occurrence');

/// 周期账单的标签关联也固定算出，两台手机各自生成时才是同一条：
/// `UUIDv5(namespace, "bill_tag|<账单 uuid>|<标签 uuid>")`。
String recurringBillTagUuid(String billUuid, String tagUuid) =>
    _uuid.v5(recurringUuidNamespace, 'bill_tag|$billUuid|$tagUuid');

/// 第 [index] 期（从 0 开始）的发生日期。
///
/// 月/年频率按开始日期的「日」重复；遇到小月自动取月末，
/// 例如 1 月 31 日的每月规则：2 月 28/29 日、4 月 30 日。
DateTime recurringOccurrenceAt({
  required RecurringFrequency frequency,
  required int everyN,
  required DateTime startDate,
  required int index,
}) {
  final start = dateOnly(startDate);
  final step = everyN < 1 ? 1 : everyN;
  final n = index * step;
  switch (frequency) {
    case RecurringFrequency.daily:
      return DateTime(start.year, start.month, start.day + n);
    case RecurringFrequency.weekly:
      return DateTime(start.year, start.month, start.day + n * 7);
    case RecurringFrequency.monthly:
      final monthIndex = start.month - 1 + n;
      final year = start.year + monthIndex ~/ 12;
      final month = monthIndex % 12 + 1;
      final day = math.min(start.day, daysInMonth(year, month));
      return DateTime(year, month, day);
    case RecurringFrequency.yearly:
      final year = start.year + n;
      final month = start.month;
      final day = math.min(start.day, daysInMonth(year, month));
      return DateTime(year, month, day);
  }
}
