// 用真实的 AI 跑一遍助手调整配置，看提示词好不好用。平时不跑，要给环境变量：
//
// 没有账号时 token 写 trial:加 64 位十六进制，走免费试用。
//
//   LEDGER_AI_URL=http://127.0.0.1:50090 LEDGER_AI_TOKEN=登录拿到的 token \
//     flutter test test/ai_real_assistant_test.dart
//
// 每一步助手说了什么、做了什么都会打印出来。写动作这里直接执行，相当于用户每次都点确认。

import 'dart:convert';
import 'dart:io';

import 'package:chengtuan_ledger/ai/agent_actions.dart';
import 'package:chengtuan_ledger/ai/ai_context_builder.dart';
import 'package:chengtuan_ledger/ai/ai_server.dart';
import 'package:chengtuan_ledger/ai/assistant_api.dart';
import 'package:chengtuan_ledger/ai/assistant_app.dart';
import 'package:chengtuan_ledger/ai/assistant_controller.dart';
import 'package:chengtuan_ledger/ai/import/import_file.dart';
import 'package:chengtuan_ledger/core/services/app_info_service.dart';
import 'package:chengtuan_ledger/core/services/app_news.dart';
import 'package:chengtuan_ledger/core/services/screenshot_capture_service.dart';
import 'package:chengtuan_ledger/core/theme/home_layout.dart';
import 'package:chengtuan_ledger/core/theme/theme_controller.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/media/media_store.dart';
import 'package:chengtuan_ledger/data/providers.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/repositories/category_repository.dart';
import 'package:chengtuan_ledger/data/repositories/ledger_repository.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
import 'package:chengtuan_ledger/sync/sync_providers.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

final _url = Platform.environment['LEDGER_AI_URL'] ?? '';
final _token = Platform.environment['LEDGER_AI_TOKEN'] ?? '';

class _Chat {
  _Chat(this.db, this.executor, this.api);

  final AppDatabase db;
  final AgentActionExecutor executor;
  final AgentAssistantApi api;
  final List<Map<String, String>> messages = [];
  final List<String> actions = [];
  int autoSteps = 0;

  /// 说一句话，一直做到助手给出最终回答；返回最后的回答。
  Future<String> say(String text) async {
    // ignore: avoid_print
    print('\n用户：$text');
    messages.add({'role': 'user', 'content': text});
    final context = await buildAiImportContext(db, forAssistant: true, relevantTo: text);
    final observations = <Map<String, dynamic>>[];
    var last = '';
    for (var round = 0; round < 8; round++) {
      final turn = await api.agent({
        'context': context,
        'messages': messages,
        'observations': observations,
        'with_file': false,
      });
      if (turn.reply.trim().isNotEmpty) last = turn.reply.trim();
      final reads = [for (final a in turn.actions) if (agentActionRisk(a.name) == 'L0') a];
      final writes = [
        for (final a in turn.actions)
          if (isAllowedAgentAction(a.name) && agentActionRisk(a.name) != 'L0') a,
      ];
      // ignore: avoid_print
      print('助手（第 ${round + 1} 步${turn.more ? '，还有下一步' : ''}）：${turn.reply}');
      if (writes.isNotEmpty) {
        final notes = <String>[];
        for (final action in writes.take(3)) {
          actions.add(action.name);
          try {
            final prep = await executor.prepare(action);
            // ignore: avoid_print
            print('  确认卡：${prep.summary}｜${prep.preview}${prep.warning.isEmpty ? '' : '｜${prep.warning}'}');
            for (final d in prep.diff) {
              // ignore: avoid_print
              print('    ${d.label}：${d.before} → ${d.after}');
            }
            final done = await executor.execute(prep);
            notes.add('操作：${prep.summary}（已完成）');
            // ignore: avoid_print
            print('  已执行：${done.cardSummary}');
          } on AgentActionException catch (e) {
            // ignore: avoid_print
            print('  没做成 ${action.name} ${jsonEncode(action.arguments)}：${e.message}');
            observations.add({'action': action.name, 'error': e.message});
          }
        }
        if (notes.isEmpty) continue;
        messages.add({'role': 'assistant', 'content': '〔${notes.join('；')}〕\n$last'});
        if (turn.more && autoSteps++ < 4) return say('已确认，继续');
        return last;
      }
      if (reads.isNotEmpty) {
        for (final action in reads.take(2)) {
          actions.add(action.name);
          try {
            final obs = await executor.runRead(action);
            observations.add(obs.toJson());
            // ignore: avoid_print
            print('  查了 ${action.name} ${jsonEncode(action.arguments)}：${obs.summary}');
          } on AgentActionException catch (e) {
            observations.add({'action': action.name, 'error': e.message});
          }
        }
        continue;
      }
      messages.add({'role': 'assistant', 'content': last});
      return last;
    }
    return last;
  }
}

void main() {
  final skip = _url.isEmpty || _token.isEmpty ? '没给 LEDGER_AI_URL / LEDGER_AI_TOKEN' : null;

  late AppDatabase db;
  late _Chat chat;

  setUp(() async {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    SharedPreferences.setMockInitialValues({});
    db = AppDatabase(NativeDatabase.memory(), deviceId: 'real-ai');
    await seedIfNeeded(db, now: DateTime(2026, 12, 1));
    final ledger = await LedgerRepository(db).getDefaultLedger();
    final cats = await CategoryRepository(db).getCategories();
    int cat(String name) => cats.firstWhere((c) => c.name == name && c.kind == CategoryKind.expense).id;
    final bills = BillRepository(db);
    for (final (title, name, cents) in [
      ('珍珠奶茶', '奶茶', 1800),
      ('生椰拿铁', '咖啡', 2200),
      ('美式咖啡', '咖啡', 1500),
      ('皇家猫粮 2kg', '其他', 12800),
      ('猫粮试吃装', '其他', 2900),
      ('楼下面馆', '正餐', 2500),
    ]) {
      await bills.createBill(
        ledgerId: ledger.id,
        type: BillType.expense,
        amountCents: cents,
        categoryId: cat(name),
        occurredAt: DateTime.now().subtract(const Duration(days: 2)),
        title: title,
      );
    }
    final api = HttpAssistantApi(baseUrl: _url, token: _token);
    addTearDown(api.close);
    addTearDown(db.close);
    chat = _Chat(db, AgentActionExecutor(db, prefs: await SharedPreferences.getInstance()), api);
  });

  Future<List<String>> names(CategoryKind kind) async => [
    for (final c in await CategoryRepository(db).getCategories())
      if (c.kind == kind) c.name,
  ];

  test('合并分类：奶茶和咖啡并成「饮品」，账单跟着过去', () async {
    await chat.say('把餐饮下面的奶茶和咖啡合并成一个分类，叫「饮品」');
    final now = await names(CategoryKind.expense);
    expect(now, contains('饮品'));
    expect(now, isNot(contains('咖啡')));
    final drink = (await CategoryRepository(db).getCategories()).firstWhere((c) => c.name == '饮品');
    final moved = (await db.select(db.bills).get()).where((b) => b.categoryId == drink.id);
    expect(moved, hasLength(3));
  }, skip: skip, timeout: const Timeout(Duration(minutes: 5)));

  test('先建分类再挪账单：确认后自己接着做', () async {
    await chat.say('在宠物下面新建一个「猫粮」分类，然后把标题里带猫粮的账单都改到这个分类里');
    final food = (await CategoryRepository(db).getCategories()).where((c) => c.name == '猫粮').firstOrNull;
    expect(food, isNotNull);
    final moved = (await db.select(db.bills).get()).where((b) => b.categoryId == food!.id);
    expect(moved, hasLength(2));
    expect(chat.actions, containsAll(['config.update', 'bill.batch_update']));
  }, skip: skip, timeout: const Timeout(Duration(minutes: 5)));

  test('账户：加两张卡，停用现金', () async {
    await chat.say('帮我加一张招行信用卡和一张建行储蓄卡，现金我不用了，停掉');
    final accounts = await db.select(db.accounts).get();
    expect(accounts.where((a) => a.name.contains('招') && a.kind == AccountKind.credit), hasLength(1));
    expect(accounts.where((a) => a.name.contains('建') && a.kind == AccountKind.debit), hasLength(1));
    expect(accounts.firstWhere((a) => a.name == '现金').archived, isTrue);
  }, skip: skip, timeout: const Timeout(Duration(minutes: 5)));

  test('标签：新建一级和二级，再改名', () async {
    await chat.say('加一个标签「出差」，下面再加「北京」和「上海」两个子标签');
    await chat.say('把「出差」改名叫「差旅」');
    final tags = await db.select(db.tags).get();
    final live = [for (final t in tags) if (t.deletedAt == null) t.name];
    expect(live, containsAll(['差旅', '北京', '上海']));
    expect(live, isNot(contains('出差')));
  }, skip: skip, timeout: const Timeout(Duration(minutes: 5)));

  test('周期记账、存钱目标、预算：新建、暂停、删除', () async {
    await chat.say('每个月 1 号交房租 3000，从银行卡出，记到居家里，帮我设成周期记账；再建一个存钱目标「旅行」，目标两万');
    var rules = [for (final r in await db.select(db.recurringRules).get()) if (r.deletedAt == null) r];
    expect(rules, hasLength(1));
    expect(rules.single.amount, 300000);
    expect(rules.single.enabled, isTrue);
    final goals = [for (final g in await db.select(db.savingsGoals).get()) if (g.deletedAt == null) g];
    expect(goals.single.name, '旅行');
    expect(goals.single.targetAmount, 2000000);

    await chat.say('餐饮这个月预算定 1500');
    await chat.say('房租那个先暂停，餐饮的预算也不要了，删掉');
    rules = [for (final r in await db.select(db.recurringRules).get()) if (r.deletedAt == null) r];
    expect(rules.single.enabled, isFalse);
    final budgets = [for (final b in await db.select(db.budgets).get()) if (b.deletedAt == null) b];
    expect(budgets, isEmpty);
  }, skip: skip, timeout: const Timeout(Duration(minutes: 5)));

  group('改样子', () {
    late ProviderContainer container;
    late _Phone phone;

    setUp(() async {
      final prefs = await SharedPreferences.getInstance();
      final dir = await Directory.systemTemp.createTemp('chengtuan_real_look_');
      phone = _Phone();
      container = ProviderContainer(
        overrides: [
          sharedPreferencesProvider.overrideWithValue(prefs),
          appDatabaseProvider.overrideWithValue(db),
          mediaStoreProvider.overrideWithValue(MediaStore(dir)),
          screenshotCaptureServiceProvider.overrideWithValue(phone),
          appInfoServiceProvider.overrideWithValue(const _Icons()),
        ],
      );
      final app = Provider((ref) => AssistantApp(ref));
      chat = _Chat(db, AgentActionExecutor(db, prefs: prefs, app: container.read(app)), chat.api);
      addTearDown(() async {
        container.dispose();
        await dir.delete(recursive: true);
      });
    });

    test('配颜色，再调淡', () async {
      final before = container.read(themeControllerProvider).themeId;
      await chat.say('帮我做一套海盐薄荷的颜色');
      final made = container.read(themeControllerProvider);
      expect(made.themeId, isNot(before));
      expect(made.mine, hasLength(1));
      await chat.say('底色再淡一点，按钮别那么绿，偏蓝一些');
      expect(container.read(themeControllerProvider).mine, hasLength(1), reason: '是调整，不是又做一套');
      expect(container.read(themeControllerProvider).mine.single, isNot(made.mine.single));
    }, skip: skip, timeout: const Timeout(Duration(minutes: 3)));

    test('一句话改好几处', () async {
      await chat.say('首页别显示标签那排，汇总卡下面我想看今天花了多少和预算还剩多少。悬浮团子小一点、透明一点，放左边');
      final home = container.read(homeLayoutProvider);
      expect(home.shows(HomeBlock.tags), isFalse);
      expect(home.shows(HomeBlock.members), isTrue, reason: '没说的不动');
      expect(home.stats, containsAll([HomeStat.today, HomeStat.budget]));
      expect(phone.bubble.size, lessThan(52));
      expect(phone.bubble.opacity, lessThan(100));
      expect(phone.bubble.x, lessThan(30));
    }, skip: skip, timeout: const Timeout(Duration(minutes: 3)));

    test('换桌面图标，再全部恢复原样', () async {
      await chat.say('桌面上的 App 图标换成晚上那种');
      expect(_Icons.now, LauncherIcon.night);
      await chat.say('算了，样子全部恢复成原来的');
      expect(_Icons.now, LauncherIcon.standard);
    }, skip: skip, timeout: const Timeout(Duration(minutes: 3)));

    test('画图标：一个分类给几个挑，几个分类一起换', () async {
      await chat.say('宠物这个分类的图标换成一只胖胖的橘猫');
      final cats = await CategoryRepository(db).getCategories();
      expect(cats.firstWhere((c) => c.name == '宠物').iconType, 'custom');
      await chat.say('把咖啡和奶茶的图标也重新画一下，两个风格要像一套');
      final now = await CategoryRepository(db).getCategories();
      for (final name in ['咖啡', '奶茶']) {
        expect(now.firstWhere((c) => c.name == name).iconType, 'custom', reason: name);
      }
      if (Platform.environment['LEDGER_ICON_OUT'] case final out?) {
        for (final c in now.where((c) => c.iconType == 'custom')) {
          await container.read(mediaStoreProvider).iconFile(c.iconRef).copy('$out/${c.name}.png');
        }
      }
    }, skip: skip, timeout: const Timeout(Duration(minutes: 3)));
  });

  // 走 App 里真正的对话流程（步数、报告怎么带、打转怎么停都在里面）。
  test('导入微信账单：几步就整理好，多数分好类', () async {
    final prefs = await SharedPreferences.getInstance();
    final dir = await Directory.systemTemp.createTemp('real_ai_import_');
    addTearDown(() => dir.delete(recursive: true));
    final api = _Counting(HttpAssistantApi(baseUrl: _url, token: _token));
    final container = ProviderContainer(
      overrides: [
        sharedPreferencesProvider.overrideWithValue(prefs),
        appDatabaseProvider.overrideWithValue(db),
        mediaStoreProvider.overrideWithValue(MediaStore(dir)),
        aiServerProvider.overrideWithValue(_AnyServer()),
        assistantApiFactoryProvider.overrideWithValue(_OneApi(api)),
      ],
    );
    addTearDown(container.dispose);
    final chat = container.read(assistantProvider.notifier);
    await chat.send(
      '',
      file: await openImportFile(
        (File('${dir.path}/a.csv')..writeAsStringSync(_wechat())).path,
        name: '微信支付账单流水文件.csv',
      ),
    );
    final reply = container.read(assistantProvider).last;
    final file = chat.fileById('f${container.read(assistantProvider).first.id}')!;
    // ignore: avoid_print
    print('问了 ${api.count} 次；${file.ready.length} 笔，没分类 ${file.ready.where((b) => b.categoryId == null).length} 笔\n'
        '${reply.text}\n${[for (final a in reply.actions) ...[a.preview.summary, for (final d in a.preview.diff) '${d.label} ${d.after}']].join('\n')}');
    expect(reply.actions.last.action.name, 'import.preview');
    expect(api.count, lessThan(12));
    expect(file.ready.where((b) => b.categoryId == null).length, lessThan(file.ready.length ~/ 3));
  }, skip: skip, timeout: const Timeout(Duration(minutes: 3)));

  test('新版本改了什么、公告、直接更新', () async {
    final prefs = await SharedPreferences.getInstance();
    final dir = await Directory.systemTemp.createTemp('chengtuan_real_news_');
    final news = _News(prefs: prefs, info: const _Icons(), cacheDir: () async => dir);
    final container = ProviderContainer(
      overrides: [
        sharedPreferencesProvider.overrideWithValue(prefs),
        appDatabaseProvider.overrideWithValue(db),
        appNewsProvider.overrideWithValue(news),
        builtInServerUrlProvider.overrideWithValue(''),
      ],
    );
    addTearDown(() async {
      container.dispose();
      await dir.delete(recursive: true);
    });
    final app = Provider((ref) => AssistantApp(ref));
    chat = _Chat(db, AgentActionExecutor(db, prefs: prefs, app: container.read(app)), chat.api);
    expect(await chat.say('最近有什么公告？新版本改了什么'), allOf(contains('元旦'), contains('语音')));
    await chat.say('那帮我更新吧');
    expect(news.downloads, 1);
    await chat.say('以后别自动检查更新了');
    expect(news.auto, isFalse);
  }, skip: skip, timeout: const Timeout(Duration(minutes: 3)));
}

/// 不联网的新版本和公告。
class _News extends AppNews {
  _News({required super.prefs, required super.info, required super.cacheDir}) {
    feed = AppFeed(
      latest: AppRelease(version: '0.6.4', url: 'https://example.com/a.apk', size: 60000000, sha256: 'a' * 64),
      changelog: const [ReleaseNote(version: '0.6.4', date: '2026-12-30', body: '- 记账可以用**语音**说')],
      notices: const [AppNotice(id: 'n', date: '2026-12-28', title: '元旦当天服务器维护', body: '上午 8 点到 9 点')],
    );
  }

  int downloads = 0;
  @override
  Future<void> check({bool quiet = false}) => load();
  @override
  Future<void> download() async => downloads++;
}

class _Phone extends ScreenshotCaptureService {
  BubbleLook bubble = const BubbleLook();
  @override
  Future<BubbleLook?> getBubbleLook() async => bubble;
  @override
  Future<BubbleLook?> setBubbleLook(BubbleLook look) async => bubble = look;
}

class _Icons extends AppInfoService {
  const _Icons();
  @override
  Future<AppInfo> load() async => const AppInfo(version: '0.6.3', build: '1');
  static LauncherIcon now = LauncherIcon.standard;
  @override
  Future<LauncherIcon?> launcherIcon() async => now;
  @override
  Future<LauncherIcon?> setLauncherIcon(LauncherIcon icon) async => now = icon;
}

class _AnyServer implements AiServer {
  @override
  Future<({String baseUrl, String token})> open() async => (baseUrl: _url, token: _token);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _OneApi implements AssistantApiFactory {
  _OneApi(this.api);
  final AssistantApi api;

  @override
  AssistantApi create({required String baseUrl, required String token}) => api;
}

class _Counting implements AssistantApi, AgentAssistantApi {
  _Counting(this.inner);
  final HttpAssistantApi inner;
  int count = 0;

  @override
  Future<AgentTurn> agent(Map<String, dynamic> body) async {
    count++;
    final turn = await inner.agent(body);
    // ignore: avoid_print
    print('第 $count 次：${turn.reply}｜${[for (final a in turn.actions) '${a.name} ${'${a.arguments['code'] ?? ''}'.length} 字'].join('、')}');
    return turn;
  }

  @override
  Future<AssistantReply> chat(Map<String, dynamic> body) => inner.chat(body);

  @override
  void close() => inner.close();
}

/// 编的微信流水：说明、表头、70 多行，有转账给人、退款、提现。
String _wechat() {
  const shops = [
    ('橙子早餐铺', '豆浆油条', 850), ('街角咖啡', '热拿铁', 1990), ('地铁出行', '乘车', 400), ('团子超市', '日用百货', 6320),
    ('滴滴出行', '快车', 2380), ('美团', '黄焖鸡米饭', 2650), ('中国移动', '话费充值', 5000), ('拼多多平台商户', '收纳盒', 1590),
    ('盒马', '水果蔬菜', 7840), ('橙子', '/', 20000), ('万达影城', '电影票', 7800), ('益丰大药房', '感冒药', 3250),
    ('蜜雪冰城', '柠檬水', 400), ('某某科技有限公司', '会员', 2500),
  ];
  final out = StringBuffer('微信支付账单明细\n微信昵称：[团子]\n\n----------------------微信支付账单明细列表--------------------\n'
      '交易时间,交易类型,交易对方,商品,收/支,金额(元),支付方式,当前状态,交易单号,商户单号,备注\n');
  String yuan(int cents) => '¥${(cents / 100).toStringAsFixed(2)}';
  for (var i = 0; i < 71; i++) {
    final (shop, goods, cents) = shops[i % shops.length];
    final time = '2026-12-${(24 - i ~/ 3).toString().padLeft(2, '0')} ${(8 + i % 12).toString().padLeft(2, '0')}:1${i % 10}:00';
    final amount = cents + i * 10;
    final person = goods == '/';
    out.writeln('$time,${person ? '转账' : '商户消费'},$shop,$goods,支出,${yuan(amount)},零钱,'
        '${i == 7 ? '已退款(${yuan(amount)})' : (person ? '对方已收钱' : '支付成功')},$i,$i,/');
    if (i == 7) out.writeln('$time,拼多多平台商户-退款,$shop,$goods,收入,${yuan(amount)},/,已全额退款,r$i,r$i,/');
  }
  for (var i = 0; i < 4; i++) {
    out.writeln('2026-12-02 09:0$i:00,淘宝-退款,早前的店$i,/,收入,${yuan(1200 + i)},/,已全额退款,x$i,x$i,/');
  }
  out.writeln('2026-12-01 09:00:00,二维码收款,橙子,/,收入,¥300.00,零钱,已收钱,y,y,/');
  return '$out';
}
