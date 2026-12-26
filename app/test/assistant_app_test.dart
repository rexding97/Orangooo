import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:chengtuan_ledger/ai/agent_actions.dart';
import 'package:chengtuan_ledger/ai/agent_icon_actions.dart';
import 'package:chengtuan_ledger/ai/ai_channel.dart';
import 'package:chengtuan_ledger/ai/assistant_api.dart';
import 'package:chengtuan_ledger/ai/assistant_app.dart';
import 'package:chengtuan_ledger/ai/assistant_pages.dart';
import 'package:chengtuan_ledger/ai/brain/system_prompts.dart';
import 'package:chengtuan_ledger/core/icons/drawn_icon.dart';
import 'package:chengtuan_ledger/core/router/app_router.dart';
import 'package:chengtuan_ledger/core/services/app_info_service.dart';
import 'package:chengtuan_ledger/core/services/gallery_service.dart';
import 'package:chengtuan_ledger/core/services/screenshot_capture_service.dart';
import 'package:chengtuan_ledger/core/theme/app_themes.dart';
import 'package:chengtuan_ledger/core/theme/home_layout.dart';
import 'package:chengtuan_ledger/core/theme/theme_controller.dart';
import 'package:chengtuan_ledger/data/cloud_backup/cloud_backup_controller.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_contracts.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_providers.dart';
import 'package:chengtuan_ledger/data/media/media_store.dart';
import 'package:chengtuan_ledger/data/providers.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/repositories/item_repository.dart';
import 'package:chengtuan_ledger/data/repositories/member_repository.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
import 'package:chengtuan_ledger/p2p/p2p_contracts.dart';
import 'package:chengtuan_ledger/sync/sync_backend.dart';
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'ledger_ui_fakes.dart';

class _Vault implements CloudBackupVault {
  String? text;
  @override
  Future<String?> read() async => text;
  @override
  Future<void> write(String? value) async => text = value;
}

/// 和真的一样，按地址认出是不是作者的发现服务。
class _Node extends FakeNode {
  _Node() : super(builtInSignalUrl: 'https://signal.test');
  @override
  Future<void> updateSettings(P2pSettings next) => super.updateSettings(
    P2pSettings(
      signalUrl: next.signalUrl,
      signalAccessKey: next.signalAccessKey,
      builtInSignal: next.signalUrl == builtInSignalUrl,
      originalsOnWifi: next.originalsOnWifi,
      keepAlive: next.keepAlive,
      startOnBoot: next.startOnBoot,
    ),
  );
}

class _Capture extends ScreenshotCaptureService {
  List<Map<String, dynamic>> samples = [];
  List<Map<String, dynamic>> rules = [];
  @override
  Future<List<Map<String, dynamic>>> getPageSamples() async => samples;
  @override
  Future<List<Map<String, dynamic>>> getTriggerRules() async => rules;
  @override
  Future<List<Map<String, dynamic>>> addTriggerRuleFromSample(int id) async =>
      rules = [...rules, {...samples.singleWhere((s) => s['id'] == id), 'id': 90 + id}];
  @override
  Future<List<Map<String, dynamic>>> removeTriggerRule(int id) async =>
      rules = [for (final r in rules) if (r['id'] != id) r];
  @override
  Future<void> clearPageSamples() async => samples = [];

  ShotWatch shots = const ShotWatch();
  PhotoAccess grants = PhotoAccess.all;
  @override
  Future<ShotWatch> getShotWatch() async => shots;
  @override
  Future<ShotWatch> setShotWatch(bool on) async => shots = ShotWatch(on: on && grants == PhotoAccess.all, access: grants);

  List<Map<String, dynamic>> pages = [];
  @override
  Future<List<Map<String, dynamic>>> getManualPages() async => pages;
  @override
  Future<bool> autoShowManualPage(int id) async {
    pages = [for (final p in pages) p['id'] == id ? {...p, 'state': 'auto'} : p];
    return true;
  }

  @override
  Future<void> clearManualPages() async => pages = [];

  bool tile = false;
  CaptureTileResult tileAnswer = CaptureTileResult.added;
  @override
  Future<bool> isCaptureTileAdded() async => tile;
  @override
  Future<CaptureTileResult> addCaptureTile() async {
    tile = tileAnswer == CaptureTileResult.added;
    return tileAnswer;
  }

  BubbleLook? bubble = const BubbleLook();
  @override
  Future<BubbleLook?> getBubbleLook() async => bubble;
  @override
  Future<BubbleLook?> setBubbleLook(BubbleLook look) async => bubble = look;

  bool enabled = false, ocrOnly = false, always = false, sampling = false, allowed = false, refuses = false;
  int hide = 15;

  @override
  bool get isSupported => true;
  @override
  Future<bool> isAccessibilityEnabled() async => allowed;
  @override
  Future<bool> isCaptureEnabled() async => enabled;
  @override
  Future<bool> setCaptureEnabled(bool v) async => refuses ? enabled : enabled = v;
  @override
  Future<bool> isOcrOnly() async => ocrOnly;
  @override
  Future<bool> setOcrOnly(bool v) async => ocrOnly = v;
  @override
  Future<bool> isAlwaysShow() async => always;
  @override
  Future<bool> setAlwaysShow(bool v) async => always = v;
  @override
  Future<bool> isSamplingEnabled() async => sampling;
  @override
  Future<bool> setSamplingEnabled(bool v) async => sampling = v;
  @override
  Future<int> getAutoHideSeconds() async => hide;
  @override
  Future<int> setAutoHideSeconds(int v) async => hide = v;
}

class _Gallery extends GalleryService {
  const _Gallery();

  @override
  Future<bool> canTrash() async => true;
}

class _Info extends AppInfoService {
  const _Info();
  @override
  Future<AppInfo> load() async => const AppInfo(version: '0.6.1', build: '125');

  static LauncherIcon? icon = LauncherIcon.standard;
  @override
  Future<LauncherIcon?> launcherIcon() async => icon;
  @override
  Future<LauncherIcon?> setLauncherIcon(LauncherIcon next) async => icon = next;
}

final _appProvider = Provider((ref) => AssistantApp(ref));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase db;
  late ProviderContainer container;
  late AgentActionExecutor executor;
  late _Capture capture;
  late FakeNode node;
  late FakeBackend backend;
  late FakeP2pLedger p2p;
  late FakeLedgerManager manager;
  late SharedPreferences prefs;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
    db = AppDatabase(NativeDatabase.memory(), deviceId: 'app');
    await seedIfNeeded(db, now: DateTime(2026, 12, 1));
    final dir = await Directory.systemTemp.createTemp('chengtuan_assistant_app_');
    capture = _Capture();
    node = _Node();
    backend = FakeBackend(LedgerMode.p2p, status: const SyncStatus(phase: SyncPhase.idle, pendingCount: 2));
    p2p = FakeP2pLedger(
      devices: [
        PeerDevice(deviceId: 'a', name: '小橙的手机', isSelf: true, online: true, publicKey: Uint8List(0), memberUuid: 'm1'),
        PeerDevice(deviceId: 'b', name: '小团的手机', isSelf: false, online: false, publicKey: Uint8List(0), memberUuid: 'm2'),
      ],
    );
    manager = FakeLedgerManager([testLedger('main', '家', mode: LedgerMode.p2p), testLedger('b', '旅行')]);
    manager.runtimes['main'] = LedgerRuntime(
      localId: 'main',
      db: db,
      mediaStore: MediaStore(dir),
      backendFactory: (_) => backend,
    );
    container = ProviderContainer(
      overrides: [
        sharedPreferencesProvider.overrideWithValue(prefs),
        appDatabaseProvider.overrideWithValue(db),
        mediaStoreProvider.overrideWithValue(MediaStore(dir)),
        screenshotCaptureServiceProvider.overrideWithValue(capture),
        galleryServiceProvider.overrideWithValue(const _Gallery()),
        p2pNodeServiceProvider.overrideWithValue(node),
        p2pLedgerServiceProvider.overrideWithValue(p2p),
        syncBackendProvider.overrideWithValue(backend),
        ledgerIdentityProvider.overrideWithValue(LedgerIdentity.local),
        ledgerManagerProvider.overrideWithValue(manager),
        cloudBackupVaultProvider.overrideWithValue(_Vault()),
        appInfoServiceProvider.overrideWithValue(const _Info()),
      ],
    );
    executor = AgentActionExecutor(db, prefs: prefs, app: container.read(_appProvider));
    addTearDown(() async {
      // 同步服务在后台读完启动信息再关库。
      await Future<void>.delayed(const Duration(milliseconds: 50));
      container.dispose();
      await db.close();
      await dir.delete(recursive: true);
    });
  });

  AgentAction action(String name, Map<String, dynamic> args) =>
      AgentAction(id: 'a1', name: name, risk: agentActionRisk(name), arguments: args);
  Future<AgentPreparedAction> prepare(Map<String, Object> values) => executor.prepare(
    action('settings.update', {
      'changes': [for (final e in values.entries) {'key': e.key, 'value': e.value}],
    }),
  );
  Matcher fails(String message) =>
      throwsA(isA<AgentActionException>().having((e) => e.message, 'message', contains(message)));

  test('每一项设置都读得到、改得动，改完再读就是新的值，撤销回到原来', () async {
    final app = container.read(_appProvider);
    for (final s in assistantSettings) {
      if (const ['cloud_backup', 'ai_channel', 'device_name'].contains(s.key)) continue;
      final old = (await app.value(s))!;
      final Object next = app.optionsOf(s)?.firstWhere((c) => c != old) ?? !(old as bool);
      final prep = await prepare({s.key: next});
      expect(await app.value(s), old, reason: '${s.key} 准备时不能改');
      expect(prep.direct, s.direct, reason: s.key);
      final done = await executor.execute(prep);
      expect(await app.value(s), next, reason: s.key);
      await executor.undo(done.undo);
      expect(await app.value(s), old, reason: '${s.key} 撤销');
    }
    // 名字、说明不能重复，免得 AI 分不清。
    expect({for (final s in assistantSettings) s.key}, hasLength(assistantSettings.length));
    expect({for (final s in assistantSettings) s.name}, hasLength(assistantSettings.length));
  });

  test('会读屏幕、把文字发到别处、耗电的都要确认；只有显示和习惯类直接改', () {
    expect({for (final s in assistantSettings) if (s.direct) s.key}, {
      'theme',
      'theme_follow_system',
      'capture_always_show',
      'capture_auto_hide',
      'trash_originals',
      'trash_system_shots',
      'ai_note_level',
      'ai_use_memory',
      'ai_daily_reflect',
      'p2p_originals_on_wifi',
      'device_name',
      'auto_check_update',
    });
  });

  test('AI 自己写成 L0、只读，也跳不过确认', () async {
    final prep = await executor.prepare(
      const AgentAction(
        id: 'x',
        name: 'settings.update',
        risk: 'L0',
        arguments: {
          'direct': true,
          'changes': [
            {'key': 'capture_enabled', 'value': true, 'direct': true},
          ],
        },
      ),
    );
    expect(prep.direct, isFalse);
  });

  test('混着要确认的一起改时整张确认；后来手动改过的，撤销不盖掉', () async {
    final prep = await prepare({'theme': '抹茶牛奶', 'capture_enabled': true});
    expect(prep.direct, isFalse);
    expect(prep.preview, contains('悬浮球'));
    final done = await executor.execute(prep);
    expect(done.cardSummary, contains('无障碍权限'));
    await container.read(themeControllerProvider.notifier).setTheme('peach-oolong');
    final text = await executor.undo(done.undo);
    expect(text, contains('后来又改过'));
    expect(container.read(themeControllerProvider).themeId, 'peach-oolong');
    expect(capture.enabled, isFalse);
  });

  test('有一项没改成时，前面改好的也改回去', () async {
    capture.refuses = true;
    final before = container.read(themeControllerProvider).themeId;
    final prep = await prepare({'theme': '抹茶牛奶', 'capture_enabled': true});
    await expectLater(executor.execute(prep), fails('手机没有改成'));
    expect(container.read(themeControllerProvider).themeId, before);
  });

  test('写错的、改不了的都说原因', () async {
    await expectLater(prepare({'nope': true}), fails('app.get'));
    await expectLater(prepare({'theme': '不存在'}), fails('只能选'));
    await expectLater(prepare({'theme_follow_system': '随便'}), fails('true 或 false'));
    await expectLater(prepare({'theme_follow_system': false}), fails('已经是「关」'));
    await expectLater(prepare({'device_name': '长' * 21}), fails('1 到 20'));
    await expectLater(executor.execute(await prepare({'cloud_backup': true})), fails('网盘自动备份'));
    await expectLater(executor.execute(await prepare({'ai_channel': '自己的 AI'})), fails('AI 渠道'));
    expect(AiChannelSettings.load(prefs).isCustom, isFalse);
  });

  ThemeState theme() => container.read(themeControllerProvider);
  Future<AgentExecution> look(Map<String, dynamic> args) async {
    final prep = await executor.prepare(action('app.run', args));
    expect(prep.direct, isTrue, reason: '改样子不用确认');
    return executor.execute(prep);
  }

  test('助手改首页、悬浮团子、桌面图标：只改说到的，能撤销，能恢复原样', () async {
    HomeLayout home() => container.read(homeLayoutProvider);
    _Info.icon = LauncherIcon.standard;
    final first = await look({
      'do': 'home.update',
      'show': ['成员筛选', '汇总卡'],
      'stats': ['今天支出', '预算还剩'],
      'images': '小图',
      'greeting': '',
    });
    expect(home().blocks, [HomeBlock.members, HomeBlock.summary, HomeBlock.bills], reason: '账单列表一定在');
    expect(home().stats, [HomeStat.today, HomeStat.budget]);
    expect((home().images, home().greeting, home().title, home().jar), (HomeImages.small, '', '橙团记账', true));
    await look({'do': 'home.update', 'title': '小窝的账', 'jar': false});
    expect((home().title, home().images), ('小窝的账', HomeImages.small));
    // 重开还在。
    container.invalidate(homeLayoutProvider);
    expect(home().title, '小窝的账');
    expect(await executor.undo(first.undo), contains('没有动'), reason: '后来又改过，不盖掉');
    expect(home().title, '小窝的账');

    final small = await look({'do': 'bubble.update', 'size': 40, 'opacity': 60});
    await look({'do': 'bubble.update', 'x': 8});
    expect(capture.bubble, const BubbleLook(size: 40, opacity: 60, x: 8, y: 40));
    await look({'do': 'bubble.update', 'position': '默认'});
    await executor.undo(small.undo);
    expect(capture.bubble, const BubbleLook());
    await look({'do': 'bubble.update', 'size': 60});

    final icon = await look({'do': 'app.icon', 'icon': '夜里'});
    expect(_Info.icon, LauncherIcon.night);
    await executor.undo(icon.undo);
    expect(_Info.icon, LauncherIcon.standard);
    await look({'do': 'app.icon', 'icon': '账本'});
    await look({'do': 'theme.create', 'name': '海边', 'colors': {'primary': '#5CC8B4', 'background': '#F3FBF9'}});

    final data = (await executor.runRead(action('app.get', {'about': ['look']}))).data['look'] as Map;
    expect((data['home'] as Map)['title'], '小窝的账');
    expect(data['bubble'], {'size': 60, 'opacity': 100});
    expect(data['app_icon'], '账本');

    // 只恢复说到的那样。
    await look({'do': 'look.reset', 'what': ['悬浮团子']});
    expect((capture.bubble, home().title), (const BubbleLook(), '小窝的账'));
    final reset = await look({'do': 'look.reset'});
    expect((home(), _Info.icon, theme().themeId), (const HomeLayout(), LauncherIcon.standard, defaultThemeId));
    expect(theme().mine.single.name, '海边', reason: '自己配的颜色还留着');
    await executor.undo(reset.undo);
    expect((home().title, _Info.icon, theme().spec.name), ('小窝的账', LauncherIcon.book, '海边'));
    await look({'do': 'look.reset'});

    await expectLater(look({'do': 'look.reset'}), fails('没有要恢复的'));
    await expectLater(look({'do': 'home.update', 'show': ['天气']}), fails('汇总卡'));
    await expectLater(look({'do': 'home.update', 'stats': ['收入', '净结余', '笔数', '待报销']}), fails('最多 3 个'));
    await expectLater(look({'do': 'home.update', 'title': ''}), fails('10 个字'));
    await expectLater(look({'do': 'bubble.update', 'size': 200}), fails('36 到 72'));
    await expectLater(look({'do': 'app.icon', 'icon': '彩虹'}), fails('只能是'));
    capture.bubble = null;
    _Info.icon = null;
    await expectLater(look({'do': 'bubble.update', 'size': 40}), fails('没有悬浮团子'));
    await expectLater(look({'do': 'app.icon', 'icon': '夜里'}), fails('不能换'));
    _Info.icon = LauncherIcon.standard;
  });

  test('助手画图标：给几个挑，挑中才换；坏的点子去掉，全坏才让它重画；能撤销', () async {
    const good = "<rect x='14' y='24' width='36' height='26' rx='6' fill='white'/>";
    Future<Category> cat() async => (await (db.select(db.categories)..where((c) => c.name.equals('奶茶'))).get()).single;
    Map<String, dynamic> draw(List<Object> ideas, {String category = '餐饮/奶茶', List<int?>? picked}) => {
      'do': 'icon.draw',
      'icons': [
        {'category': category, 'ideas': ideas},
      ],
      'picked': ?picked,
    };
    const ideas = [
      {'name': '方杯', 'draw': good},
      {'name': '坏的', 'draw': '<image/>'},
      {'name': '圆杯', 'draw': "<circle cx='32' cy='32' r='14' fill='c1'/>"},
    ];
    final before = await cat();
    final prep = await executor.prepare(action('app.run', draw(ideas)));
    expect(prep.direct, isFalse, reason: '全家都能看到，要用户挑了才换');
    expect([for (final i in IconChoice.of(prep.action.arguments).single.ideas) i.name], ['方杯', '圆杯']);
    expect(IconChoice.of(prep.action.arguments).single.ideas.first.icon.slot, before.colorSlot, reason: '圆底沿用原来的颜色');
    expect((await cat()).iconRef, before.iconRef);

    final done = await executor.execute(await executor.prepare(action('app.run', draw(ideas, picked: [1]))));
    expect(done.cardSummary, contains('圆杯'));
    final now = await cat();
    expect(now.iconType, 'custom');
    final file = container.read(mediaStoreProvider).iconFile(now.iconRef);
    expect(DrawnIcon.ofFile(file)!.shapes, contains('circle'));
    await executor.undo(done.undo);
    expect(((await cat()).iconType, (await cat()).iconRef), (before.iconType, before.iconRef));

    await expectLater(executor.execute(await executor.prepare(action('app.run', draw(ideas, picked: [null])))), fails('一个都没挑'));
    await expectLater(executor.prepare(action('app.run', draw([ideas[1]]))), fails('image'));
    await expectLater(executor.prepare(action('app.run', draw(ideas, category: '不存在'))), fails('找不到分类'));
    // 只给一个分类画时，AI 常把外面那层省掉。
    final flat = await executor.prepare(action('app.run', {'do': 'icon.draw', 'category': '奶茶', 'ideas': ideas, 'color': 4}));
    expect(flat.summary, contains('餐饮/奶茶'));
    expect(IconChoice.of(flat.action.arguments).single.ideas.first.icon.slot, 3);

    final how = (await executor.runRead(action('app.get', {'about': ['icons']}))).data['icons'] as Map;
    expect(how['how'], contains('"do":"icon.draw"'));
    expect(how['built_in'], contains('奶茶'));
  });

  test('助手配颜色：配好就换上，能接着调、能撤销，重开还在', () async {
    const colors = {
      'primary': '#5CC8B4',
      'background': '#F3FBF9',
      'accents': ['#FFD98E', '#9EE6CF', '#9CCBFF', '#C9B6FF'],
    };
    final before = theme().themeId;
    final made = await look({'do': 'theme.create', 'name': '海盐薄荷', 'colors': colors});
    expect(theme().spec.name, '海盐薄荷');
    final tuned = await look({
      'do': 'theme.update',
      'name': '海盐薄荷',
      'colors': {'primary': '#8FDCCD'},
    });
    expect(theme().mine.single.toJson()['primary'], '#8FDCCD');
    expect(theme().mine.single.toJson()['background'], '#F3FBF9', reason: '没说要改的不动');

    final data = (await executor.runRead(action('app.get', {'about': ['look', 'settings']}))).data;
    final seen = data['look'] as Map;
    expect(seen['theme'], '海盐薄荷');
    expect((seen['my_themes'] as List).single, containsPair('primary', '#8FDCCD'));
    final choices = (data['settings'] as List).cast<Map<String, dynamic>>().singleWhere((s) => s['key'] == 'theme')['choices'];
    expect(choices, contains('海盐薄荷'));

    final again = ProviderContainer(overrides: [sharedPreferencesProvider.overrideWithValue(prefs)]);
    addTearDown(again.dispose);
    expect(again.read(themeControllerProvider), theme());

    await executor.undo(tuned.undo);
    expect(theme().mine.single.toJson()['primary'], '#5CC8B4');
    await executor.undo(made.undo);
    expect(theme().mine, isEmpty);
    expect(theme().themeId, before);
  });

  test('删自己配的颜色：正在用的换回默认，撤销后原样回来', () async {
    await look({'do': 'theme.create', 'name': '夜航', 'dark': true, 'colors': {'primary': '#7FA8FF', 'background': '#14181F'}});
    final id = theme().themeId;
    final gone = await look({'do': 'theme.delete', 'name': '夜航'});
    expect(theme().themeId, 'cream-strawberry');
    await executor.undo(gone.undo);
    expect(theme().themeId, id);
    expect(theme().spec.isDark, isTrue);

    // 后来自己换了别的，撤销旧操作不能把正在用的换掉。
    final another = await look({'do': 'theme.create', 'name': '橘子', 'colors': {'primary': '#FF9A3C', 'background': '#FFF9F0'}});
    await container.read(themeControllerProvider.notifier).setTheme('taro-milk-tea');
    await executor.undo(another.undo);
    expect(theme().themeId, 'taro-milk-tea');
  });

  test('配颜色写错了，告诉 AI 怎么改', () async {
    Future<void> bad(Map<String, dynamic> args, String why) =>
        expectLater(executor.prepare(action('app.run', args)), fails(why));
    await bad({'do': 'theme.create', 'name': '抹茶牛奶', 'colors': {'primary': '#112233', 'background': '#FFFFFF'}}, '换个名字');
    await bad({'do': 'theme.create', 'name': '红', 'colors': {'primary': 'red', 'background': '#FFFFFF'}}, '#RRGGBB');
    await bad({'do': 'theme.create', 'name': '红', 'colors': {'primary': '#FF0000'}}, 'background');
    await bad({'do': 'theme.update', 'name': '抹茶牛奶', 'colors': {'primary': '#112233'}}, '自带的');
    await bad({'do': 'theme.delete', 'name': '没有的'}, '还没有');
  });

  test('发现服务原来是自己填的：改之前说清楚，不给撤销', () async {
    node.settings = const P2pSettings(signalUrl: 'https://mine.test', signalAccessKey: 'k');
    final prep = await prepare({'p2p_signal': '不用'});
    expect(prep.canUndo, isFalse);
    expect(prep.preview, contains('重新填'));
  });

  test('app.get：设置、同步、备份、账号；不带出密钥和地址', () async {
    node.settings = const P2pSettings(signalUrl: 'https://mine.test', signalAccessKey: 'secret-k');
    final all = (await executor.runRead(
      action('app.get', {
        'about': ['settings', 'sync', 'backup', 'account'],
      }),
    )).data;
    final text = jsonEncode(all);
    expect(text, isNot(contains('secret-k')));
    expect(text, isNot(contains('mine.test')));
    final settings = (all['settings'] as List).cast<Map<String, dynamic>>();
    expect(settings, hasLength(assistantSettings.length));
    expect(settings.singleWhere((s) => s['key'] == 'capture_enabled')['confirm'], isTrue);
    expect(settings.singleWhere((s) => s['key'] == 'theme').containsKey('confirm'), isFalse);
    final sync = all['sync'] as Map;
    expect([for (final l in sync['ledgers'] as List) (l as Map)['name']], ['家', '旅行']);
    expect((sync['this_ledger'] as Map)['waiting_to_sync'], 2);
    expect(sync['devices'], hasLength(2));
    expect((all['backup'] as Map)['cloud_connected'], isFalse);
    expect((all['account'] as Map)['signed_in'], isFalse);
    await expectLater(executor.runRead(action('app.get', {'about': 'x'})), fails('about 只能是'));
  });

  test('app.run：立即同步直接做；本地账本和没连网盘时说清楚', () async {
    Future<String> run(String what) async {
      final prep = await executor.prepare(action('app.run', {'do': what}));
      expect(prep.direct, isTrue);
      expect(prep.canUndo, isFalse);
      return (await executor.execute(prep)).cardSummary;
    }

    expect(await run('sync'), contains('2 条没同步'));
    expect(backend.syncCalls, 1);
    backend.mode = LedgerMode.local;
    await expectLater(run('sync'), fails('只在这台手机上'));
    await expectLater(run('cloud_backup'), fails('还没连接网盘'));
    await expectLater(run('delete_everything'), fails('do 只能是'));
  });

  Future<AgentPreparedAction> step(Map<String, dynamic> args) async {
    final prep = await executor.prepare(action('app.run', args));
    expect(prep.direct, isFalse, reason: '${args['do']} 要先确认');
    return prep;
  }

  test('账本：改名能撤销；切换和新建先存好结果再离开；删除没有这个动作', () async {
    final renamed = await step({'do': 'ledger.rename', 'ledger': '家', 'name': '我们家'});
    expect(renamed.preview, contains('一起用'));
    final done = await executor.execute(renamed);
    expect(manager.ledgers.first.name, '我们家');
    await executor.undo(done.undo);
    expect(manager.ledgers.first.name, '家');
    // 改完又被人改过，撤销不盖掉。
    final again = await executor.execute(await step({'do': 'ledger.rename', 'name': '新家'}));
    await manager.rename('main', '别的名字');
    expect(await executor.undo(again.undo), contains('没有动'));
    expect(manager.ledgers.first.name, '别的名字');

    manager.calls.clear();
    final go = await step({'do': 'ledger.switch', 'ledger': '旅行'});
    expect(go.canUndo, isFalse);
    expect(go.preview, contains('对话也换成'));
    await executor.execute(go);
    expect(manager.calls, isEmpty, reason: '先让这张卡存成已完成');
    await Future<void>.delayed(const Duration(milliseconds: 700));
    expect(manager.calls, ['activate b']);
    await expectLater(step({'do': 'ledger.switch', 'ledger': '旅行'}), fails('现在用的就是'));
    await expectLater(step({'do': 'ledger.switch', 'ledger': '公司'}), fails('没有「公司」这本账'));

    await executor.execute(await step({'do': 'ledger.create', 'name': '装修'}));
    await Future<void>.delayed(const Duration(milliseconds: 700));
    expect(manager.calls.skip(1), ['create 装修 local ready seed=true', 'activate new']);
    await expectLater(executor.prepare(action('app.run', {'do': 'ledger.delete', 'ledger': '旅行'})), fails('do 只能是'));
  });

  test('冲突：列出两版差别，确认后换回；换过的不能再换', () async {
    ConflictEntry entry(int id, ConflictState state) => ConflictEntry(
      id: id,
      table: 'bills',
      rowUuid: 'u$id',
      lost: const {'title': '面', 'amount': 1200},
      kept: const {'title': '面', 'amount': 2100},
      lostDeviceName: '小团的手机',
      createdAt: DateTime(2026, 12, 20),
      state: state,
    );
    p2p.conflicts = [entry(1, ConflictState.fresh), entry(2, ConflictState.restored)];
    final sync = (await executor.runRead(action('app.get', {'about': ['sync']}))).data['sync'] as Map;
    final first = (sync['conflicts'] as List).first as Map;
    expect(first['what'], '账单 · 面 · ¥12.00');
    expect(first['differs'], ['金额：现在 ¥21.00，另一版 ¥12.00']);
    expect(sync['how'], contains('conflict.restore'));
    final prep = await step({'do': 'conflict.restore', 'id': 1});
    expect((prep.diff.single.before, prep.diff.single.after), ('¥21.00', '¥12.00'));
    await executor.execute(prep);
    expect(p2p.calls, ['restore 1']);
    await expectLater(step({'do': 'conflict.restore', 'id': 2}), fails('已经换回来了'));
    await expectLater(step({'do': 'conflict.restore', 'id': 9}), fails('没有 9 这条'));
  });

  test('截屏触发页：屏幕上的文字只给用户看，不给 AI', () async {
    capture.samples = [
      {'id': 1, 'pkg': 'com.tencent.mm', 'activity': 'x', 'title': '和张三的聊天', 'anchors': ['张三'], 'preview': '张三：在吗', 'at': 0},
      {'id': 2, 'pkg': 'com.tencent.mm', 'activity': '', 'title': '空白', 'anchors': <String>[], 'at': 0},
    ];
    Future<String> seen() async => jsonEncode((await executor.runRead(action('app.get', {'about': ['capture']}))).data);
    expect(await seen(), contains('微信'));
    expect(await seen(), isNot(contains('张三')));
    final add = await step({'do': 'trigger.add', 'sample_id': 1});
    expect(add.summary, '添加触发页', reason: '标题会进对话记录，不能带屏幕文字');
    expect(add.diff.single.after, contains('和张三的聊天'));
    await executor.execute(add);
    expect(capture.rules, hasLength(1));
    expect(await seen(), isNot(contains('张三')));
    await expectLater(step({'do': 'trigger.add', 'sample_id': 2}), fails('没有能认出来的特征'));
    await executor.execute(await step({'do': 'trigger.remove', 'rule_id': 91}));
    expect(capture.rules, isEmpty);
    await executor.execute(await step({'do': 'samples.clear'}));
    expect(capture.samples, isEmpty);
    await expectLater(step({'do': 'samples.clear'}), fails('没有记录'));
  });

  test('用户说过不弹的页面，助手能看到也能改回来', () async {
    capture.rules = [
      {'id': 7, 'pkg': 'com.tencent.mm', 'title': '领奖中心', 'anchors': ['领奖中心'], 'mute': true, 'at': 0},
      {'id': 8, 'pkg': 'test.parking', 'app': '停车', 'title': '停车缴费', 'anchors': ['停车缴费'], 'at': 0},
    ];
    final data = (await executor.runRead(action('app.get', {'about': ['capture']}))).data['capture'] as Map;
    expect((data['never_pages'] as List).single['rule_id'], 7);
    expect((data['trigger_pages'] as List).single['app'], '停车');
    expect(jsonEncode(data), isNot(contains('领奖中心')));
    final back = await step({'do': 'trigger.remove', 'rule_id': 7});
    expect(back.summary, '这类页面恢复弹出');
    await executor.execute(back);
    expect(capture.rules.single['id'], 8);
  });

  test('自己截过的页面能让助手设成自动弹；页面叫什么不给 AI', () async {
    capture.pages = [
      {'id': 5, 'pkg': 'test.parking', 'app': '停车', 'title': '橙子停车场', 'how': 'shot', 'count': 2, 'state': 'ask', 'at': 0},
      {'id': 6, 'pkg': 'test.parking', 'app': '停车', 'title': '', 'how': 'tile', 'count': 1, 'state': 'thin', 'at': 0},
    ];
    Future<Map<Object?, Object?>> first() async =>
        (((await executor.runRead(action('app.get', {'about': ['capture']}))).data['capture'] as Map)['taken_pages'] as List).first as Map;
    final seen = await first();
    expect((seen['page_id'], seen['app'], seen['by'], seen['times'], seen['state']), (5, '停车', '系统截图', 2, '不会自动弹'));
    expect(jsonEncode(seen), isNot(contains('橙子停车场')));
    final add = await step({'do': 'trigger.add', 'page_id': 5});
    expect(add.diff.single.after, contains('橙子停车场'));
    await executor.execute(add);
    expect((await first())['state'], '会自动弹');
    await expectLater(step({'do': 'trigger.add', 'page_id': 5}), fails('本来就会'));
    await expectLater(step({'do': 'trigger.add', 'page_id': 6}), fails('文字太少'));
    await expectLater(step({'do': 'trigger.add', 'page_id': 9}), fails('没有这个页面'));
    await executor.execute(await step({'do': 'taken.clear'}));
    expect(capture.pages, isEmpty);
    await expectLater(step({'do': 'taken.clear'}), fails('没有记录'));
  });

  test('系统截图后问我：没给够相册权限时说清楚', () async {
    capture.grants = PhotoAccess.some;
    final prep = await prepare({'capture_system_shots': true});
    expect(prep.direct, isFalse);
    await expectLater(executor.execute(prep), fails('始终允许全部'));
    expect(capture.shots.on, isFalse);
  });

  test('把截屏记账放进下拉快捷开关', () async {
    final app = container.read(_appProvider);
    capture.tileAnswer = CaptureTileResult.manual;
    expect(await app.run('capture_tile'), contains('编辑'));
    capture.tileAnswer = CaptureTileResult.added;
    expect(await app.run('capture_tile'), contains('好了'));
    expect(await app.run('capture_tile'), contains('已经有'));
  });

  group('打开页面', () {
    Future<AgentPreparedAction> open(Map<String, dynamic> args) => executor.prepare(action('page.open', args));

    test('每个名字都能打开，提示词里也都写了', () async {
      final line = RegExp(r'page 只能是：(.+)。').firstMatch(assistantSystemPrompt)![1]!;
      expect(line.split('、'), assistantPages.keys);
      for (final name in assistantPages.keys) {
        if (name == '账单') continue;
        final prep = await open({'page': name});
        expect(prep.direct, isTrue);
        expect(prep.location, startsWith('/'));
      }
      await expectLater(open({'page': '后台'}), fails('没有「后台」页面'));
    });

    test('每个路由要么能打开，要么写明为什么不用', () {
      const skipped = {
        AppRoutes.assistant: '就是对话页自己',
        AppRoutes.pending: '用 app.run 的 pending.open，写法跟着 app.get 的 pending 给',
        AppRoutes.billRefund: '加退款用 refund.add',
        AppRoutes.settingsAccountDetail: '账户 + account',
        AppRoutes.settingsTagDetail: '标签 + tag',
        AppRoutes.settingsItemDetail: '物品 + item',
        AppRoutes.settingsItemNew: '从物品页进',
        AppRoutes.settingsItemEdit: '从物品详情进',
        AppRoutes.ledgerMoved: '别人改了同步方式时自动出现',
        AppRoutes.settingsMigrate: '换独立新版本时由用户自己迁移数据，助手不用打开',
      };
      final source = File('lib/core/router/app_router.dart').readAsStringSync();
      final routes = {
        for (final m in RegExp(r"static const \w+ = '(/[^']*)'").allMatches(source)) m[1]!,
      };
      expect(routes.length, greaterThan(35));
      expect(
        routes.difference({...assistantPages.values, ...skipped.keys}),
        isEmpty,
        reason: '新页面要加到 assistantPages 和提示词里，或写明为什么助手不用打开',
      );
    });

    test('带条件：月份、成员、标签、账户、关键词、账单、物品；找不到就说', () async {
      final ledger = (await db.select(db.ledgers).get()).first;
      final member = (await MemberRepository(db).getMembers()).last;
      final account = (await db.select(db.accounts).get()).first;
      final bill = await BillRepository(db).createBill(
        ledgerId: ledger.id,
        type: BillType.expense,
        amountCents: 100,
        occurredAt: DateTime(2026, 12, 2),
        title: '面',
      );
      final item = await ItemRepository(db).createItem(ledgerId: ledger.id, name: '牙膏', purchasedAt: DateTime(2026, 12, 1));
      final stats = await open({'page': '统计', 'month': '2026-11', 'kind': 'income', 'member': member.name});
      expect(Uri.parse(stats.location).queryParameters, {
        'month': '2026-11',
        'kind': 'income',
        'member': '${member.id}',
      });
      expect(stats.summary, '打开统计 · 2026-11 · 收入 · ${member.name}');
      expect(Uri.parse((await open({'page': '搜索', 'keyword': '咖啡 & 茶'})).location).queryParameters['q'], '咖啡 & 茶');
      expect((await open({'page': '账户', 'account': account.name})).location, '/settings/accounts/${account.id}');
      expect((await open({'page': '账单', 'bill_id': bill})).location, '/bill/$bill');
      expect((await open({'page': '物品', 'item': '牙膏'})).location, '/settings/items/$item');
      final copy = await open({'page': '记一笔', 'copy': bill});
      expect((copy.location, copy.summary), ('/bill/new?copy=$bill', '打开记一笔，照「面」填好'));
      await expectLater(open({'page': '统计', 'month': '十一月'}), fails('YYYY-MM'));
      await expectLater(open({'page': '统计', 'member': '陌生人'}), fails('找不到成员「陌生人」'));
      await expectLater(open({'page': '账单', 'bill_id': 99999}), fails('bill_id'));
    });
  });
}
