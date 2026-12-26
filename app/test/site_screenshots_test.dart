// 生成官网（site/）用的界面截图，数据全是编的。平时跳过；界面改版后这样重拍：
//   SITE_SHOTS=1 flutter test test/site_screenshots_test.dart
// 图存到 build/site_shots/，再用 site/build.py --shots 转成网页用的格式。
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:drift/native.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart' show FontLoader;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:chengtuan_ledger/ai/ai_draft_store.dart';
import 'package:chengtuan_ledger/ai/ai_import_job.dart';
import 'package:chengtuan_ledger/ai/assistant_api.dart';
import 'package:chengtuan_ledger/ai/assistant_controller.dart';
import 'package:chengtuan_ledger/app.dart';
import 'package:chengtuan_ledger/core/router/app_router.dart';
import 'package:chengtuan_ledger/core/theme/theme_controller.dart';
import 'package:chengtuan_ledger/core/widgets/svg_asset_cache.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_providers.dart';
import 'package:chengtuan_ledger/data/media/media_store.dart';
import 'package:chengtuan_ledger/data/providers.dart';
import 'package:chengtuan_ledger/data/repositories/account_repository.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/repositories/tag_repository.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
import 'package:chengtuan_ledger/features/p2p/devices_page.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_contracts.dart';
import 'package:chengtuan_ledger/sync/sync_providers.dart';
import 'package:chengtuan_ledger/sync/sync_service.dart';

import 'ledger_ui_fakes.dart';
import 'sync_test_helpers.dart';
import 'test_fonts.dart';

const _paidBox = Rect.fromLTRB(60, 820, 1020, 900);
const _otherBox = Rect.fromLTRB(60, 1020, 1020, 1100);

class _ScriptedApi implements AssistantApi, AgentAssistantApi {
  _ScriptedApi(this.turns);
  final List<Map<String, dynamic>> turns;

  @override
  Future<AgentTurn> agent(Map<String, dynamic> body) async => AgentTurn.fromJson(turns.removeAt(0));

  @override
  Future<AssistantReply> chat(Map<String, dynamic> body) => throw UnimplementedError();

  @override
  void close() {}
}

class _Factory implements AssistantApiFactory {
  _Factory(this.api);
  final AssistantApi api;

  @override
  AssistantApi create({required String baseUrl, required String token}) => api;
}

Finder _key(String k) => find.byKey(ValueKey(k));

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 8; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 40)));
    await tester.pump(const Duration(milliseconds: 100));
  }
  await tester.pumpAndSettle();
}

Future<void> _until(WidgetTester tester, bool Function() done) async {
  for (var i = 0; i < 300 && !done(); i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pump(const Duration(milliseconds: 20));
  }
  expect(done(), isTrue, reason: '等太久了');
  await _settle(tester);
}

void _phone(WidgetTester tester) {
  tester.view
    ..physicalSize = const Size(780, 1688)
    ..devicePixelRatio = 2
    ..padding = const FakeViewPadding(top: 64)
    ..viewPadding = const FakeViewPadding(top: 64);
  addTearDown(tester.view.reset);
}

Future<void> _shoot(WidgetTester tester, String name) async {
  // 助手输入框的光标会闪，截图前收起焦点。
  FocusManager.instance.primaryFocus?.unfocus();
  await _settle(tester);
  await tester.runAsync(() async {
    final view = tester.binding.renderViews.first;
    final layer = view.debugLayer! as OffsetLayer;
    final image = await layer.toImage(Offset.zero & tester.view.physicalSize);
    final png = await image.toByteData(format: ui.ImageByteFormat.png);
    final dir = Directory('build/site_shots')..createSync(recursive: true);
    File('${dir.path}/$name.png').writeAsBytesSync(png!.buffer.asUint8List());
    image.dispose();
  });
}

/// 画一张假的付款截图，「实付款」在 [_paidBox]。
Future<File> _receipt(String path) async {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder)..drawColor(const Color(0xffffffff), BlendMode.src);
  void text(String s, double y, {double? left, double? right, double size = 46, int color = 0xff222222}) {
    final painter = TextPainter(
      text: TextSpan(
        text: s,
        style: TextStyle(fontFamily: 'Roboto', fontSize: size, color: Color(color)),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    final x = left ?? (right != null ? right - painter.width : (1080 - painter.width) / 2);
    painter.paint(canvas, Offset(x, y));
  }

  canvas.drawRect(const Rect.fromLTWH(0, 0, 1080, 300), Paint()..color = const Color(0xff7a5a45));
  text('街角咖啡', 120, size: 64, color: 0xffffffff);
  text('支付成功', 400, size: 52, color: 0xff3f8f5f);
  text('¥19.90', 500, size: 130);
  for (final (y, left, right) in [
    (690.0, '热拿铁 ×1', '¥24.00'),
    (830.0, '实付款', '¥19.90'),
    (1030.0, '会员卡支付', '实付 ¥18.90'),
    (1220.0, '优惠', '-¥4.10'),
    (1320.0, '下单时间', '09:42'),
    (1420.0, '取餐方式', '到店自取'),
  ]) {
    text(left, y, left: 90);
    text(right, y, right: 990);
  }
  final image = await recorder.endRecording().toImage(1080, 2000);
  final png = await image.toByteData(format: ui.ImageByteFormat.png);
  return File(path)..writeAsBytesSync(png!.buffer.asUint8List());
}

/// 天数为 0 就是今天；只记到已经过去的时刻。
const _bills = [
  (0, 8, 12, '地铁', '交通', 400, 0, '支付宝'),
  (0, 9, 5, '生椰拿铁', '咖啡', 1850, 1, '微信支付'),
  (0, 12, 10, '番茄牛腩饭', '正餐', 2800, 0, '微信支付'),
  (1, 19, 40, '一周的菜和水果', '水果', 13260, 1, '微信支付'),
  (1, 12, 30, '兰州拉面', '正餐', 2200, 0, '微信支付'),
  (2, 20, 11, '羊毛围巾', '衣服', 16900, 1, '支付宝'),
  (3, 18, 40, '洗衣液和纸巾', '日用', 6450, 1, '微信支付'),
  (3, 9, 5, '手冲咖啡', '咖啡', 2600, 1, '微信支付'),
  (5, 15, 0, '两张电影票', '娱乐', 8800, 0, '支付宝'),
  (6, 9, 20, '燕麦拿铁', '咖啡', 2200, 0, '微信支付'),
  (8, 19, 0, '家里电费', '水电', 18630, 0, '支付宝'),
  (10, 9, 30, '美式', '咖啡', 1500, 1, '微信支付'),
  (12, 18, 0, '周末火锅', '正餐', 21400, 1, '微信支付'),
];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final skip = Platform.environment['SITE_SHOTS'] != '1';

  setUpAll(() async {
    if (skip) return;
    await loadTestFonts();
    // 和手机上的字更接近；没有就用测试字体。
    final nicer = File('/System/Library/Fonts/Hiragino Sans GB.ttc');
    if (nicer.existsSync()) {
      await (FontLoader('Roboto')..addFont(nicer.readAsBytes().then(ByteData.sublistView))).load();
    }
    WidgetsApp.debugAllowBannerOverride = false;
    await SvgAssetCache.preload();
  });

  testWidgets('首页、统计、核对金额、助手', (tester) async {
    _phone(tester);
    late AppDatabase db;
    late MediaStore media;
    late SharedPreferences prefs;
    late Directory tmp;
    final now = DateTime.now();
    await tester.runAsync(() async {
      SharedPreferences.setMockInitialValues({});
      prefs = await SharedPreferences.getInstance();
      tmp = await Directory.systemTemp.createTemp('site_shots_');
      media = MediaStore(Directory('${tmp.path}/support'));
      await media.ensureDirectories();
      db = AppDatabase(NativeDatabase.memory(), deviceId: 'site');
      await seedIfNeeded(db, now: DateTime(now.year, now.month));
      final ledger = (await db.select(db.ledgers).get()).first;
      final cats = await db.select(db.categories).get();
      final members = await db.select(db.members).get();
      final accounts = await AccountRepository(db).getAccounts();
      Future<void> add(DateTime at, String title, String cat, int cents, int who, String acc, BillType type) {
        final kind = type == BillType.income ? CategoryKind.income : CategoryKind.expense;
        final account = accounts.firstWhere((a) => a.name == acc, orElse: () => accounts.first);
        final sameKind = cats.where((c) => c.kind == kind);
        return BillRepository(db).createBill(
          ledgerId: ledger.id,
          type: type,
          amountCents: cents,
          categoryId: sameKind.firstWhere((c) => c.name == cat, orElse: () => sameKind.first).id,
          accountId: account.id,
          account: account.name,
          occurredAt: at,
          title: title,
          note: '',
          memberId: members[who].id,
        );
      }

      for (final (days, h, m, title, cat, cents, who, acc) in _bills) {
        final at = DateTime(now.year, now.month, now.day - days, h, m);
        await add(at, title, cat, cents, who, acc, BillType.expense);
      }
      await add(DateTime(now.year, now.month, now.day - 10, 9), '工资', '工资', 980000, 0, '银行卡', BillType.income);

      final store = AiDraftStore(media.rootDir);
      final shot = await _receipt('${tmp.path}/shot.png');
      final id = '${now.microsecondsSinceEpoch}';
      await store.keepImages(id, [shot.path]);
      List<double> box(Rect r) => [r.left, r.top, r.right, r.bottom];
      store.write(id, {
        'mode': 'auto',
        'images': ['0.png'],
        'zero_amount_drafts': 0,
        'drafts': [
          {
            'type': 'expense',
            'amount_cents': 1990,
            'title': '热拿铁',
            'category': '餐饮/咖啡',
            'account': '微信支付',
            'occurred_at': DateTime(now.year, now.month, now.day, 9, 42).toIso8601String(),
            'image_indexes': [0],
            'original': {'title': '热拿铁'},
            'amount_check': {
              'issues': [
                {'level': 'block', 'code': 'other_paid', 'message': '还有一处实付 18.90'},
              ],
              'sources': [
                [0, 4],
                [0, 5],
              ],
            },
            'amount_shots': [
              {'image': 0, 'text': '实付款 ¥19.90', 'box': box(_paidBox)},
              {'image': 0, 'text': '会员卡支付 实付 ¥18.90', 'box': box(_otherBox)},
            ],
          },
        ],
      });
    });

    String month(int d) => DateTime(now.year, now.month, d).toIso8601String().substring(0, 10);
    final api = _ScriptedApi([
      {
        'reply': '我先查一下',
        'actions': [
          {'id': 'a', 'name': 'bill.query', 'summary': '查咖啡', 'arguments': {
              'categories': ['餐饮/咖啡'],
              'ranges': [{'label': '这个月', 'start': month(1), 'end': month(now.day)}],
            }},
        ],
      },
      {
        'reply': '这个月喝了 [[5 杯|s1]]，一共 [[¥101.40|s1]]。',
        'final': true,
        'suggestions': ['给这些打上「提神」标签'],
      },
      {
        'reply': '给这 5 笔加上「提神」标签，确认后生效。',
        'actions': [
          {
            'id': 'act_1',
            'name': 'bill.batch_update',
            'arguments': {
              'set': 's1',
              'patch': {'add_tags': ['提神']},
            },
          },
        ],
      },
    ]);
    final container = ProviderContainer(
      overrides: [
        sharedPreferencesProvider.overrideWithValue(prefs),
        appDatabaseProvider.overrideWithValue(db),
        mediaStoreProvider.overrideWithValue(media),
        assistantApiFactoryProvider.overrideWithValue(_Factory(api)),
        syncApiFactoryProvider.overrideWithValue(FakeSyncApiFactory(FakeSyncBackend())),
      ],
    );
    addTearDown(() async {
      container.dispose();
      await db.close();
      tmp.deleteSync(recursive: true);
    });
    await tester.pumpWidget(UncontrolledProviderScope(container: container, child: const ChengtuanApp()));
    await _settle(tester);

    await tester.tap(_key('ai-pending'));
    await _settle(tester);
    await _until(tester, () => find.descendant(of: _key('amount-review'), matching: find.byType(AspectRatio)).evaluate().length == 2);
    await _shoot(tester, 'review');
    // 核对完存好，首页上就没有待核对的提示了。
    await tester.ensureVisible(_key('amount-confirm'));
    await tester.tap(_key('amount-confirm'));
    await _settle(tester);
    await tester.tap(_key('add-bill-confirm'));
    await _until(tester, () => container.read(aiJobsProvider).isEmpty);

    final sync = container.read(syncServiceProvider);
    unawaited(sync.login(serverUrl: 'https://ledger.test', username: 'demo', password: 'demo-pass'));
    await _until(tester, () => sync.loggedIn && !sync.syncing && sync.state == SyncState.idle);
    final router = container.read(appRouterProvider);
    router.go(AppRoutes.home);
    await _settle(tester);
    // 收起「记好了」的提示条。
    for (final e in find.byType(SnackBar).evaluate().toList()) {
      ScaffoldMessenger.of(e).clearSnackBars();
    }
    await _shoot(tester, 'home');

    await tester.tap(_key('nav-stats'));
    await _settle(tester);
    await _shoot(tester, 'stats');
    router.go(AppRoutes.home);
    await _settle(tester);

    await tester.runAsync(() async {
      final ledger = (await db.select(db.ledgers).get()).first;
      await TagRepository(db).createTag(ledgerId: ledger.id, name: '提神', colorSlot: 1);
    });
    await _settle(tester);
    await tester.tap(_key('nav-assistant'));
    await _settle(tester);
    for (final text in ['这个月咖啡花了多少？', '给这些打上「提神」标签']) {
      await tester.enterText(_key('assistant-input'), text);
      await tester.pump();
      await tester.tap(_key('assistant-send'));
      await _until(tester, () => !assistantBusy(container.read(assistantProvider)));
    }
    await _shoot(tester, 'assistant');
  }, skip: skip);

  testWidgets('设备直连', (tester) async {
    final now = DateTime.now();
    await pumpLedgerPage(
      tester,
      const DevicesPage(),
      members: [testMember(1, 'm-me', '橙子'), testMember(2, 'm-her', '团子')],
      identity: const LedgerIdentity(memberUuid: 'm-me', ownerKey: 'm-me', displayName: '橙子'),
      lastBackup: now.subtract(const Duration(hours: 9)),
      overrides: [
        p2pLedgerServiceProvider.overrideWithValue(
          FakeP2pLedger(
            devices: [
              testDevice('self', '橙子的手机', self: true),
              testDevice('p1', '团子的手机', member: 'm-her', online: true, last: now.subtract(const Duration(minutes: 2))),
            ],
          ),
        ),
      ],
    );
    _phone(tester);
    await _settle(tester);
    await _shoot(tester, 'devices');
  }, skip: skip);
}
