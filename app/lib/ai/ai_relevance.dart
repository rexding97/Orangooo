import 'ai_preferences.dart';

/// 判断「以前记过的东西」和这次的文字（截图 OCR / 用户的话）有没有关系。
/// 只把相关的几条发给 AI：发得少，也不会被不相干的历史带偏。
class AiRelevance {
  AiRelevance(String text) : _text = compactForMatch(text);

  final String _text;

  /// 店名对得上：OCR 里完整出现，或者写法略有差别（大部分相邻字对都出现）。
  bool merchant(String raw) {
    final key = normalizeMerchantKey(raw);
    if (key.length < 2 || _text.isEmpty) return false;
    if (_text.contains(key)) return true;
    if (key.length < 4) return false;
    var hit = 0;
    for (var i = 0; i + 1 < key.length; i++) {
      if (_text.contains(key.substring(i, i + 2))) hit++;
    }
    return hit / (key.length - 1) >= 0.7;
  }

  /// 标题、关键词这类短语：原样出现才算。
  bool phrase(String raw) {
    final key = compactForMatch(raw);
    return key.length >= 2 && _text.contains(key);
  }
}

/// 去掉空白和常见标点再比较；OCR 经常把一个词断开。
String compactForMatch(String raw) =>
    raw.replaceAll(RegExp(r'[\s·•・\-—_|｜.,，。、:：;；!！?？()（）\[\]【】「」“”"]'), '').toLowerCase();
