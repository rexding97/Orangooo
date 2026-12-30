// 金额待核对：拦住保存、「先存其他的」、留在主页、重启不丢、对照原图。
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:chengtuan_ledger/data/repositories/moment_repository.dart';
import 'package:chengtuan_ledger/ai/ai_draft_store.dart';
import 'package:chengtuan_ledger/ai/ai_import_job.dart';
import 'package:chengtuan_ledger/ai/ai_preferences.dart';
import 'package:chengtuan_ledger/ai/ai_server.dart';
import 'package:chengtuan_ledger/ai/assistant_api.dart';
import 'package:chengtuan_ledger/ai/assistant_controller.dart';
import 'package:chengtuan_ledger/ai/brain/amount_check.dart';
import 'package:chengtuan_ledger/ai/local_ocr_service.dart';
import 'package:chengtuan_ledger/app.dart';
import 'package:chengtuan_ledger/core/router/app_router.dart';
import 'package:chengtuan_ledger/core/theme/theme_controller.dart';
import 'package:chengtuan_ledger/core/widgets/svg_asset_cache.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/media/media_store.dart';
import 'package:chengtuan_ledger/data/providers.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
import 'package:chengtuan_ledger/features/add_bill/add_bill_page.dart';
import 'package:chengtuan_ledger/features/add_bill/widgets/amount_review_card.dart';
import 'package:chengtuan_ledger/features/ai_import/ai_import_page.dart';
import 'package:chengtuan_ledger/features/ai_import/ai_sent_sheet.dart';

import 'test_fonts.dart';

const _box = Rect.fromLTRB(60, 820, 1020, 900);
const _otherBox = Rect.fromLTRB(60, 1020, 1020, 1100);

/// 画一张假的订单截图，「实付款」在 [_box]。
Future<File> _screenshot(String path) async {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder)..drawColor(const Color(0xffffffff), BlendMode.src);
  void text(String s, double x, double y, double size) {
    TextPainter(
        text: TextSpan(
          text: s,
          style: TextStyle(fontFamily: 'Roboto', fontSize: size, color: const Color(0xff222222)),
        ),
        textDirection: TextDirection.ltr,
      )
      ..layout()
      ..paint(canvas, Offset(x, y));
  }

  text('示例咖啡店', 60, 120, 56);
  for (final (i, line) in [
    ('商品总价', '¥32.00'),
    ('优惠', '-¥12.10'),
  ].indexed) {
    text(line.$1, 60, 600 + i * 100, 48);
    text(line.$2, 840, 600 + i * 100, 48);
  }
  text('实付款', 60, 830, 48);
  text('¥19.90', 840, 830, 48);
  text('支付方式', 60, 1030, 48);
  text('示例支付 ¥18.90', 640, 1030, 48);
  final image = await recorder.endRecording().toImage(1080, 2000);
  final png = await image.toByteData(format: ui.ImageByteFormat.png);
  return File(path)..writeAsBytesSync(png!.buffer.asUint8List());
}

Map<String, dynamic> _draft(
  String title,
  int cents, {
  String type = 'expense',
  bool block = false,
  int? otherCents,
  String? category = '餐饮/奶茶',
  List<int> images = const [],
  int? refundOf,
}) => {
  'type': type,
  'amount_cents': cents,
  'title': title,
  'category': type == 'refund' ? null : category,
  'account': '微信支付',
  'occurred_at': '2026-12-18T19:42:00',
  'image_indexes': images,
  'refund_of': refundOf,
  'original': {'title': title},
  if (block) ...{
    'amount_check': {
      'issues': [
        {'level': 'block', 'code': 'other_paid', 'message': '还有一处实付 18.90', 'cents': ?otherCents},
      ],
      'sources': [
        [0, 4],
        [0, 5],
      ],
    },
    'amount_shots': [
      {'image': 0, 'text': '实付款 ¥19.90', 'box': [_box.left, _box.top, _box.right, _box.bottom]},
      {
        'image': 0,
        'text': '支付方式 示例支付 ¥18.90',
        'box': [_otherBox.left, _otherBox.top, _otherBox.right, _otherBox.bottom],
      },
    ],
  },
};

class _AnyServer extends Fake implements AiServer {
  @override
  bool get onTrial => false;
  @override
  Future<({String baseUrl, String token})> open() async => (baseUrl: '', token: '');
}

/// 按写好的顺序回答，记下每次收到的内容。
class _Ai implements AssistantApiFactory, AssistantApi, AgentAssistantApi {
  final turns = <Map<String, dynamic> Function(Map<String, dynamic> body)>[];

  @override
  AssistantApi create({required String baseUrl, required String token}) => this;
  @override
  Future<AgentTurn> agent(Map<String, dynamic> body) async => AgentTurn.fromJson(turns.removeAt(0)(body));
  @override
  Future<AssistantReply> chat(Map<String, dynamic> body) => throw UnimplementedError();
  @override
  void close() {}
}

class _App {
  _App(this.db, this.media, this.prefs);

  final AppDatabase db;
  final MediaStore media;
  final SharedPreferences prefs;
  final ai = _Ai();
  late ProviderContainer container;

  Directory get drafts => Directory(p.join(media.rootDir.path, 'ai_drafts'));
  AiJobsController get jobs => container.read(aiJobsProvider.notifier);

  /// 打开 App；再调一次就是重启。
  Future<void> open(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    container = ProviderContainer(
      overrides: [
        sharedPreferencesProvider.overrideWithValue(prefs),
        appDatabaseProvider.overrideWithValue(db),
        mediaStoreProvider.overrideWithValue(media),
        aiServerProvider.overrideWithValue(_AnyServer()),
        assistantApiFactoryProvider.overrideWithValue(ai),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        key: UniqueKey(),
        container: container,
        child: const ChengtuanApp(),
      ),
    );
    await settle(tester);
  }

  /// 图片解码、写文件这些真正的耗时操作，等到 [done] 为止。
  static Future<void> until(WidgetTester tester, bool Function() done) async {
    for (var i = 0; i < 1000 && !done(); i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(done(), isTrue, reason: '等太久了');
    await settle(tester);
  }

  static Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 6 || (i < 200 && find.byType(CircularProgressIndicator).evaluate().isNotEmpty); i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 40)));
      await tester.pump(const Duration(milliseconds: 100));
    }
    await tester.pumpAndSettle();
  }
}

Future<_App> _app(WidgetTester tester, {List<List<Map<String, dynamic>>> jobs = const []}) async {
  tester.view.physicalSize = const Size(780, 1688);
  tester.view.devicePixelRatio = 2;
  addTearDown(tester.view.reset);
  late _App app;
  await tester.runAsync(() async {
    SharedPreferences.setMockInitialValues({});
    final tmp = await Directory.systemTemp.createTemp('pending_review_');
    final media = MediaStore(Directory('${tmp.path}/support'));
    await media.ensureDirectories();
    final db = AppDatabase(NativeDatabase.memory(), deviceId: 'pending');
    await seedIfNeeded(db, now: DateTime(2026, 12, 1));
    app = _App(db, media, await SharedPreferences.getInstance());
    addTearDown(() async {
      await db.close();
      tmp.deleteSync(recursive: true);
    });
    final store = AiDraftStore(media.rootDir);
    final shot = await _screenshot('${tmp.path}/shot.png');
    for (final (i, drafts) in jobs.indexed) {
      final key = '${DateTime(2026, 12, 20 + i).microsecondsSinceEpoch}';
      await store.keepImages(key, [shot.path]);
      store.write(key, {
        'mode': 'auto',
        'images': ['0.png'],
        'zero_amount_drafts': i == 0 ? 1 : 0,
        'drafts': drafts,
      });
    }
  });
  await app.open(tester);
  return app;
}

Finder _key(String k) => find.byKey(ValueKey(k));

/// 首页那一行「N 笔待核对」。
Finder _pending(int n) => find.descendant(of: _key('ai-pending'), matching: find.text('$n 笔待核对'));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    await loadTestFonts();
    await SvgAssetCache.preload();
  });

  testWidgets('先存其他的：没核对的和挂在它上面的退款留下，重启还在，核对后能存', (tester) async {
    final app = await _app(tester, jobs: [
      [
        _draft('生椰拿铁', 990),
        _draft('手冲咖啡', 1990, block: true, images: [0]),
        _draft('退差价', 100, type: 'refund', refundOf: 1),
        _draft('三明治', 1500),
      ],
    ]);
    expect(_pending(4), findsOneWidget);
    await tester.tap(_key('ai-pending'));
    await _App.settle(tester);
    expect(find.text('先看这 1 笔'), findsOneWidget);
    expect(find.text('等「手冲咖啡」弄好再一起记'), findsOneWidget);
    expect(_key('ai-unread-amounts'), findsOneWidget);
    expect(find.text('记下 2 笔'), findsOneWidget);
    await tester.tap(_key('ai-save-button'));
    await _App.settle(tester);
    expect(find.textContaining('还有 2 笔待核对'), findsOneWidget);
    var bills = await tester.runAsync(() => app.db.select(app.db.bills).get());
    expect(bills!.map((b) => b.title), unorderedEquals(['生椰拿铁', '三明治']));
    expect(await tester.runAsync(() => app.db.select(app.db.refunds).get()), isEmpty);

    // 重启。
    await app.open(tester);
    expect(_pending(2), findsOneWidget);
    final job = app.container.read(aiJobsProvider).single;
    expect(job.drafts!.map((d) => d.title), ['手冲咖啡', '退差价']);
    expect(job.drafts![1].refundTo, job.drafts![0], reason: '退款还跟着原来那笔');
    expect(job.drafts![0].categoryId, isNotNull);
    expect(job.savedBillIds, bills.map((b) => b.id).toSet());

    await tester.tap(_key('ai-pending'));
    await _App.settle(tester);
    // 全都没核对时存不了。
    expect(find.text('先看上面的'), findsOneWidget);
    await tester.tap(_key('ai-save-button'));
    await _App.settle(tester);
    expect(find.byType(AiImportPage), findsOneWidget);
    await tester.ensureVisible(_key('amount-confirm'));
    await tester.tap(_key('amount-confirm'));
    await _App.settle(tester);
    expect(find.text('金额核对过了'), findsOneWidget);
    expect(jsonDecode(_json(app).readAsStringSync())['drafts'][0]['amount_confirmed'], isTrue);
    await tester.tap(_key('ai-save-button'));
    await _App.until(tester, () => find.byType(AiImportPage).evaluate().isEmpty);
    bills = await tester.runAsync(() => app.db.select(app.db.bills).get());
    expect(bills, hasLength(3));
    final refund = await tester.runAsync(() => app.db.select(app.db.refunds).get());
    expect(refund!.single.billId, bills!.firstWhere((b) => b.title == '手冲咖啡').id);
    expect(_key('ai-pending'), findsNothing);
    await app.open(tester);
    expect(_key('ai-pending'), findsNothing);
    expect(app.drafts.listSync(), isEmpty, reason: '记完了截图副本也删掉');
    expect(tester.takeException(), isNull);
  });

  testWidgets('单笔：没核对不能记，可以先留着；裁出原图对照，点「没错」后能记', (tester) async {
    final app = await _app(tester, jobs: [
      [_draft('手冲咖啡', 1990, block: true, images: [0])],
    ]);
    await tester.tap(_key('ai-pending'));
    await _App.settle(tester);
    expect(find.byType(AddBillPage), findsOneWidget);
    expect(_key('amount-review'), findsOneWidget);
    expect(find.textContaining('还有 1 笔没认出金额'), findsOneWidget);
    expect(find.bySemanticsLabel('第 1 张图：实付款 ¥19.90'), findsOneWidget);
    expect(find.text('还有一处实付 18.90'), findsOneWidget);
    final crops = find.descendant(of: _key('amount-review'), matching: find.byType(AspectRatio));
    // 两处都裁出来。
    await _App.until(tester, () => crops.evaluate().length == 2);
    expect(tester.widget<FilledButton>(_key('add-bill-confirm')).onPressed, isNull);
    expect(find.text('保存'), findsNothing, reason: '底部有按钮，右上角不重复放');
    // 打开金额键盘时用右上角的保存，也要拦住。
    await tester.tap(_key('add-bill-amount'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存'));
    await _App.settle(tester);
    expect(find.byType(AddBillPage), findsOneWidget);
    await tester.tap(_key('keypad-collapse'));
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('关闭'));
    await tester.pumpAndSettle();
    await tester.tap(_key('add-bill-keep'));
    await _App.settle(tester);
    expect(_pending(1), findsOneWidget);

    await tester.tap(_key('ai-pending'));
    await _App.settle(tester);
    await tester.ensureVisible(_key('amount-confirm'));
    await tester.tap(_key('amount-confirm'));
    await _App.settle(tester);
    await tester.tap(_key('add-bill-confirm'));
    await _App.until(tester, () => app.container.read(aiJobsProvider).isEmpty);
    final bills = await tester.runAsync(() => app.db.select(app.db.bills).get());
    expect(bills!.single.amount, 1990);
    expect(app.drafts.listSync(), isEmpty);
  });

  testWidgets('单笔：把金额改掉也算核对过，改回原来的数还要确认', (tester) async {
    await _app(tester, jobs: [
      [_draft('手冲咖啡', 1990, block: true, images: [0])],
    ]);
    await tester.tap(_key('ai-pending'));
    await _App.settle(tester);
    await tester.ensureVisible(_key('amount-edit'));
    await tester.tap(_key('amount-edit'));
    await tester.pumpAndSettle();
    await tester.tap(_key('keypad-⌫'));
    await tester.tap(_key('keypad-⌫'));
    await tester.pumpAndSettle();
    expect(_key('amount-review-done'), findsOneWidget);
    await tester.tap(_key('keypad-9'));
    await tester.pumpAndSettle();
    expect(_key('amount-review'), findsOneWidget);
  });

  testWidgets('好几次识别放进一张清单：一起记，撤销回到清单', (tester) async {
    final app = await _app(tester, jobs: [
      [_draft('手冲咖啡', 1990, block: true, otherCents: 1890, images: [0])],
      [_draft('三明治', 1500), _draft('酸奶', 800)],
    ]);
    expect(_pending(3), findsOneWidget);
    expect(find.text('手冲咖啡、三明治、酸奶'), findsOneWidget);
    await tester.tap(_key('ai-pending'));
    await _App.settle(tester);
    expect(find.text('核对 3 笔'), findsOneWidget);
    expect(find.text('截图上有两个实付，是哪个？'), findsOneWidget);
    // 两个金额直接选。
    await tester.tap(_key('amount-other'));
    await _App.settle(tester);
    expect(find.text('-¥18.90'), findsOneWidget);
    expect(find.text('先看这 1 笔'), findsOneWidget, reason: '解决了也留在原处');
    await tester.tap(_key('ai-save-button'));
    await _App.until(tester, () => find.byType(AiImportPage).evaluate().isEmpty);
    expect(find.textContaining('记好了 3 笔'), findsOneWidget);
    Future<List<Bill>> bills() async =>
        (await tester.runAsync(() => (app.db.select(app.db.bills)..where((b) => b.deletedAt.isNull())).get()))!;
    expect((await bills()).map((b) => b.amount), unorderedEquals([1890, 1500, 800]));

    await tester.tap(find.text('撤销'));
    await _App.until(tester, () => find.byType(AiImportPage).evaluate().isNotEmpty);
    await _App.settle(tester);
    expect(await bills(), isEmpty);
    expect(find.text('核对 3 笔'), findsOneWidget);
    expect(find.text('-¥18.90'), findsOneWidget, reason: '选好的金额还在');
    // 撤销以后草稿又在本机了，重启不丢。
    await app.open(tester);
    expect(_pending(3), findsOneWidget);
    expect(app.drafts.listSync(), hasLength(2));
  });

  testWidgets('不像账单的：单笔照样填好，清单里排前面提醒，都能直接记', (tester) async {
    Map<String, dynamic> doubtful() => {
      ..._draft('橙子抱枕', 2350),
      'amount_check': {
        'issues': [
          {'level': 'warn', 'code': 'not_bill', 'message': '可能不是账单：商品页，还没付款', 'field': 'bill'},
        ],
      },
    };
    await _app(tester, jobs: [
      [doubtful()],
    ]);
    await tester.tap(_key('ai-pending'));
    await _App.settle(tester);
    expect(find.byType(AddBillPage), findsOneWidget);
    expect(find.textContaining('可能不是账单：商品页，还没付款'), findsOneWidget);
    expect(find.textContaining('23.5'), findsWidgets);
    await tester.pumpWidget(const SizedBox());

    await _app(tester, jobs: [
      [_draft('三明治', 1500), doubtful()],
    ]);
    await tester.tap(_key('ai-pending'));
    await _App.settle(tester);
    expect(find.text('先看这 1 笔'), findsOneWidget);
    expect(find.text('可能不是账单：商品页，还没付款'), findsOneWidget);
    expect(find.text('记下 2 笔'), findsOneWidget, reason: '只提醒，不拦');
    await tester.tap(find.text('不记这笔'));
    await _App.settle(tester);
    expect(find.text('记下 1 笔'), findsOneWidget);
  });

  testWidgets('不像账单的那一条可以收进时光：图跟过去，这笔不记，其他几笔照常', (tester) async {
    final app = await _app(tester, jobs: [
      [
        _draft('三明治', 1500),
        {
          ..._draft('橙子抱枕', 2350, images: [0]),
          'amount_check': {
            'issues': [
              {'level': 'warn', 'code': 'not_bill', 'message': '可能不是账单：一张生活照', 'field': 'bill'},
            ],
          },
        },
      ],
    ]);
    await tester.tap(_key('ai-pending'));
    await _App.settle(tester);
    expect(find.text('记下 2 笔'), findsOneWidget);
    await tester.tap(find.text('收进时光'));
    await _App.settle(tester);
    await tester.enterText(_key('moment-body'), '团子的新抱枕');
    await tester.tap(_key('moment-save-top'));
    await _App.until(tester, () => _key('moment-save-top').evaluate().isEmpty);
    await _App.settle(tester);
    // 回到清单：那一条标成不记，剩下一笔照常能记。
    expect(find.text('记下 1 笔'), findsOneWidget);
    final moments = (await tester.runAsync(() => MomentRepository(app.db).getMoments()))!;
    expect(moments.single.moment.body, '团子的新抱枕');
    expect(moments.single.images, hasLength(1));
    expect((await tester.runAsync(() => app.db.select(app.db.bills).get()))!, isEmpty);
  });

  testWidgets('同一笔截了两次：后面那条默认不记，照样记也行', (tester) async {
    final app = await _app(tester, jobs: [
      [_draft('手冲咖啡', 1990)],
      [_draft('手冲咖啡（大杯）', 1990), _draft('酸奶', 800)],
    ]);
    await tester.tap(_key('ai-pending'));
    await _App.settle(tester);
    expect(find.text('和另一张截图里的像是同一笔'), findsOneWidget);
    expect(find.text('记下 2 笔'), findsOneWidget);
    expect(find.text('1 笔不记'), findsOneWidget);
    final second = app.container.read(aiJobsProvider)[1].id;
    await tester.tap(_key('review-keep-$second-0'));
    await _App.settle(tester);
    expect(find.text('记下 3 笔'), findsOneWidget);
    await tester.tap(_key('review-skip-$second-0'));
    await _App.settle(tester);
    // 前面那条不记了，后面这条是用户自己选的不记，不替他改。
    final firstJob = app.container.read(aiJobsProvider)[0].id;
    await tester.tap(_key('review-check-$firstJob-0'));
    await _App.settle(tester);
    expect(find.text('记下 1 笔'), findsOneWidget);
  });

  testWidgets('长按多选：改分类、合成一笔都能撤销，跨截图合并图片也带过去', (tester) async {
    final app = await _app(tester, jobs: [
      [_draft('三明治', 1500, images: [0])],
      [_draft('酸奶', 800, images: [0]), _draft('没分类的', 500, category: null)],
    ]);
    await tester.tap(_key('ai-pending'));
    await _App.settle(tester);
    expect(find.text('没认出是哪一类'), findsOneWidget);
    expect(find.text('记下 2 笔'), findsOneWidget);
    final [a, b] = [for (final j in app.container.read(aiJobsProvider)) j.id];
    await tester.longPress(_key('review-row-$a-0'));
    await tester.pumpAndSettle();
    expect(find.text('已选 1 笔'), findsOneWidget);
    await tester.tap(_key('review-row-$b-0'));
    await tester.pumpAndSettle();
    await tester.tap(_key('review-batch-merge'));
    await tester.pumpAndSettle();
    expect(find.text('合成一笔，金额用哪个？'), findsOneWidget);
    await tester.tap(_key('review-merge-sum'));
    // 合并要真的搬图片文件，机器忙时会慢。
    await _App.until(tester, () => find.text('已合成一笔「三明治」').evaluate().isNotEmpty);
    expect(find.text('-¥23.00'), findsOneWidget);
    var jobs = app.container.read(aiJobsProvider);
    expect(jobs[0].drafts!.single.imageIndexes, [0, 1]);
    expect(jobs[1].drafts!.map((d) => d.title), ['没分类的']);
    await tester.tap(find.text('撤销'));
    await _App.until(tester, () => app.container.read(aiJobsProvider)[1].drafts!.length == 2);
    jobs = app.container.read(aiJobsProvider);
    expect(jobs[0].drafts!.single.amountCents, 1500);
    expect(jobs[0].drafts!.single.imageIndexes, [0]);
    expect(jobs[1].drafts, hasLength(2));

    // 全选改账户。
    await tester.longPress(_key('review-row-$a-0'));
    await tester.pumpAndSettle();
    await tester.tap(_key('review-select-all'));
    await tester.pumpAndSettle();
    await tester.tap(_key('review-batch-skip'));
    await _App.settle(tester);
    expect(find.text('都不记，完成'), findsOneWidget);
    await tester.tap(find.text('撤销'));
    await _App.settle(tester);
    expect(find.text('记下 2 笔'), findsOneWidget);
  });

  testWidgets('点开一笔用记一笔的页面改，可以接着看下一笔', (tester) async {
    final app = await _app(tester, jobs: [
      [_draft('三明治', 1500), _draft('酸奶', 800), _draft('酸奶退款', 300, type: 'refund')],
    ]);
    await tester.tap(_key('ai-pending'));
    await _App.settle(tester);
    expect(find.text('退的是哪一笔？'), findsOneWidget);
    final id = app.container.read(aiJobsProvider).single.id;
    await tester.tap(_key('review-row-$id-0'));
    await _App.settle(tester);
    expect(find.text('第 2 笔 · 共 3 笔'), findsOneWidget);
    expect(find.text('更多：优惠、退款、报销、不计入收支'), findsOneWidget);
    await tester.enterText(find.widgetWithText(TextField, '三明治'), '鸡蛋三明治');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pumpAndSettle();
    await tester.tap(_key('draft-next'));
    await _App.settle(tester);
    expect(find.text('第 3 笔 · 共 3 笔'), findsOneWidget);
    expect(tester.widget<IconButton>(_key('draft-next')).onPressed, isNull);
    // 没改过，直接能关。
    await tester.tap(find.byTooltip('关闭'));
    await _App.settle(tester);
    expect(find.text('鸡蛋三明治'), findsOneWidget);

    // 退款当场选原账单：名字对得上的已经列出来了。
    await tester.tap(_key('review-refund-to-$id-1'));
    await _App.settle(tester);
    expect(find.textContaining('退到「酸奶」'), findsOneWidget);
    await tester.tap(_key('ai-save-button'));
    await _App.until(tester, () => find.byType(AiImportPage).evaluate().isEmpty);
    final (bills, refunds) = (await tester.runAsync(() async => (
      await app.db.select(app.db.bills).get(),
      await app.db.select(app.db.refunds).get(),
    )))!;
    expect(bills.map((b) => b.title), ['鸡蛋三明治', '酸奶']);
    expect(refunds.single.billId, bills.last.id);
    expect(tester.takeException(), isNull);
  });

  testWidgets('跟助手说一句就改好、记好；也能从卡片点进清单自己看', (tester) async {
    final app = await _app(tester, jobs: [
      [_draft('纸巾', 1290), _draft('洗衣液', 3990)],
      [_draft('垃圾袋', 990)],
    ]);
    List<int> ids(Map<String, dynamic> body) => [
      for (final b in (((body['observations'] as List).last as Map)['data']['pending'] as Map)['bills'] as List)
        (b as Map)['id'] as int,
    ];
    app.ai.turns.addAll([
      (body) {
        expect((body['context'] as Map)['pending'], 3);
        return {
          'reply': '',
          'actions': [
            {'id': 'r', 'name': 'app.get', 'arguments': {'about': ['pending']}},
          ],
        };
      },
      (body) => {
        'reply': '分类都改成日用了，看看对不对，点「记下」就进账本。',
        'actions': [
          {'id': 'u', 'name': 'app.run', 'arguments': {'do': 'pending.update', 'ids': ids(body), 'category': '日用'}},
          {'id': 's', 'name': 'app.run', 'arguments': {'do': 'pending.save'}},
        ],
      },
    ]);
    await tester.tap(_key('nav-assistant'));
    await _App.settle(tester);
    await tester.enterText(_key('assistant-input'), '这几笔都算日用，全记下');
    await tester.pump();
    await tester.tap(_key('assistant-send'));
    await _App.until(tester, () => !assistantBusy(app.container.read(assistantProvider)));
    final id = app.container.read(assistantProvider).last.id;
    expect(find.text('修改待核对的 3 笔'), findsOneWidget);
    expect(find.text('记下 3 笔'), findsOneWidget);
    expect(find.text('支出 ¥62.70'), findsOneWidget);

    await tester.ensureVisible(_key('assistant-action-$id-s-review'));
    await tester.pumpAndSettle();
    await tester.tap(_key('assistant-action-$id-s-review'));
    await _App.settle(tester);
    expect(find.byType(AiImportPage), findsOneWidget);
    expect(find.textContaining('日用'), findsWidgets);
    await tester.tap(find.byTooltip('返回'));
    await _App.settle(tester);

    await tester.ensureVisible(_key('assistant-action-$id-s-confirm'));
    await tester.pumpAndSettle();
    await tester.tap(_key('assistant-action-$id-s-confirm'));
    await _App.until(tester, () => app.container.read(aiJobsProvider).isEmpty);
    expect(find.text('已记下 3 笔'), findsOneWidget);
    expect(await tester.runAsync(() => app.db.select(app.db.bills).get()), hasLength(3));

    await tester.ensureVisible(_key('assistant-action-$id-s-undo'));
    await tester.pumpAndSettle();
    await tester.tap(_key('assistant-action-$id-s-undo'));
    await _App.until(tester, () => app.container.read(aiJobsProvider).length == 2);
    expect(find.text('已从账本里去掉，放回待核对'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('存到一半的清掉，坏文件不影响别的', (tester) async {
    final app = await _app(tester, jobs: [
      [_draft('三明治', 1500)],
    ]);
    final half = Directory(p.join(app.drafts.path, '1'))..createSync();
    File(p.join(half.path, '0.png')).writeAsStringSync('x');
    final broken = Directory(p.join(app.drafts.path, '2'))..createSync();
    File(p.join(broken.path, 'draft.json')).writeAsStringSync('{坏');
    await app.open(tester);
    expect(_pending(1), findsOneWidget);
    expect(half.existsSync(), isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets('遮挡词在「AI 记账习惯」里，存进账本：一次加几个，太短的不收，能删', (tester) async {
    final app = await _app(tester);
    app.container.read(appRouterProvider).push(AppRoutes.settingsAi);
    await _App.settle(tester);
    await tester.scrollUntilVisible(_key('ai-private-word-field'), 200, scrollable: find.byType(Scrollable).last);
    await tester.enterText(_key('ai-private-word-field'), '示例花园、甲，示例公司');
    await tester.ensureVisible(_key('ai-private-word-add'));
    await tester.tap(_key('ai-private-word-add'));
    await _App.settle(tester);
    Future<List<String>?> words() => tester.runAsync(() async {
      final ledger = (await app.db.select(app.db.ledgers).get()).first;
      return AiPreferencesRepository(app.db).privateWords(ledger.id);
    });
    expect(await words(), ['示例花园', '示例公司']);
    expect(tester.widget<TextField>(_key('ai-private-word-field')).controller!.text, '甲');
    await tester.ensureVisible(_key('ai-private-word-示例花园'));
    await tester.tap(
      find.descendant(of: _key('ai-private-word-示例花园'), matching: find.byTooltip('删除')),
    );
    await _App.settle(tester);
    expect(await words(), ['示例公司']);
  });

  testWidgets('发给 AI 的内容：遮住的地方高亮，其他照原样', (tester) async {
    await _app(tester);
    showAiSentSheet(tester.element(find.byType(Scaffold).first), ['收货人 〔人名1〕\n实付 19.90', '第二次']);
    await tester.pumpAndSettle();
    expect(find.text('图 2'), findsOneWidget);
    final line = tester.widget<Text>(
      find.byWidgetPredicate((w) => w is Text && w.textSpan?.toPlainText() == '收货人 人名1\n实付 19.90'),
    );
    final spans = (line.textSpan! as TextSpan).children!.cast<TextSpan>();
    expect(spans.where((s) => s.style?.backgroundColor != null).map((s) => s.text), ['人名1']);
  });

  test('金额出处对到本机认出的那一行：图从 0 数，行从 1 数，对不上的跳过', () {
    const check = AmountCheck(sources: [(image: 1, line: 2), (image: 1, line: 9), (image: 5, line: 1)]);
    final shots = AmountShot.of(check, const [
      [OcrRow('别的图', Rect.zero)],
      [OcrRow('示例咖啡店', Rect.zero), OcrRow('实付款 ¥19.90', _box)],
    ]);
    expect(shots.single.text, '实付款 ¥19.90');
    expect(shots.single.image, 1);
    expect(AmountShot.fromJson(jsonDecode(jsonEncode(shots.single.toJson())))!.box, _box);
    expect(AmountShot.of(check, const []), isEmpty, reason: '没用本机认字');
  });

  testWidgets('裁原图：取满宽度，框对准那一行；超长图缩小后位置也对', (tester) async {
    await tester.runAsync(() async {
      final tmp = await Directory.systemTemp.createTemp('crop_');
      try {
        for (final height in [2000, 20000]) {
          final recorder = ui.PictureRecorder();
          Canvas(recorder)
            ..drawColor(const Color(0xffffffff), BlendMode.src)
            ..drawRect(_box, Paint()..color = const Color(0xffff0000));
          final src = await recorder.endRecording().toImage(1080, height);
          final png = await src.toByteData(format: ui.ImageByteFormat.png);
          final file = File('${tmp.path}/$height.png')..writeAsBytesSync(png!.buffer.asUint8List());
          final (:image, :mark) = await cropLine(file.path, _box);
          final pixels = (await image.toByteData())!;
          bool red(double x, double y) {
            final at = (y.round() * image.width + x.round()) * 4;
            return pixels.getUint8(at) > 200 && pixels.getUint8(at + 1) < 80;
          }

          expect(image.height, lessThan(300));
          expect(red(mark.center.dx, mark.top + 3), isTrue);
          expect(red(mark.center.dx, mark.bottom - 3), isTrue);
          expect(red(mark.center.dx, mark.top - 4), isFalse);
          expect(red(mark.center.dx, mark.bottom + 4), isFalse);
          if (height == 20000) expect(image.width, lessThan(1080));
        }
      } finally {
        tmp.deleteSync(recursive: true);
      }
    });
  });
}

File _json(_App app) => File(p.join(app.drafts.listSync().single.path, 'draft.json'));
