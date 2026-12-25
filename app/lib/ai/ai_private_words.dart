/// 遮挡词（家人姓名、小区名等）的规矩。词本身存在账本里，全家共用，
/// 见 `AiPreferencesRepository.privateWords`。
abstract final class AiPrivateWords {
  static const maxCount = 100;
  static const maxLength = 30;

  /// 去空白、去重；单个字太容易误伤，不收。
  static List<String> clean(Iterable<String> words) => {
        for (final w in words)
          if (w.trim() case final t when t.runes.length >= 2 && t.runes.length <= maxLength) t,
      }.take(maxCount).toList();
}
