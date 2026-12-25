import 'package:material_ui/material_ui.dart';

import '../theme/app_colors.dart';
import '../theme/custom_theme.dart' show contrast;
import 'tag_color.dart';

/// 一级标签（分组）的专属表情。
const Map<String, String> tagGroupEmoji = {
  '购物': '🛍️',
  '场合': '💌',
  '奶茶': '🧋',
  '吃饭饭': '🍚',
  '蛋糕甜品': '🍰',
  '护肤': '💄',
  '使用成员': '👨‍👩‍👧‍👦',
  '记账人': '✍️',
  '地点': '📍',
};

/// 常见品牌/场景标签的默认表情（用户在标签上自己设的表情优先）。
/// 没收录的标签按分类/关键字/稳定随机挑一个，保证每个标签前后都有表情。
const Map<String, String> _tagEmojiByName = {
  // 购物
  '淘宝': '🛒', '京东': '🐶', '拼多多': '🍑', '小红书': '📕', '唯品会': '👗',
  '1688': '🏭', '美团': '🛵', '大众点评': '⭐', '移动': '📶', '联通': '📶',
  '饿了么': '🍱', '苏宁': '🏬', '宜家': '🛋️', '盒马': '🦛', '12306': '🚄',
  '携程': '✈️', '盲盒': '🎁', '山姆': '🏬', '叮咚买菜': '🥬', '得物': '👟',
  // 场合
  '月子': '🍼', '怀孕': '🤰', '订婚': '💍', '结婚': '💒', '领证': '📜', '婚纱照': '👰',
  // 奶茶
  'KOI Plus': '🧋', '喜茶': '🧋', '奈雪の茶': '🍓', '沪上阿姨鲜果茶': '🧋',
  '星巴克': '☕', 'CoCo都可': '🥤', '益禾堂': '🍃', '书亦烧仙草': '🌿',
  '茶百道': '🐼', '茶颜悦色': '🌺', '快乐柠檬': '🍋', '古茗': '🍵', '凑凑': '🍲',
  '一点点': '🧋', '蜜雪冰城': '⛄', '茉酸奶': '🥛', '百果园': '🍎',
  '茉莉奶白': '🌼', '霸王茶姬': '🍵',
  // 吃饭
  '蛙来哒': '🐸', '点都德': '🫖', '陶陶居': '🥟', '麦当劳': '🍟', '肯德基': '🍗',
  '蛙小侠': '🐸',
  // 蛋糕甜品
  'Lady M': '🍰', 'awfully chocolate': '🍫', '兰芳园榴莲糖水': '🥭', '幸福西饼': '🍰',
  // 护肤
  '兰蔻': '🌹', 'YSL': '💄', '可复美': '🧪', 'TF': '💄', '阿玛尼': '💄',
  '赫莲娜': '✨', '娇兰': '🐝', '娇韵诗': '🌿', '海蓝之谜': '🌊', '丝塔芙': '🧴',
  '雅诗兰黛': '💧', '馥蕾诗': '🌱', '纪梵希': '🖤', '毛戈平': '🖌️', 'Gucci': '👜',
  '卡诗': '💆', 'Burberry': '🧥', '植村秀': '🖌️', '创福康': '🧴',
  // 记账人
  '爸爸': '👨', '妈妈': '👩',
  // 地点
  '公司': '💼', '公寓': '🏢',
};

const List<String> _fallbackEmoji = [
  '✨', '🍀', '🌷', '⭐', '🎀', '💫', '🌸', '🍭', '🫧', '🌈', '🍬', '🧁',
];

/// 重命名/新建标签时可选的快捷表情。
const List<String> tagEmojiChoices = [
  '🛍️', '🛒', '🍑', '📕', '👗', '📦', '🏬', '🦛', '🥬', '🚄', '🚌', '✈️',
  '💌', '💍', '💒', '📜', '👰', '🍼', '🤰', '🧋', '☕', '🍵', '🍓', '🍹',
  '🍋', '🥛', '🍚', '🍰', '🧁', '🍫', '🍮', '🍡', '🥟', '🍟', '🍗', '🐸',
  '🦐', '🥩', '🥥', '💄', '🌹', '💧', '✨', '🐝', '🌿', '👜', '🖌️', '🧴',
  '👨‍👩‍👧‍👦', '🍊', '👨', '👩', '🏠', '🏢', '💼', '📍', '⛰️', '🎁', '⭐', '🌸', '🍀', '🍭', '🌈', '🎀',
];

int _stableHash(String input) {
  var h = 0;
  for (final r in input.runes) {
    h = (h * 31 + r) & 0x7fffffff;
  }
  return h;
}

String _keywordEmoji(String name) {
  if (name.contains('奶茶') || name.contains('茶')) return '🧋';
  if (name.contains('咖啡')) return '☕';
  if (name.contains('饭') || name.contains('餐') || name.contains('吃')) return '🍚';
  if (name.contains('蛋糕') || name.contains('甜')) return '🍰';
  if (name.contains('果')) return '🍎';
  if (name.contains('猫')) return '🐱';
  if (name.contains('狗')) return '🐶';
  if (name.contains('旅行') || name.contains('出游')) return '✈️';
  if (name.contains('宝宝') || name.contains('娃')) return '🍼';
  if (name.contains('家')) return '🏠';
  if (name.contains('护肤') || name.contains('妆')) return '💄';
  if (name.contains('店')) return '🏪';
  if (name.contains('会员') || name.contains('人')) return '👤';
  return '';
}

/// 给标签挑一个表情：先按名字、再按父级分类、再按关键字，最后按名字稳定挑。
String tagEmoji(String name, {String? parentName, String? emoji}) {
  final custom = emoji?.trim() ?? '';
  if (custom.isNotEmpty) return custom;
  final key = name.trim();
  final exact = _tagEmojiByName[key];
  if (exact != null) return exact;
  final group = parentName == null ? null : tagGroupEmoji[parentName.trim()];
  if (group != null) return group;
  final kw = _keywordEmoji(key);
  if (kw.isNotEmpty) return kw;
  return _fallbackEmoji[_stableHash(key) % _fallbackEmoji.length];
}

/// 标签显示文本：表情 + 名字 + 表情。
String tagLabel(String name, {String? parentName, String? emoji}) {
  final e = tagEmoji(name, parentName: parentName, emoji: emoji);
  return '$e$name$e';
}

/// 标签配色：从主题糖果色取一个稳定的彩色，返回 (底色, 文字色, 边框色)。
List<Color> _palette(AppColors c) => [
  c.candy1,
  c.candy2,
  c.candy3,
  c.candy4,
  c.primary,
  c.success,
  c.warning,
];

int tagColorIndex(String name) => _stableHash(name.trim()) % 7;

/// 解析用户自定义的 `#RRGGBB`；不合法或为空返回 null（用自动配色）。
Color? parseTagColor(String? raw) {
  final hex = normalizeTagColorHex(raw ?? '');
  if (hex.isEmpty) return null;
  return Color(0xFF000000 | int.parse(hex.substring(1), radix: 16));
}

Color _baseTagColor(AppColors c, String name, String? color) {
  return parseTagColor(color) ?? _palette(c)[tagColorIndex(name)];
}

Color tagBackground(AppColors c, String name, {bool selected = false, String? color}) {
  final base = _baseTagColor(c, name, color);
  // 选中时颜色浓一些；但不能浓到压住上面的字（比如深色主题里的白标签）。
  final (start, ratio) = selected ? (0.58, 3.0) : (0.24, 4.5);
  for (var mix = start; mix > 0.08; mix -= 0.04) {
    final ground = Color.lerp(c.surface, base, mix)!;
    if (contrast(c.text, ground) >= ratio) return ground;
  }
  return Color.lerp(c.surface, base, 0.08)!;
}

Color tagForeground(AppColors c, String name, {String? color}) {
  final base = _baseTagColor(c, name, color);
  // 尽量带上标签自己的颜色，浅色的标签少混一点，保证看得清。
  final grounds = [
    tagBackground(c, name, color: color),
    tagBackground(c, name, color: color, selected: true),
  ];
  for (var mix = 0.55; mix > 0; mix -= 0.05) {
    final ink = Color.lerp(c.text, base, mix)!;
    if (contrast(ink, grounds[0]) >= 4.5 && contrast(ink, grounds[1]) >= 3) return ink;
  }
  return c.text;
}

Color tagBorderColor(AppColors c, String name, {bool selected = false, String? color}) {
  final base = _baseTagColor(c, name, color);
  return Color.lerp(c.surface, base, selected ? 0.95 : 0.5)!;
}
