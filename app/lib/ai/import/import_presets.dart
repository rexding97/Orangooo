/// 常见格式的现成处理程序：打开文件时先跑一遍，AI 在它的基础上接着改。
library;

class ImportPreset {
  const ImportPreset(this.name, this.columns, this.code);

  /// 给用户和 AI 看的名字。
  final String name;

  /// 表头里同时有这些列就是它。
  final List<String> columns;
  final String code;
}

/// 表头前面可能有几十行说明，[headerRow] 找到真正的表头。
int headerRow(List<List<String>> rows, List<String> columns) => rows
    .take(60)
    .toList()
    .indexWhere((r) => columns.every((c) => r.any((cell) => cell.replaceAll(' ', '').startsWith(c))));

const importPresets = [
  ImportPreset('微信支付账单', ['交易时间', '交易类型', '交易对方', '收/支', '当前状态'], r'''
const list = objects(tables[TABLE], HEADER);
const amount = (r) => money(r["金额(元)"] ?? r["金额"]);
const refunds = list.filter((r) => r["收/支"] === "收入" && r["交易类型"].includes("退款"));
draft = list.map((r) => {
  const b = {
    table: TABLE, row: r._row, time: parseTime(r["交易时间"]), type: r["收/支"] === "收入" ? "income" : "expense",
    amount: amount(r), merchant: r["交易对方"].replace(/^\/$/, ""), title: r["商品"].replace(/^\/$/, ""),
    note: r["备注"].replace(/^\/$/, ""), account: r["支付方式"].replace(/^\/$/, ""),
  };
  if (r["收/支"] !== "收入" && r["收/支"] !== "支出") b.skip = "不计收支（提现、充值、理财等）";
  const status = r["当前状态"];
  const part = status.match(/已退款\D*([\d.,]+)/);
  if (b.type === "expense" && (part || status.includes("全额退款"))) {
    b.refund = part ? money(part[1]) : b.amount;
    const back = refunds.find((x) => !x._used && x["交易对方"] === r["交易对方"] && amount(x) === b.refund);
    if (back) { back._used = true; b.refund_time = parseTime(back["交易时间"]); }
  }
  return b;
});
for (const r of refunds) {
  const b = draft.find((x) => x.row === r._row);
  b.skip = draft.some((x) => x.type === "expense" && x.refund && x.merchant === b.merchant)
    ? "退款，已经记在原来那笔上" : "退款，原来那笔不在这份文件里";
}
'''),
  ImportPreset('支付宝账单', ['交易时间', '交易分类', '交易对方', '收/支', '交易状态'], r'''
const list = objects(tables[TABLE], HEADER);
const clean = (s) => (s || "").replace(/^[\/\s]+$/, "").trim();
const isRefund = (r) => r["交易状态"] === "退款成功" || clean(r["商品说明"]).startsWith("退款-");
draft = list.map((r) => {
  const b = {
    table: TABLE, row: r._row, time: parseTime(r["交易时间"]), type: r["收/支"] === "收入" ? "income" : "expense",
    amount: money(r["金额"]), merchant: clean(r["交易对方"]), title: clean(r["商品说明"]), note: clean(r["备注"]),
    category: clean(r["交易分类"]), account: clean(r["收/付款方式"]).split("&")[0],
  };
  if (isRefund(r)) b.skip = "退款，原来那笔不在这份文件里";
  else if (/关闭|失败/.test(r["交易状态"])) b.skip = "交易关闭，没有付款";
  else if (r["收/支"] !== "收入" && r["收/支"] !== "支出") b.skip = "不计收支（转存、还款、理财等）";
  return b;
});
list.forEach((r, i) => {
  if (!isRefund(r)) return;
  const id = clean(r["交易订单号"]).split(/[_*]/)[0], shop = clean(r["商家订单号"]);
  const at = list.findIndex((x, j) => j !== i && !isRefund(x) && x["收/支"] !== "收入" &&
    ((id && clean(x["交易订单号"]) === id) || (shop && clean(x["商家订单号"]) === shop)));
  if (at < 0) return;
  const b = draft[at];
  b.refund = Math.round(((b.refund || 0) + draft[i].amount) * 100) / 100;
  b.refund_time = draft[i].time;
  delete b.skip;
  draft[i].skip = "退款，已经记在原来那笔上";
});
'''),
  // 金额列是扣掉退款之后的净额，支出写成负数。
  ImportPreset('一木记账', ['日期', '收支类型', '金额', '类别', '二级分类', '账本', '退款明细', '报销账户'], r'''
const bare = (s) => s.replace(/[^\p{L}\p{N}]/gu, "");
draft = objects(tables[TABLE], HEADER).map((r) => {
  const net = Math.abs(money(r["金额"]) || 0), back = money(r["退款"]) || 0, off = money(r["优惠"]) || 0;
  const amount = Math.round((net + back) * 100) / 100;
  const b = {
    table: TABLE, row: r._row, time: parseTime(r["日期"]), type: r["收支类型"] === "收入" ? "income" : "expense",
    amount, title: r["备注"].split("\n")[0].slice(0, 20), note: r["备注"], account: r["账户"],
    category: [r["类别"], r["二级分类"]].filter(Boolean).join("/"),
    tags: r["标签"].split(/[,，、;；\s]+/).filter(Boolean).map((t) => names.tags.includes(t) ? t : bare(t)).filter(Boolean),
    images: Object.keys(r).filter((k) => /^附件/.test(k)).map((k) => r[k]).filter(Boolean),
  };
  if (r["收支类型"] !== "收入" && r["收支类型"] !== "支出") b.skip = (r["收支类型"] || "空行") + "，不算收支";
  else if (amount === 0) b.skip = "金额是 0";
  if (back) { b.refund = back; b.refund_time = parseTime(r["退款明细"]); b.refund_note = r["退款明细"].replace(/^\S*?\d{4}\/\d+\/\d+/, ""); }
  if (off) b.original = Math.round((amount + off) * 100) / 100;
  if (r["报销明细"]) { b.reimburse = "done"; b.reimbursed = money(r["报销金额"]) || amount - back; }
  else if (r["报销账户"] && !r["报销账户"].includes("退款")) b.reimburse = "pending";
  return b;
});
'''),
];
