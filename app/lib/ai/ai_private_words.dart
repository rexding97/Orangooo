import 'package:shared_preferences/shared_preferences.dart';

/// 用户自己填的遮挡词（家人姓名、小区名等），发给 AI 之前换成代号。
/// 只存本机，不同步、不上传。
abstract final class AiPrivateWords {
  static const _key = 'ai_private_words';
  static const maxCount = 100;
  static const maxLength = 30;

  static List<String> load(SharedPreferences prefs) => prefs.getStringList(_key) ?? const [];

  /// 返回实际存下的词：去空白、去重；单个字太容易误伤，不收。
  static Future<List<String>> save(SharedPreferences prefs, Iterable<String> words) async {
    final clean = {
      for (final w in words)
        if (w.trim() case final t when t.runes.length >= 2 && t.runes.length <= maxLength) t,
    }.take(maxCount).toList();
    await prefs.setStringList(_key, clean);
    return clean;
  }
}
