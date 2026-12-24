import 'package:chengtuan_ledger/p2p/p2p_contracts.dart';
import 'package:chengtuan_ledger/p2p/p2p_node.dart';
import 'p2p_test_helpers.dart' show MemorySecretStore;
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 安装包自带的默认发现服务：没填过就用它，填过或停用过按用户的来。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const url = 'https://signal.example.test';
  const key = 'built-in-key';

  late SharedPreferences prefs;
  late MemorySecretStore secrets;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
    secrets = MemorySecretStore();
  });

  Future<P2pNode> open({String builtInUrl = url}) async {
    final node = P2pNode(
      prefs: prefs,
      secrets: secrets,
      builtInSignalUrl: builtInUrl,
      builtInSignalKey: builtInUrl.isEmpty ? '' : key,
    );
    await node.loadSettings();
    return node;
  }

  test('没带默认地址时和以前一样：什么都不填就是空的', () async {
    final node = await open(builtInUrl: '');
    expect(node.settings.signalUrl, '');
    expect(node.settings.builtInSignal, isFalse);
  });

  test('没填过：用自带的地址和口令，本机不另存一份', () async {
    final node = await open();
    expect(node.settings.signalUrl, url);
    expect(node.settings.signalAccessKey, key);
    expect(node.settings.builtInSignal, isTrue);

    // 只改别的开关，不会把自带的地址当成用户填的存下来。
    await node.updateSettings(
      P2pSettings(signalUrl: url, signalAccessKey: key, keepAlive: false),
    );
    expect(prefs.getString('p2p.signal_url_v1'), isNull);
    expect(await secrets.read('signal_access_key_v1'), isNull);
    expect((await open()).settings.builtInSignal, isTrue);
    expect((await open()).settings.keepAlive, isFalse);
  });

  test('填了自己的：一直用自己的；换回自带的地址、口令留空，就回到自带的', () async {
    var node = await open();
    await node.updateSettings(
      const P2pSettings(signalUrl: 'https://mine.example.test', signalAccessKey: 'mine'),
    );
    node = await open();
    expect(node.settings.signalUrl, 'https://mine.example.test');
    expect(node.settings.signalAccessKey, 'mine');
    expect(node.settings.builtInSignal, isFalse);

    await node.updateSettings(const P2pSettings(signalUrl: url));
    node = await open();
    expect(node.settings.builtInSignal, isTrue);
    expect(node.settings.signalAccessKey, key);
    expect(await secrets.read('signal_access_key_v1'), isNull);
  });

  test('停用过：重开后还是停用，不会悄悄连回自带的', () async {
    var node = await open();
    await node.updateSettings(const P2pSettings());
    node = await open();
    expect(node.settings.signalUrl, '');
    expect(node.settings.builtInSignal, isFalse);
  });

  test('地址和自带的一样、口令是自己的：按自己填的算', () async {
    var node = await open();
    await node.updateSettings(const P2pSettings(signalUrl: url, signalAccessKey: 'other'));
    node = await open();
    expect(node.settings.builtInSignal, isFalse);
    expect(node.settings.signalAccessKey, 'other');
  });
}
