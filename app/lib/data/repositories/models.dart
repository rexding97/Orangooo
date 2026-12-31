import '../../core/utils/money.dart';
import '../database/app_database.dart';
import '../database/tables.dart';

/// 退款及其图片附件。
class RefundWithAttachments {
  const RefundWithAttachments({
    required this.refund,
    required this.attachments,
  });

  final Refund refund;
  final List<Attachment> attachments;
}

/// 账单显示标题的统一规则：`title` 非空用它，否则用分类名；
/// 分类也没有时退回类型名。商户名不再作为标题。
String billDisplayTitle(Bill bill, Category? category) {
  final title = bill.title.trim();
  if (title.isNotEmpty) return title;
  final categoryName = category?.name.trim() ?? '';
  if (categoryName.isNotEmpty) return categoryName;
  switch (bill.type) {
    case BillType.expense:
      return '支出';
    case BillType.income:
      return '收入';
    case BillType.transfer:
      return '转账';
  }
}

/// 一笔账单的退款状态。
enum RefundStatus { none, partial, full, over }

RefundStatus refundStatusFor({
  required int amountCents,
  required int refundedCents,
}) {
  if (refundedCents <= 0) return RefundStatus.none;
  if (refundedCents < amountCents) return RefundStatus.partial;
  if (refundedCents == amountCents) return RefundStatus.full;
  return RefundStatus.over;
}

/// 退款和已报销超出账单金额的部分（分）。大于 0 就是「待核对」；现算，不落库。
int overAmountCents(Bill bill, int refundedCents, int reimbursedCents) {
  if (bill.type == BillType.transfer) return 0;
  final over = refundedCents + reimbursedCents - bill.amount;
  return over > 0 ? over : 0;
}

/// 主账单的编号和显示名。
typedef MainBillRef = ({int id, String title});

/// 主页列表用的账单模型：账单 + 展示所需关联数据 + 净额。
class BillListItem {
  const BillListItem({
    required this.bill,
    required this.category,
    required this.member,
    required this.tags,
    required this.attachments,
    required this.refundedCents,
    required this.netAmountCents,
    this.main,
    this.subCount = 0,
    this.groupNetCents = 0,
  });

  final Bill bill;
  final Category? category;
  final Member? member;
  final List<Tag> tags;

  /// 已按 `sortKey` 升序排列。
  final List<Attachment> attachments;
  final int refundedCents;

  /// 原金额 − 累计退款 − 已报销金额（见 [computeNetAmountCents]）。
  final int netAmountCents;

  /// 这笔挂在哪笔主账单下面。没有关联、主账单删了或还没同步到时为空。
  final MainBillRef? main;

  /// 自己是主账单时，带着几笔从账单。
  final int subCount;

  /// 主账单连同从账单一共多少：和主账单同方向的为正，反方向的（支出下面挂的收入，比如别人转回来的钱）为负；
  /// 不计入收支的和转账不算。只在 [subCount] 大于 0 时有意义。
  final int groupNetCents;

  bool get isMain => subCount > 0;
  bool get isSub => main != null;

  /// 这笔算不算进收支。标了「不计入收支」的照常留在列表里、能搜到，只是不算钱。
  bool get counted => !bill.excluded;

  /// 算进支出或收入的金额：不计入的是 0，其余就是净额。合计、统计、预算都用它，卡片上显示的仍是净额。
  int get countedCents => counted ? netAmountCents : 0;

  bool get hasRefund => refundedCents > 0;

  /// 已报销金额：只有状态为「已报销」时才从净额里扣。
  int get reimbursedCents =>
      bill.reimburseStatus == ReimburseStatus.done ? bill.reimbursedAmount : 0;

  bool get hasReimbursement => bill.reimburseStatus == ReimburseStatus.done;
  bool get isReimbursePending => bill.reimburseStatus == ReimburseStatus.pending;
  bool get hasDeductions => hasRefund || hasReimbursement;
  int get overCents => overAmountCents(bill, refundedCents, reimbursedCents);

  /// 优惠金额（分）；没有优惠时为 0。
  int get discountCents => bill.discountAmount > 0 ? bill.discountAmount : 0;
  bool get hasDiscount => discountCents > 0;

  /// 优惠前原价（分）；没有优惠时等于实付金额。
  int get originalAmountCents {
    if (!hasDiscount) return bill.amount;
    return bill.originalAmount > bill.amount
        ? bill.originalAmount
        : bill.amount + discountCents;
  }

  RefundStatus get refundStatus => refundStatusFor(
        amountCents: bill.amount,
        refundedCents: refundedCents,
      );

  /// 主页卡片前 3 张缩略图。
  List<Attachment> get previewAttachments =>
      attachments.length <= 3 ? attachments : attachments.sublist(0, 3);

  /// 前 3 张之外还有多少张（用于 “+N”）。
  int get extraAttachmentCount =>
      attachments.length > 3 ? attachments.length - 3 : 0;
}

/// 回收站里留多久：删掉的账单、不要了的识别草稿都按这个算。
const recycleBinKeep = Duration(days: 3);

/// 回收站里的一笔账单。同步过来的删除也算：家人删的，这里一样能找回。
class DeletedBill {
  const DeletedBill({required this.bill, required this.category});

  final Bill bill;
  final Category? category;

  DateTime get deletedAt => bill.deletedAt!;
  String get title => billDisplayTitle(bill, category);
}

/// 一笔账单的主从关联：[self] 上有它挂在谁下面、连同从账单的合计；[subs] 是它带着的从账单，按时间从早到晚。
class BillLinks {
  const BillLinks({required this.self, this.subs = const []});

  final BillListItem self;
  final List<BillListItem> subs;
}

/// 账单详情模型。
class BillDetail {
  const BillDetail({
    required this.bill,
    required this.category,
    required this.member,
    required this.tags,
    required this.attachments,
    required this.refunds,
    required this.refundedCents,
    required this.netAmountCents,
  });

  final Bill bill;
  final Category? category;
  final Member? member;
  final List<Tag> tags;

  /// 账单本身的图片附件，按 `sortKey` 升序。
  final List<Attachment> attachments;

  /// 退款记录（含各自图片），按发生时间升序。
  final List<RefundWithAttachments> refunds;
  final int refundedCents;
  final int netAmountCents;

  bool get hasRefund => refundedCents > 0;

  int get reimbursedCents =>
      bill.reimburseStatus == ReimburseStatus.done ? bill.reimbursedAmount : 0;
  bool get hasReimbursement => bill.reimburseStatus == ReimburseStatus.done;
  bool get isReimbursePending => bill.reimburseStatus == ReimburseStatus.pending;
  bool get hasDeductions => hasRefund || hasReimbursement;
  int get overCents => overAmountCents(bill, refundedCents, reimbursedCents);

  int get discountCents => bill.discountAmount > 0 ? bill.discountAmount : 0;
  bool get hasDiscount => discountCents > 0;
  int get originalAmountCents {
    if (!hasDiscount) return bill.amount;
    return bill.originalAmount > bill.amount
        ? bill.originalAmount
        : bill.amount + discountCents;
  }

  RefundStatus get refundStatus => refundStatusFor(
        amountCents: bill.amount,
        refundedCents: refundedCents,
      );
}

/// 月度汇总。支出、收入均按净额统计（净额 = 原金额 − 累计退款 − 已报销金额）。
/// 标了「不计入收支」的账单只算进 [billCount] 和 [excludedCount]，钱一分不算。
class MonthSummary {
  const MonthSummary({
    required this.expenseNetCents,
    required this.incomeCents,
    required this.refundedCents,
    required this.billCount,
    this.reimbursedCents = 0,
    this.discountCents = 0,
    this.overCents = 0,
    this.excludedCount = 0,
  });

  static const empty = MonthSummary(
    expenseNetCents: 0,
    incomeCents: 0,
    refundedCents: 0,
    billCount: 0,
    reimbursedCents: 0,
    discountCents: 0,
  );

  final int expenseNetCents;
  final int incomeCents;

  /// 本期退款总额（用于汇总卡片的“已退”提示）。
  final int refundedCents;
  final int billCount;

  /// 本期已报销总额（净额已扣除）。
  final int reimbursedCents;

  /// 本期优惠总额（原价 − 实付），来自带优惠的账单。
  final int discountCents;

  /// 本期超出账单金额、没有从净额里扣掉的退款和报销（待核对）。
  final int overCents;

  /// 本期标了「不计入收支」的账单有几笔；它们在 [billCount] 里，不在上面任何一个金额里。
  final int excludedCount;

  int get balanceCents => incomeCents - expenseNetCents;
}

/// 从账单列表汇总出月度数据，保证与列表里的净额口径一致。
MonthSummary summarizeBillItems(Iterable<BillListItem> items) {
  var expenseNet = 0;
  var income = 0;
  var refunded = 0;
  var reimbursed = 0;
  var discount = 0;
  var over = 0;
  var count = 0;
  var excluded = 0;
  for (final item in items) {
    count++;
    // 退超了照样要提醒核对，和算不算进收支无关。
    over += item.overCents;
    if (!item.counted) {
      excluded++;
      continue;
    }
    reimbursed += item.reimbursedCents;
    discount += item.discountCents;
    switch (item.bill.type) {
      case BillType.expense:
        expenseNet += item.netAmountCents;
        refunded += item.refundedCents;
      case BillType.income:
        income += item.netAmountCents;
        refunded += item.refundedCents;
      case BillType.transfer:
        break;
    }
  }
  return MonthSummary(
    expenseNetCents: expenseNet,
    incomeCents: income,
    refundedCents: refunded,
    billCount: count,
    reimbursedCents: reimbursed,
    discountCents: discount,
    overCents: over,
    excludedCount: excluded,
  );
}
