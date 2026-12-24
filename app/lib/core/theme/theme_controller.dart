import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'app_themes.dart';

/// 外观设置：选中的主题 id + 是否跟随系统深色模式。
class ThemeState {
  const ThemeState({required this.themeId, required this.followSystem});

  final String themeId;
  final bool followSystem;

  ThemeState copyWith({String? themeId, bool? followSystem}) {
    return ThemeState(
      themeId: themeId ?? this.themeId,
      followSystem: followSystem ?? this.followSystem,
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is ThemeState &&
          other.themeId == themeId &&
          other.followSystem == followSystem);

  @override
  int get hashCode => Object.hash(themeId, followSystem);
}

/// 在 `main()` 里用 `SharedPreferences.getInstance()` 的结果 override。
final sharedPreferencesProvider = Provider<SharedPreferences>((ref) {
  throw UnimplementedError('请在 main() 中 override sharedPreferencesProvider');
});

class ThemeController extends Notifier<ThemeState> {
  static const _themeKey = 'appearance.themeId';
  static const _followSystemKey = 'appearance.followSystem';

  SharedPreferences get _prefs => ref.read(sharedPreferencesProvider);

  @override
  ThemeState build() {
    final prefs = ref.watch(sharedPreferencesProvider);
    final savedId = prefs.getString(_themeKey);
    final themeId = (savedId != null && appThemeSpecs.containsKey(savedId))
        ? savedId
        : defaultThemeId;
    return ThemeState(
      themeId: themeId,
      followSystem: prefs.getBool(_followSystemKey) ?? false,
    );
  }

  Future<void> setTheme(String themeId) async {
    if (!appThemeSpecs.containsKey(themeId)) {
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
