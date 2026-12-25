import 'dart:convert';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'app_themes.dart';
import 'custom_theme.dart';

/// 外观设置：选中的主题 id + 是否跟随系统深色模式。
class ThemeState {
  const ThemeState({required this.themeId, required this.followSystem, this.mine = const []});

  final String themeId;
  final bool followSystem;

  /// 自己配的颜色，只在这台手机上。
  final List<CustomTheme> mine;

  /// 选中的那一套。
  AppThemeSpec get spec => mine.where((t) => t.id == themeId).firstOrNull?.toSpec() ?? themeSpecById(themeId);

  ThemeState copyWith({String? themeId, bool? followSystem, List<CustomTheme>? mine}) {
    return ThemeState(
      themeId: themeId ?? this.themeId,
      followSystem: followSystem ?? this.followSystem,
      mine: mine ?? this.mine,
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is ThemeState &&
          other.themeId == themeId &&
          other.followSystem == followSystem &&
          listEquals(other.mine, mine));

  @override
  int get hashCode => Object.hash(themeId, followSystem, Object.hashAll(mine));
}

/// 在 `main()` 里用 `SharedPreferences.getInstance()` 的结果 override。
final sharedPreferencesProvider = Provider<SharedPreferences>((ref) {
  throw UnimplementedError('请在 main() 中 override sharedPreferencesProvider');
});

class ThemeController extends Notifier<ThemeState> {
  static const _themeKey = 'appearance.themeId';
  static const _followSystemKey = 'appearance.followSystem';
  static const _mineKey = 'appearance.myThemes';

  SharedPreferences get _prefs => ref.read(sharedPreferencesProvider);

  @override
  ThemeState build() {
    final prefs = ref.watch(sharedPreferencesProvider);
    final savedId = prefs.getString(_themeKey);
    final mine = _load(prefs);
    final themeId = savedId != null && (appThemeSpecs.containsKey(savedId) || mine.any((t) => t.id == savedId))
        ? savedId
        : defaultThemeId;
    return ThemeState(
      themeId: themeId,
      followSystem: prefs.getBool(_followSystemKey) ?? false,
      mine: mine,
    );
  }

  static List<CustomTheme> _load(SharedPreferences prefs) {
    try {
      final raw = jsonDecode(prefs.getString(_mineKey) ?? '[]');
      return [for (final t in raw is List ? raw : const []) ?CustomTheme.fromJson(t)];
    } on FormatException {
      return const [];
    }
  }

  /// 存一套自己的配色；编号一样的换掉。
  Future<void> saveMine(CustomTheme theme) => _setMine([
    for (final t in state.mine)
      if (t.id == theme.id) theme else t,
    if (!state.mine.any((t) => t.id == theme.id)) theme,
  ]);

  /// 正在用的删掉后回到默认主题。
  Future<void> deleteMine(String id) async {
    if (state.themeId == id) await setTheme(defaultThemeId);
    await _setMine([for (final t in state.mine) if (t.id != id) t]);
  }

  Future<void> _setMine(List<CustomTheme> mine) async {
    state = state.copyWith(mine: mine);
    await _prefs.setString(_mineKey, jsonEncode([for (final t in mine) t.toJson()]));
  }

  Future<void> setTheme(String themeId) async {
    if (!appThemeSpecs.containsKey(themeId) && !state.mine.any((t) => t.id == themeId)) {
      throw ArgumentError.value(themeId, 'themeId', '未知主题');
    }
    state = state.copyWith(themeId: themeId);
    await _prefs.setString(_themeKey, themeId);
  }

  Future<void> setFollowSystem(bool value) async {
    state = state.copyWith(followSystem: value);
    await _prefs.setBool(_followSystemKey, value);
  }
}

final themeControllerProvider =
    NotifierProvider<ThemeController, ThemeState>(ThemeController.new);
