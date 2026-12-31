import '../core/utils/format.dart';
import '../core/utils/money.dart';
import 'p2p_contracts.dart';

/// 冲突里一处不同的内容，已经是给用户看的文字。
class ConflictField {
  const ConflictField(this.label, this.lost, this.kept);

  final String label;
  final String lost;
  final String kept;
}

/// 按编号查名字：分类、标签、成员、账户等；查不到返回 null。
typedef NameOf = String? Function(String uuid);

String conflictTableLabel(String table) => switch (table) {
  'bills' => '账单',
  'refunds' => '退款',
  'bill_tags' => '账单标签',
  'attachments' => '图片',
  'categories' => '分类',
  'tags' => '标签',
  'accounts' => '账户',
  'members' => '成员',
  'ledgers' => '账本',
  'recurring_rules' => '周期记账',
  'budgets' => '预算',
  'savings_goals' => '存钱目标',
  'savings_entries' => '存钱记录',
  'items' => '物品',
  'item_types' => '物品类型',
  'item_logs' => '物品记录',
  'ai_profiles' || 'ai_rules' || 'ai_memories' => 'AI 偏好',
  'moments' => '时光',
  _ => '其他内容',
};

// 时光表里放着几种东西，冲突提示要说清是哪一种；不认识的类型不说成时光。
String _momentLabel(Object? kind) => switch (kind) {
  null || '' || 'note' => '时光',
  'collect' => '收藏',
  'event' => '一件事',
  'link' => '一件事里圈的一条',
  _ => '其他内容',
};

/// 一句话说明是哪条记录，例如「账单 · 多肉葡萄 ¥23.50」。
String conflictTitle(ConflictEntry entry) {
  final data = entry.lost.isNotEmpty ? entry.lost : entry.kept;
  String text(String key) => (data[key] ?? '').toString().trim();
  var name = ['title', 'merchant', 'name', 'text', 'note', 'reason']
      .map(text)
      .firstWhere((v) => v.isNotEmpty, orElse: () => '');
  // 时光常常没有标题，拿正文开头认它，不把整篇放进一句话里。
  if (name.isEmpty && text('body').isNotEmpty) {
    final body = text('body').replaceAll(RegExp(r'\s+'), ' ');
    name = body.length > 16 ? '${body.substring(0, 16)}…' : body;
  }
  final amount = data['amount'];
  return [
    entry.table == 'moments' ? _momentLabel(data['kind']) : conflictTableLabel(entry.table),
    if (name.isNotEmpty) name,
    if (amount is num) formatCents(amount.toInt(), withSymbol: true),
  ].join(' · ');
}

enum _Kind { text, money, time, date, flag, ref, linked, number }

/// 只列用户看得懂的内容；内部字段（排序、颜色、编号）不显示。
const Map<String, (String, _Kind)> _fields = {
  'type': ('类型', _Kind.text),
  'amount': ('金额', _Kind.money),
  'original_amount': ('原价', _Kind.money),
  'discount_amount': ('优惠', _Kind.money),
  'title': ('标题', _Kind.text),
  'merchant': ('商家', _Kind.text),
  'name': ('名称', _Kind.text),
  'text': ('内容', _Kind.text),
  'body': ('正文', _Kind.text),
  'mood': ('心情', _Kind.text),
  'category_uuid': ('分类', _Kind.ref),
  'tag_uuid': ('标签', _Kind.ref),
  'parent_uuid': ('上级', _Kind.ref),
  'type_uuid': ('物品类型', _Kind.ref),
  'account': ('账户', _Kind.text),
  'member_uuid': ('成员', _Kind.ref),
  'occurred_at': ('时间', _Kind.time),
  'note': ('备注', _Kind.text),
  'reason': ('原因', _Kind.text),
  'reimburse_status': ('报销', _Kind.text),
  'reimbursed_amount': ('已报销', _Kind.money),
  'reimbursed_at': ('报销时间', _Kind.time),
  'reimburse_note': ('报销备注', _Kind.text),
  'excluded': ('不计入收支', _Kind.flag),
  'main_uuid': ('主账单', _Kind.linked),
  'emoji': ('图标', _Kind.text),
  'currency': ('币种', _Kind.text),
  'initial_balance': ('初始余额', _Kind.money),
  'target_amount': ('目标金额', _Kind.money),
  'deadline': ('截止日期', _Kind.date),
  'period': ('周期', _Kind.text),
  'frequency': ('重复', _Kind.text),
  'every_n': ('间隔', _Kind.number),
  'start_date': ('开始日期', _Kind.date),
  'end_date': ('结束日期', _Kind.date),
  'enabled': ('启用', _Kind.flag),
  'hidden': ('隐藏', _Kind.flag),
  'archived': ('停用', _Kind.flag),
  'brand': ('品牌', _Kind.text),
  'spec': ('规格', _Kind.text),
  'unit': ('单位', _Kind.text),
  'quantity': ('数量', _Kind.number),
  'used_count': ('已用', _Kind.number),
  'delta_quantity': ('数量变化', _Kind.number),
  'total_cost': ('总花费', _Kind.money),
  'unit_price': ('单价', _Kind.money),
  'target_cost': ('目标成本', _Kind.money),
  'purchased_at': ('购买日期', _Kind.date),
  'expiry_at': ('到期日期', _Kind.date),
  'channel': ('渠道', _Kind.text),
  'location': ('位置', _Kind.text),
};

const Map<String, Map<String, String>> _words = {
  'type': {'expense': '支出', 'income': '收入', 'transfer': '转账'},
  'reimburse_status': {'none': '不报销', 'pending': '待报销', 'done': '已报销'},
  'period': {'monthly': '每月', 'yearly': '每年'},
  'frequency': {'daily': '每天', 'weekly': '每周', 'monthly': '每月', 'yearly': '每年'},
};

/// 两版不一样的地方。对方删除了记录时没有第二版可比，列出被盖掉那一版的全部内容。
/// [onlyHidden] 表示有差别，但都是不给用户看的字段。
({List<ConflictField> fields, bool onlyHidden}) conflictFields(ConflictEntry entry, NameOf nameOf) {
  final out = <ConflictField>[];
  for (final MapEntry(:key, value: (label, kind)) in _fields.entries) {
    if (!entry.lost.containsKey(key) && !entry.kept.containsKey(key)) continue;
    final lost = _format(key, kind, entry.lost[key], nameOf);
    if (entry.keptDeleted) {
      if (lost != _empty) out.add(ConflictField(label, lost, _empty));
      continue;
    }
    // 对方版本可能来自旧版 App，少几个字段不算差别。
    if (!entry.lost.containsKey(key) || !entry.kept.containsKey(key)) continue;
    if (_same(entry.lost[key], entry.kept[key])) continue;
    out.add(ConflictField(label, lost, _format(key, kind, entry.kept[key], nameOf)));
  }
  return (fields: out, onlyHidden: out.isEmpty);
}

const String _empty = '（空）';

bool _same(Object? a, Object? b) => (a ?? '').toString() == (b ?? '').toString();

String _format(String key, _Kind kind, Object? value, NameOf nameOf) {
  if (value == null || value.toString().trim().isEmpty) return _empty;
  final text = value.toString().trim();
  switch (kind) {
    case _Kind.text:
      return _words[key]?[text] ?? text;
    case _Kind.number:
      return text;
    case _Kind.money:
      return value is num ? formatCents(value.toInt(), withSymbol: true) : text;
    case _Kind.flag:
      return value == true || text == '1' ? '是' : '否';
    case _Kind.ref:
      // 编号对用户没有意义，查不到名字时如实说。
      return nameOf(text) ?? '已删除的内容';
    case _Kind.linked:
      // 账单没有名字可查，只说有没有关联。
      return '关联了一笔';
    case _Kind.time || _Kind.date:
      final at = DateTime.tryParse(text)?.toLocal();
      if (at == null) return text;
      final day = '${at.year}年${at.month}月${at.day}日';
      return kind == _Kind.date ? day : '$day ${timeLabel(at)}';
  }
}
