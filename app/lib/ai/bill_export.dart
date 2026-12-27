import '../core/utils/money.dart';
import '../data/database/tables.dart';
import '../data/repositories/models.dart';
import 'assistant_query_runner.dart';

/// 账单 → 固定格式的表格（CSV，Excel / WPS 可以直接打开）。按时间从早到晚。
String billsToCsv(List<BillListItem> bills, AssistantBillMatcher matcher) {
  String two(int n) => n.toString().padLeft(2, '0');
  String yuan(int cents) => cents == 0 ? '' : formatCents(cents);
  String cell(String raw) {
    // 开头是 = + - @ 的文字会被表格软件当成公式执行。
    final s = RegExp(r'^[=+\-@\t\r]').hasMatch(raw) ? "'$raw" : raw;
    return s.contains(RegExp('[",\n\r]')) ? '"${s.replaceAll('"', '""')}"' : s;
  }

  final rows = [
    ['时间', '收支', '金额', '已退款', '已报销', '净额', '一级分类', '二级分类', '标题', '商户', '备注', '账户', '成员', '标签', '报销状态'],
    for (final it in [...bills]..sort((a, b) => a.bill.occurredAt.compareTo(b.bill.occurredAt)))
      () {
        final b = it.bill;
        final d = b.occurredAt;
        final top = matcher.topOf(it.category);
        return [
          '${d.year}-${two(d.month)}-${two(d.day)} ${two(d.hour)}:${two(d.minute)}',
          switch (b.type) {
            BillType.expense => '支出',
            BillType.income => '收入',
            BillType.transfer => '转账',
          },
          yuan(b.amount),
          yuan(it.refundedCents),
          yuan(it.reimbursedCents),
          formatCents(it.netAmountCents),
          cell(top?.name ?? ''),
          cell(it.category?.parentId == null ? '' : it.category!.name),
          cell(b.title.trim()),
          cell(b.merchant.trim()),
          cell(b.note.trim()),
          cell(matcher.accountName(b)),
          cell(it.member?.name ?? ''),
          cell([for (final t in it.tags) t.name].join('、')),
          switch (b.reimburseStatus) {
            ReimburseStatus.none => '',
            ReimburseStatus.pending => '待报销',
            ReimburseStatus.done => '已报销',
          },
        ];
      }(),
  ];
  // 开头的 BOM 让 Excel 认出中文。
  return '﻿${rows.map((r) => r.join(',')).join('\r\n')}\r\n';
}
