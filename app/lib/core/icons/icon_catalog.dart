/// 内置分类图标目录（24 枚原创 SVG，来自 design/icons）。
class BuiltinIconInfo {
  const BuiltinIconInfo({
    required this.ref,
    required this.name,
    required this.asset,
    required this.colorSlot,
  });

  /// 存进 `category.iconRef` 的标识，如 `meal`、`milk-tea`。
  final String ref;
  final String name;
  final String asset;

  /// 0..3，对应主题的 `--candy-1..4`。
  final int colorSlot;
}

const List<BuiltinIconInfo> builtinIcons = [
  BuiltinIconInfo(ref: 'meal', name: '正餐', asset: 'assets/icons/01-meal.svg', colorSlot: 0),
  BuiltinIconInfo(ref: 'milk-tea', name: '奶茶', asset: 'assets/icons/02-milk-tea.svg', colorSlot: 1),
  BuiltinIconInfo(ref: 'coffee', name: '咖啡', asset: 'assets/icons/03-coffee.svg', colorSlot: 2),
  BuiltinIconInfo(ref: 'snack', name: '零食', asset: 'assets/icons/04-snack.svg', colorSlot: 3),
  BuiltinIconInfo(ref: 'fruit', name: '水果', asset: 'assets/icons/05-fruit.svg', colorSlot: 0),
  BuiltinIconInfo(ref: 'clothes', name: '衣服', asset: 'assets/icons/06-clothes.svg', colorSlot: 1),
  BuiltinIconInfo(ref: 'daily', name: '日用', asset: 'assets/icons/07-daily.svg', colorSlot: 2),
  BuiltinIconInfo(ref: 'beauty', name: '美妆', asset: 'assets/icons/08-beauty.svg', colorSlot: 3),
  BuiltinIconInfo(ref: 'transport', name: '交通', asset: 'assets/icons/09-transport.svg', colorSlot: 0),
  BuiltinIconInfo(ref: 'rent', name: '房租', asset: 'assets/icons/10-rent.svg', colorSlot: 1),
  BuiltinIconInfo(ref: 'utilities', name: '水电', asset: 'assets/icons/11-utilities.svg', colorSlot: 2),
  BuiltinIconInfo(ref: 'medical', name: '医疗', asset: 'assets/icons/12-medical.svg', colorSlot: 3),
  BuiltinIconInfo(ref: 'entertainment', name: '娱乐', asset: 'assets/icons/13-entertainment.svg', colorSlot: 0),
  BuiltinIconInfo(ref: 'baby', name: '育儿', asset: 'assets/icons/14-baby.svg', colorSlot: 1),
  BuiltinIconInfo(ref: 'pet', name: '宠物', asset: 'assets/icons/15-pet.svg', colorSlot: 2),
  BuiltinIconInfo(ref: 'red-packet', name: '人情红包', asset: 'assets/icons/16-red-packet.svg', colorSlot: 3),
  BuiltinIconInfo(ref: 'travel', name: '旅行', asset: 'assets/icons/17-travel.svg', colorSlot: 0),
  BuiltinIconInfo(ref: 'digital', name: '数码', asset: 'assets/icons/18-digital.svg', colorSlot: 1),
  BuiltinIconInfo(ref: 'study', name: '学习', asset: 'assets/icons/19-study.svg', colorSlot: 2),
  BuiltinIconInfo(ref: 'sports', name: '运动', asset: 'assets/icons/20-sports.svg', colorSlot: 3),
  BuiltinIconInfo(ref: 'salary', name: '工资', asset: 'assets/icons/21-salary.svg', colorSlot: 0),
  BuiltinIconInfo(ref: 'finance', name: '理财', asset: 'assets/icons/22-finance.svg', colorSlot: 1),
  BuiltinIconInfo(ref: 'refund', name: '退款', asset: 'assets/icons/23-refund.svg', colorSlot: 2),
  BuiltinIconInfo(ref: 'other', name: '其他', asset: 'assets/icons/24-other.svg', colorSlot: 3),
];

final Map<String, BuiltinIconInfo> builtinIconByRef = {
  for (final icon in builtinIcons) icon.ref: icon,
};

/// 找不到时退回「其他」，保证永远有图可画。
BuiltinIconInfo resolveBuiltinIcon(String ref) =>
    builtinIconByRef[ref] ?? builtinIconByRef['other']!;
