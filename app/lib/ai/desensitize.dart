/// 旧的文本脱敏规则，与服务端给老版本 App 用的 `server/desensitize.go` 一致。
///
/// App 发给 AI 的内容现在都由 `brain/privacy_mask.dart` 处理，这里只留给规则对照和样本整理。
///
/// 启发式规则：身份证/手机号/银行卡与长数字/带字母的长订单号保留后 4 位，
/// 地址保留到区县、街道或道路名，后面的门牌号等替换为 `***`。
library;

final _idCardRe = RegExp(r'[0-9]{17}[0-9Xx]');
final _phoneRe = RegExp(r'\+?86[ -]?1[3-9][0-9]{9}|1[3-9][0-9]{9}');
final _longDigitsRe = RegExp(r'\b[0-9]([ -]?[0-9]){11,}\b');
final _longTokenRe = RegExp(r'\b[0-9A-Za-z]{12,}\b');

final _addressRes = [
  RegExp(
    r'([\p{Script=Han}]{1,12}(?:区|县))[^，。；;,\n]{1,60}?(?:号|室|栋|单元|楼|座)[^，。；;,\n]{0,30}',
    unicode: true,
  ),
  RegExp(
    r'([\p{Script=Han}]{1,12}(?:街道|镇))[^，。；;,\n]{1,60}?(?:号|室|栋|单元|楼|座)[^，。；;,\n]{0,30}',
    unicode: true,
  ),
  RegExp(
    r'([\p{Script=Han}]{1,8}(?:路|街|大道|巷))[0-9A-Za-z#\-—\s]{1,10}(?:号|室|栋|单元|楼|座)[^，。；;,\n]{0,30}',
    unicode: true,
  ),
];

/// 会被逐字段脱敏的自由文本字段名（账单标题/备注/商户、动作摘要等）。
const _freeTextKeys = {'title', 'note', 'merchant', 'summary', 'content', 'text'};

String desensitizeText(String text) {
  if (text.isEmpty) return text;
  var out = _maskIdCards(text);
  out = _maskPhones(out);
  out = _maskLongDigits(out);
  out = _maskLongToken(out);
  for (final re in _addressRes) {
    out = out.replaceAllMapped(re, (m) => '${m.group(1)}***');
  }
  return out;
}

/// 递归脱敏 JSON 结构里的自由文本字段（不动 id/uuid/金额等结构化字段）。
dynamic desensitizeJson(dynamic value) {
  if (value is Map) {
    return {
      for (final e in value.entries)
        e.key: (e.value is String && _freeTextKeys.contains('${e.key}'.toLowerCase()))
            ? desensitizeText(e.value as String)
            : desensitizeJson(e.value),
    };
  }
  if (value is List) return [for (final v in value) desensitizeJson(v)];
  return value;
}

Map<String, dynamic> desensitizeJsonMap(Map<String, dynamic> map) =>
    Map<String, dynamic>.from(desensitizeJson(map) as Map);

bool _isDigit(int c) => c >= 0x30 && c <= 0x39;
bool _isAlnum(int c) =>
    _isDigit(c) || (c >= 0x41 && c <= 0x5a) || (c >= 0x61 && c <= 0x7a);

String _digitsOnly(String s) => s.replaceAll(RegExp(r'[^0-9]'), '');

String _keepLast4(String s) {
  if (s.length <= 4) return s;
  return '${'*' * (s.length - 4)}${s.substring(s.length - 4)}';
}

String _maskIdCards(String text) {
  final b = StringBuffer();
  var last = 0;
  for (final m in _idCardRe.allMatches(text)) {
    if (m.start > 0 && _isAlnum(text.codeUnitAt(m.start - 1))) continue;
    if (m.end < text.length && _isAlnum(text.codeUnitAt(m.end))) continue;
    b
      ..write(text.substring(last, m.start))
      ..write(_keepLast4(m.group(0)!));
    last = m.end;
  }
  b.write(text.substring(last));
  return b.toString();
}

String _maskPhones(String text) {
  final b = StringBuffer();
  var last = 0;
  for (final m in _phoneRe.allMatches(text)) {
    if (m.start > 0 && _isDigit(text.codeUnitAt(m.start - 1))) continue;
    if (m.end < text.length && _isDigit(text.codeUnitAt(m.end))) continue;
    final digits = _digitsOnly(m.group(0)!);
    if (digits.length < 11) continue;
    final p = digits.substring(digits.length - 11);
    b
      ..write(text.substring(last, m.start))
      ..write('${p.substring(0, 3)}****${p.substring(7)}');
    last = m.end;
  }
  b.write(text.substring(last));
  return b.toString();
}

String _maskLongDigits(String text) =>
    text.replaceAllMapped(_longDigitsRe, (m) {
      final match = m.group(0)!;
      final total = _digitsOnly(match).length;
      if (total < 12) return match;
      final b = StringBuffer();
      var seen = 0;
      for (final c in match.codeUnits) {
        if (_isDigit(c)) {
          seen++;
          b.write(seen <= total - 4 ? '*' : String.fromCharCode(c));
        } else {
          b.writeCharCode(c);
        }
      }
      return b.toString();
    });

String _maskLongToken(String text) =>
    text.replaceAllMapped(_longTokenRe, (m) {
      final match = m.group(0)!;
      if (!match.codeUnits.any(_isDigit)) return match;
      return _keepLast4(match);
    });
