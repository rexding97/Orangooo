// 真实服务端联调：设置 LEDGER_E2E_URL 时才运行，否则跳过。只用自己新注册的账号。
import 'dart:io';

import 'package:chengtuan_ledger/sync/server_account.dart';
import 'package:chengtuan_ledger/sync/sync_models.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'p2p/p2p_test_helpers.dart' show MemorySecretStore;

final _url = Platform.environment['LEDGER_E2E_URL'];

void main() {
  test('两台手机：看设备、移除、改密码、注销', () async {
    final user = 'acc${DateTime.now().millisecondsSinceEpoch}';
    Future<ServerAccount> phone(String name) async {
      SharedPreferences.setMockInitialValues({'device.id': 'dev-$name'});
      return ServerAccount(
        prefs: await SharedPreferences.getInstance(),
        secrets: MemorySecretStore(),
        deviceName: () async => name,
      );
    }

    Matcher says(String text) => throwsA(isA<SyncException>().having((e) => e.message, 'message', contains(text)));
    final a = await phone('手机甲');
    await a.register(serverUrl: _url!, username: user, password: 'password-1');
    final b = await phone('手机乙');
    await b.signIn(serverUrl: _url!, username: user, password: 'password-1');

    final devices = await a.devices();
    expect({for (final d in devices) d.name: d.current}, {'手机甲': true, '手机乙': false});
    expect(DateTime.now().difference(devices.first.lastSeen!).inMinutes.abs(), lessThan(2));
    await a.removeDevice(devices.firstWhere((d) => !d.current).id);
    await expectLater(b.devices(), says('登录已过期'));
    expect(b.expired, isTrue);

    await b.signIn(serverUrl: _url!, username: user, password: 'password-1');
    await expectLater(a.changePassword(oldPassword: '错的', newPassword: 'password-2'), says('当前密码不对'));
    await a.changePassword(oldPassword: 'password-1', newPassword: 'password-2');
    expect(await a.devices(), hasLength(1));
    await expectLater(b.devices(), says('登录已过期'));
    await b.signIn(serverUrl: _url!, username: user, password: 'password-2');
    await b.signOut();
    for (var i = 0; i < 50 && (await a.devices()).length > 1; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(await a.devices(), hasLength(1), reason: '退出后不该还挂在列表里');

    await expectLater(a.deleteAccount('错的'), says('当前密码不对'));
    await a.deleteAccount('password-2');
    await expectLater(a.signIn(serverUrl: _url!, username: user, password: 'password-2'), says('用户名或密码不正确'));
  }, skip: _url == null ? '未设置 LEDGER_E2E_URL，跳过真实服务端联调' : null);
}
