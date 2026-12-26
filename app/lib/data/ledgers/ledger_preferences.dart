import 'package:shared_preferences/shared_preferences.dart';

import '../database/app_database.dart';

/// 某一本账看到的本机设置：少数几项按账本隔离，其余（主题、AI 渠道等）全局共用。
///
/// 用法和 [SharedPreferences] 完全一样，在账本作用域里覆盖
/// `sharedPreferencesProvider` 即可，读写这些设置的代码不用改。
class LedgerPreferences implements SharedPreferences {
  LedgerPreferences._(this._base, this.localId);

  /// 第一本账直接用原来的键，老用户的设置原样保留。
  static SharedPreferences scope(SharedPreferences prefs, String localId) {
    final base = prefs is LedgerPreferences ? prefs._base : prefs;
    return localId == AppDatabase.firstLedgerId ? base : LedgerPreferences._(base, localId);
  }

  /// 整份本机设置，不受当前账本作用域限制；迁移全部账本时用。
  static SharedPreferences baseOf(SharedPreferences prefs) =>
      prefs is LedgerPreferences ? prefs._base : prefs;

  final SharedPreferences _base;
  final String localId;

  /// 内容只对某一本账有意义的设置。
  static const Set<String> scopedKeys = {
    'demo.billUuids',
    'demo.autoSeedDisabled',
    'demo.clearedAt',
    'default_account_id_v1',
    'ai_reflect_status_v1',
    'ai_reflect_last_day_v1',
  };

  /// 删除账本时一并清掉它的设置。
  static Future<void> removeAll(SharedPreferences prefs, String localId) async {
    final scoped = scope(prefs, localId);
    for (final key in scopedKeys) {
      await scoped.remove(key);
    }
  }

  String _key(String key) => scopedKeys.contains(key) ? '$key@$localId' : key;

  @override
  Set<String> getKeys() => {
    for (final key in _base.getKeys())
      if (key.endsWith('@$localId'))
        key.substring(0, key.length - localId.length - 1)
      else if (!scopedKeys.contains(key.split('@').first))
        key,
  };

  @override
  Object? get(String key) => _base.get(_key(key));
  @override
  bool? getBool(String key) => _base.getBool(_key(key));
  @override
  int? getInt(String key) => _base.getInt(_key(key));
  @override
  double? getDouble(String key) => _base.getDouble(_key(key));
  @override
  String? getString(String key) => _base.getString(_key(key));
  @override
  List<String>? getStringList(String key) => _base.getStringList(_key(key));
  @override
  bool containsKey(String key) => _base.containsKey(_key(key));

  @override
  Future<bool> setBool(String key, bool value) => _base.setBool(_key(key), value);
  @override
  Future<bool> setInt(String key, int value) => _base.setInt(_key(key), value);
  @override
  Future<bool> setDouble(String key, double value) => _base.setDouble(_key(key), value);
  @override
  Future<bool> setString(String key, String value) => _base.setString(_key(key), value);
  @override
  Future<bool> setStringList(String key, List<String> value) =>
      _base.setStringList(_key(key), value);
  @override
  Future<bool> remove(String key) => _base.remove(_key(key));

  @override
  Future<bool> clear() => _base.clear();
  @override
  Future<void> reload() => _base.reload();
  @override
  // ignore: deprecated_member_use
  Future<bool> commit() => _base.commit();
}
