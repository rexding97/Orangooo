import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart';
import 'package:drift/native.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image_picker/image_picker.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:chengtuan_ledger/ai/ai_import_api.dart';
import 'package:chengtuan_ledger/ai/assistant_api.dart';
import 'package:chengtuan_ledger/ai/assistant_controller.dart';
import 'package:chengtuan_ledger/ai/ai_import_models.dart';
import 'package:chengtuan_ledger/ai/ai_providers.dart';
import 'package:chengtuan_ledger/ai/import/import_file_picker.dart';
import 'package:chengtuan_ledger/app.dart';
import 'package:chengtuan_ledger/core/router/app_router.dart';
import 'package:chengtuan_ledger/core/services/image_picker_service.dart';
import 'package:chengtuan_ledger/core/theme/theme_controller.dart';
import 'package:chengtuan_ledger/core/widgets/svg_asset_cache.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/media/media_store.dart';
import 'package:chengtuan_ledger/data/providers.dart';
import 'package:chengtuan_ledger/data/repositories/account_repository.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/repositories/refund_repository.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
import 'package:chengtuan_ledger/features/add_bill/add_bill_page.dart';
import 'package:chengtuan_ledger/sync/sync_providers.dart';
import 'package:chengtuan_ledger/sync/sync_service.dart';

import 'sync_test_helpers.dart';
import 'test_fonts.dart';

class _FakePicker implements ImagePickerService {
  _FakePicker(this.paths);

  final List<String> paths;
  int pickCalls = 0;
  int? lastLimit;

  @override
  Future<List<XFile>> pickMultiple({int? limit}) async {
    pickCalls++;
    lastLimit = limit;
    final n = limit == null ? paths.length : (paths.length < limit ? paths.length : limit);
    return [for (var i = 0; i < n; i++) XFile(paths[i])];
  }

  @override
  Future<XFile?> pickFromCamera() async => null;
}

class _FakeAiApi implements AiImportApi {
  _FakeAiApi({this.response, this.error, this.gate});

  AiRecognizeResponse? response;
  Object? error;
  Completer<void>? gate;
  bool closed = false;
  int calls = 0;
  Map<String, dynamic>? lastContext;
  List<AiUploadImage>? lastImages;

  @override
  Future<AiRecognizeResponse> recognize({
    required Map<String, dynamic> context,
    required List<AiUploadImage> images,
    void Function(int uploadedImages, int totalImages)? onProgress,
    bool Function()? isCancelled,
  }) async {
    calls++;
    lastContext = context;
    lastImages = images;
    for (var i = 1; i <= images.length; i++) {
      onProgress?.call(i, images.length);
    }
    if (gate != null) await gate!.future;
    if (closed || isCancelled?.call() == true) {
      throw const AiImportException('已取消', code: 'cancelled');
    }
    if (error != null) throw error!;
    return response!;
  }

  @override
  void close() {
    closed = true;
  }
}

class _FakeAiFactory implements AiImportApiFactory {
  _FakeAiFactory(this.api);

  final _FakeAiApi api;
  int createCalls = 0;
  String? lastBaseUrl;
  String? lastToken;

  @override
  AiImportApi create({required String baseUrl, required String token}) {
    createCalls++;
    lastBaseUrl = baseUrl;
    lastToken = token;
    api.closed = false;
    return api;
  }
}

class _FakeAssistantApi implements AssistantApi {
  final List<Map<String, dynamic>> bodies = [];
  Future<AssistantReply> Function(Map<String, dynamic> body)? handler;

  @override
  Future<AssistantReply> chat(Map<String, dynamic> body) async {
    bodies.add(jsonDecode(jsonEncode(body)) as Map<String, dynamic>);
    return handler!(body);
  }

  @override
  void close() {}
}

/// 和线上一样走 `/v1/ai/agent` 的假实现。
class _FakeAgentApi implements AssistantApi, AgentAssistantApi {
  _FakeAgentApi(this.turn);
  final Map<String, dynamic> turn;
  final List<Map<String, dynamic>> bodies = [];

  @override
  Future<AgentTurn> agent(Map<String, dynamic> body) async {
    bodies.add(jsonDecode(jsonEncode(body)) as Map<String, dynamic>);
    return AgentTurn.fromJson(turn);
  }

  @override
  Future<AssistantReply> chat(Map<String, dynamic> body) => throw UnimplementedError();

  @override
  void close() {}
}

/// 按剧本一步步回答的助手。
class _ScriptedAgentApi implements AssistantApi, AgentAssistantApi {
  _ScriptedAgentApi(this.turns);
  final List<Map<String, dynamic>> turns;
  final List<Map<String, dynamic>> bodies = [];
  Completer<void>? gate;
  Object? error;

  @override
  Future<AgentTurn> agent(Map<String, dynamic> body) async {
    bodies.add(jsonDecode(jsonEncode(body)) as Map<String, dynamic>);
    if (gate != null) await gate!.future;
    if (error != null) throw error!;
    return AgentTurn.fromJson(turns.removeAt(0));
  }

  @override
  Future<AssistantReply> chat(Map<String, dynamic> body) => throw UnimplementedError();

  @override
  void close() {}
}

class _FakeAssistantFactory implements AssistantApiFactory {
  _FakeAssistantFactory(this.api);
  AssistantApi api;

  @override
  AssistantApi create({required String baseUrl, required String token}) => api;
}

class _FakeFilePicker extends ImportFilePicker {
  ({String name, String path})? next;

  @override
  Future<({String name, String path})?> pick() async => next;
}

final _filePicker = _FakeFilePicker();
late _FakeAssistantApi _assistant;
late _FakeAssistantFactory _assistantFactory;

class _Harness {
  _Harness({
    required this.container,
    required this.db,
    required this.store,
    required this.tmpDir,
    required this.imagePaths,
    required this.imageShas,
    required this.picker,
    required this.api,
    required this.factory,
    required this.backend,
  });

  final ProviderContainer container;
  final AppDatabase db;
  final MediaStore store;
  final Directory tmpDir;
  final List<String> imagePaths;
  final List<String> imageShas;
  final _FakePicker picker;
  final _FakeAiApi api;
  final _FakeAiFactory factory;
  final FakeSyncBackend backend;
}

Future<void> _settle(WidgetTester tester, [int rounds = 3]) async {
  for (var i = 0; i < rounds; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
    await tester.pump();
  }
  await tester.pumpAndSettle();
}

Future<void> _advance(WidgetTester tester, [int totalMs = 600]) async {
  for (var t = 0; t < totalMs; t += 50) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
    await tester.pump(const Duration(milliseconds: 50));
  }
}

Future<void> _pumpUntil(
  WidgetTester tester,
  bool Function() condition, {
  Duration timeout = const Duration(seconds: 12),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('等待 UI 状态超时');
    }
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pump(const Duration(milliseconds: 16));
  }
  await tester.pump();
  await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
  await tester.pump();
}

Future<_Harness> _pumpAiApp(
  WidgetTester tester, {
  List<int> demoImages = const [1, 2, 3, 4, 5, 6],
  Future<void> Function(AppDatabase db, List<String> paths)? prepare,
  bool login = true,
  AiRecognizeResponse? response,
  Object? error,
  Completer<void>? gate,
}) async {
  tester.view.physicalSize = const Size(780, 1688);
  tester.view.devicePixelRatio = 2.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);

  late SharedPreferences prefs;
  late Directory tmpDir;
  late MediaStore store;
  late AppDatabase db;
  late List<String> paths;
  late List<String> shas;
  final backend = FakeSyncBackend();
  await tester.runAsync(() async {
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
    tmpDir = await Directory.systemTemp.createTemp('chengtuan_ai_ui_');
    store = MediaStore(Directory('${tmpDir.path}/support'));
    await store.ensureDirectories();
    db = AppDatabase(NativeDatabase.memory(), deviceId: 'ai-ui-device');
    await seedIfNeeded(db, now: DateTime(2026, 12, 1));
    final imgDir = Directory('${tmpDir.path}/picked')..createSync(recursive: true);
    paths = <String>[];
    shas = <String>[];
    for (var i = 0; i < demoImages.length; i++) {
      final src = File('assets/demo/demo_${demoImages[i]}.png');
      final bytes = src.readAsBytesSync();
      final dst = File('${imgDir.path}/img_$i.png')..writeAsBytesSync(bytes);
      paths.add(dst.path);
      shas.add(sha256.convert(bytes).toString());
    }
    if (prepare != null) await prepare(db, paths);
  });

  final picker = _FakePicker(paths);
  final api = _FakeAiApi(response: response, error: error, gate: gate);
  final factory = _FakeAiFactory(api);
  final container = ProviderContainer(
    overrides: [
      sharedPreferencesProvider.overrideWithValue(prefs),
      appDatabaseProvider.overrideWithValue(db),
      mediaStoreProvider.overrideWithValue(store),
      imagePickerServiceProvider.overrideWithValue(picker),
      aiImportApiFactoryProvider.overrideWithValue(factory),
      assistantApiFactoryProvider.overrideWithValue(_assistantFactory),
      importFilePickerProvider.overrideWithValue(_filePicker),
      syncApiFactoryProvider.overrideWithValue(FakeSyncApiFactory(backend)),
    ],
  );
  addTearDown(() async {
    container.dispose();
    await db.close();
    if (tmpDir.existsSync()) {
      try {
        tmpDir.deleteSync(recursive: true);
      } catch (_) {}
    }
  });
  await tester.pumpWidget(
    UncontrolledProviderScope(container: container, child: const ChengtuanApp()),
  );
  await tester.pump(const Duration(milliseconds: 50));
  await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 150)));
  await tester.pump(const Duration(milliseconds: 50));
  await tester.pumpAndSettle(const Duration(milliseconds: 100));

  if (login) {
    final router = container.read(appRouterProvider);
    final sync = container.read(syncServiceProvider);
    unawaited(sync.login(serverUrl: 'https://ledger.test', username: 'demo', password: 'demo-pass'));
    await _pumpUntil(tester, () => sync.loggedIn && !sync.syncing && sync.state == SyncState.idle);
    router.go(AppRoutes.home);
    await tester.pumpAndSettle();
    await _settle(tester);
  }

  return _Harness(
    container: container,
    db: db,
    store: store,
    tmpDir: tmpDir,
    imagePaths: paths,
    imageShas: shas,
    picker: picker,
    api: api,
    factory: factory,
    backend: backend,
  );
}

Future<int> _addBill(
  AppDatabase db, {
  required String merchant,
  String note = '',
  required int cents,
  required String categoryName,
  required String accountName,
  DateTime? occurredAt,
  List<int> tagIds = const [],
  int? memberId,
  String title = '',
  BillType type = BillType.expense,
}) async {
  final ledger = (await db.select(db.ledgers).get()).first;
  final cat = (await db.select(db.categories).get()).firstWhere(
        (c) =>
            c.name == categoryName &&
            c.kind == (type == BillType.income ? CategoryKind.income : CategoryKind.expense),
      );
  final account = (await AccountRepository(db).getAccounts())
      .firstWhere((a) => a.name == accountName);
  final now = occurredAt ?? DateTime(2026, 12, 15, 12);
  return BillRepository(db).createBill(
    ledgerId: ledger.id,
    type: type,
    amountCents: cents,
    categoryId: cat.id,
    accountId: account.id,
    account: account.name,
    occurredAt: now,
    note: note,
    merchant: merchant,
    title: title,
    tagIds: tagIds,
    memberId: memberId,
  );
}


Future<void> _openAssistant(WidgetTester tester) async {
  await tester.tap(find.byKey(const ValueKey('nav-assistant')));
  await tester.pumpAndSettle();
}

Future<void> _waitIdle(WidgetTester tester, _Harness h) async {
  await _pumpUntil(tester, () => !assistantBusy(h.container.read(assistantProvider)));
  await _advance(tester, 300);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    await loadTestFonts();
    await SvgAssetCache.preload();
  });

  setUp(() {
    _assistant = _FakeAssistantApi();
    _assistantFactory = _FakeAssistantFactory(_assistant);
  });

  testWidgets('AI 助手说话记账：生成草稿 → 保存成账单，请求带分类上下文和对话', (tester) async {
    _assistant.handler = (body) async => AssistantReply.fromJson({
      'intent': 'record',
      'reply': '帮你记好啦，确认一下～',
      'drafts': [
        {
          'type': 'expense',
          'amount_cents': 2500,
          'occurred_at': null,
          'title': '牛肉面',
          'note': '加了个蛋',
          'category': '餐饮/奶茶',
          'tags': [],
          'account': '微信支付',
          'member': '小团',
        },
      ],
    });
    final h = await _pumpAiApp(tester, demoImages: const [1], response: const AiRecognizeResponse(images: [], drafts: [], unassignedImageIndexes: []));
    await _openAssistant(tester);
    expect(find.text('你好，我是橙团记账的 AI 助手'), findsOneWidget);

    await tester.enterText(find.byKey(const ValueKey('assistant-input')), '中午吃面 25 微信 老婆付的');
    await tester.pump(); // 有文字后发送按钮才可点
    await tester.tap(find.byKey(const ValueKey('assistant-send')));
    await _waitIdle(tester, h);

    final body = _assistant.bodies.single;
    expect(body['stage'], 'plan');
    expect((body['messages'] as List).last, {'role': 'user', 'content': '中午吃面 25 微信 老婆付的'});
    expect((body['context'] as Map)['expense_categories'], isNotEmpty);
    expect(find.text('帮你记好啦，确认一下～'), findsOneWidget);
    final msgs = h.container.read(assistantProvider);
    final reply = msgs.last;
    expect(find.byKey(ValueKey('assistant-draft-${reply.id}-0')), findsOneWidget);
    expect(find.textContaining('餐饮/奶茶 · 微信支付 · 小团'), findsOneWidget);

    await tester.tap(find.byKey(ValueKey('assistant-save-${reply.id}-0')));
    await _pumpUntil(tester, () => find.byKey(ValueKey('assistant-view-${reply.id}-0')).evaluate().isNotEmpty);
    final bills = await tester.runAsync(() => h.db.select(h.db.bills).get());
    final saved = bills!.singleWhere((b) => b.title == '牛肉面');
    expect(saved.amount, 2500);
    expect(saved.note, '加了个蛋');
    final member = await tester.runAsync(
      () => (h.db.select(h.db.members)..where((m) => m.id.equals(saved.memberId!))).getSingle(),
    );
    expect(member!.name, '小团');
  });

  testWidgets('AI 助手（线上 agent 接口）说一句话记两笔：出草稿，保存后入账，不会自动记住', (tester) async {
    final h = await _pumpAiApp(tester, demoImages: const [1], response: const AiRecognizeResponse(images: [], drafts: [], unassignedImageIndexes: []));
    final agent = _FakeAgentApi({
      'reply': '记成两笔，确认一下',
      'actions': [
        {
          'id': 'a1',
          'name': 'bill.create',
          'arguments': {'type': 'expense', 'amount_cents': 3250, 'title': '打车回家', 'category': '交通', 'account': '微信支付'},
        },
        {
          'id': 'a2',
          'name': 'bill.create',
          'arguments': {'type': 'expense', 'amount_cents': 1900, 'title': '多肉葡萄', 'merchant': '喜茶', 'category': '餐饮/奶茶'},
        },
      ],
    });
    _assistantFactory.api = agent;
    await _openAssistant(tester);
    await tester.enterText(find.byKey(const ValueKey('assistant-input')), '打车 32.5，喜茶 19');
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('assistant-send')));
    await _waitIdle(tester, h);
    final reply = h.container.read(assistantProvider).last;
    expect(reply.drafts, hasLength(2));
    expect(find.text('记成两笔，确认一下'), findsOneWidget);

    await tester.ensureVisible(find.byKey(ValueKey('assistant-save-${reply.id}-0')));
    await tester.tap(find.byKey(ValueKey('assistant-save-${reply.id}-0')));
    await _pumpUntil(tester, () => find.byKey(ValueKey('assistant-view-${reply.id}-0')).evaluate().isNotEmpty);
    final bill = (await tester.runAsync(() => h.db.select(h.db.bills).get()))!.singleWhere((b) => b.title == '打车回家');
    expect(bill.amount, 3250);
    expect(await tester.runAsync(() => h.db.select(h.db.aiMemories).get()), isEmpty);
    expect((await tester.runAsync(() => h.db.select(h.db.aiBillDrafts).get()))!.single.billUuid, bill.uuid);
  });

  testWidgets('AI 助手「改一改再存」：先打开预填好的记一笔，退出不写库，保存后草稿标记已保存', (tester) async {
    _assistant.handler = (body) async => AssistantReply.fromJson({
      'intent': 'record',
      'reply': '确认一下～',
      'drafts': [
        {
          'type': 'expense',
          'amount_cents': 3800,
          'occurred_at': null,
          'title': '烤鱼',
          'note': '',
          'merchant': '探鱼',
          'category': '餐饮/奶茶',
          'tags': [],
          'account': '微信支付',
          'member': '小团',
        },
      ],
    });
    final h = await _pumpAiApp(tester, demoImages: const [1], response: const AiRecognizeResponse(images: [], drafts: [], unassignedImageIndexes: []));
    await _openAssistant(tester);
    await tester.enterText(find.byKey(const ValueKey('assistant-input')), '晚上烤鱼 38');
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('assistant-send')));
    await _waitIdle(tester, h);
    final reply = h.container.read(assistantProvider).last;
    final before = (await tester.runAsync(() => h.db.select(h.db.bills).get()))!.length;

    // 第一次：打开后直接返回，不写库，草稿仍可保存。
    await tester.tap(find.byKey(ValueKey('assistant-save-edit-${reply.id}-0')));
    await _settle(tester);
    expect(find.byType(AddBillPage), findsOneWidget);
    expect(tester.widget<TextField>(find.byKey(const ValueKey('add-bill-title-field'))).controller!.text, '烤鱼');
    expect(find.textContaining('38'), findsWidgets);
    await tester.tap(find.byTooltip('关闭'));
    await _settle(tester);
    if (find.byKey(const ValueKey('add-bill-discard')).evaluate().isNotEmpty) {
      await tester.tap(find.byKey(const ValueKey('add-bill-discard')));
      await _settle(tester);
    }
    expect(find.byType(AddBillPage), findsNothing);
    expect((await tester.runAsync(() => h.db.select(h.db.bills).get()))!.length, before);
    expect(find.byKey(ValueKey('assistant-save-${reply.id}-0')), findsOneWidget);

    // 第二次：改标题后保存，草稿变成「已保存」。
    await tester.tap(find.byKey(ValueKey('assistant-save-edit-${reply.id}-0')));
    await _settle(tester);
    await tester.enterText(find.byKey(const ValueKey('add-bill-title-field')), '烤鱼（微辣）');
    await tester.tap(find.byKey(const ValueKey('add-bill-confirm')));
    await _pumpUntil(tester, () => find.byType(AddBillPage).evaluate().isEmpty);
    await _settle(tester);
    final bills = (await tester.runAsync(() => h.db.select(h.db.bills).get()))!;
    expect(bills.length, before + 1);
    final saved = bills.singleWhere((b) => b.title == '烤鱼（微辣）');
    expect(saved.amount, 3800);
    expect(saved.merchant, '探鱼');
    expect(find.byKey(ValueKey('assistant-view-${reply.id}-0')), findsOneWidget);
    expect(h.container.read(assistantProvider).last.drafts.first.savedBillId, saved.id);
  });

  testWidgets('AI 助手问账本：本地按条件查账、净额汇总发给模型，显示回答并能查看账单', (tester) async {
    final now = DateTime.now();
    final day = DateTime(now.year, now.month, 1, 12);
    late int teaBill;
    _assistant.handler = (body) async {
      if (body['stage'] == 'plan') {
        String d(DateTime x) => '${x.year}-${x.month.toString().padLeft(2, '0')}-${x.day.toString().padLeft(2, '0')}';
        return AssistantReply.fromJson({
          'intent': 'query',
          'reply': '',
          'query': {
            'ranges': [
              {'label': '本月', 'start': d(DateTime(now.year, now.month, 1)), 'end': d(now)},
            ],
            'type': 'expense',
            'categories': ['餐饮/奶茶'],
            'tags': [],
            'members': [],
            'accounts': [],
            'keyword': '',
          },
        });
      }
      return AssistantReply.fromJson({'intent': 'answer', 'reply': '这个月奶茶一共花了 33.00 元，喝了 2 杯。'});
    };
    final h = await _pumpAiApp(
      tester,
      demoImages: const [1],
      response: const AiRecognizeResponse(images: [], drafts: [], unassignedImageIndexes: []),
      prepare: (db, paths) async {
        teaBill = await _addBill(db, merchant: '喜茶', title: '多肉葡萄', note: '少冰 电话 13812341234', cents: 2500, categoryName: '奶茶', accountName: '微信支付', occurredAt: day);
        await RefundRepository(db).addRefund(billId: teaBill, amountCents: 500, occurredAt: day);
        await _addBill(db, merchant: '一点点', title: '波霸奶茶', cents: 1300, categoryName: '奶茶', accountName: '微信支付', occurredAt: day.add(const Duration(hours: 1)));
        await _addBill(db, merchant: '公司', title: '工资', cents: 900000, categoryName: '工资', accountName: '微信支付', occurredAt: day, type: BillType.income);
      },
    );
    await _openAssistant(tester);
    await tester.tap(find.byKey(const ValueKey('assistant-example-这个月花了多少？')));
    await _waitIdle(tester, h);

    expect(_assistant.bodies.length, 2);
    final answer = _assistant.bodies[1];
    expect(answer['stage'], 'answer');
    final data = answer['data'] as Map<String, dynamic>;
    expect(data['filters'], '支出 · 分类 餐饮/奶茶');
    final range = (data['ranges'] as List).single as Map<String, dynamic>;
    final summary = range['summary'] as Map<String, dynamic>;
    expect(summary['count'], 2);
    expect(summary['expense'], '33.00', reason: '25 - 5 退款 + 13 = 33（净额）');
    expect(summary['refunded'], '5.00');
    final bills = (range['bills'] as List).cast<Map<String, dynamic>>();
    expect(bills.map((b) => b['title']).toSet(), {'多肉葡萄', '波霸奶茶'});
    expect(bills.firstWhere((b) => b['title'] == '多肉葡萄')['net'], '20.00');
    expect(find.text('这个月奶茶一共花了 33.00 元，喝了 2 杯。'), findsOneWidget);

    final reply = h.container.read(assistantProvider).last;
    await tester.tap(find.byKey(ValueKey('assistant-query-${reply.id}-0')));
    await tester.pumpAndSettle();
    expect(find.text('多肉葡萄'), findsOneWidget);
    expect(find.text('波霸奶茶'), findsOneWidget);
    expect(find.text('工资'), findsNothing);
  });

  testWidgets('AI 助手：说了还有下一步的，确认后自动接着做；取消或失败就停下', (tester) async {
    final h = await _pumpAiApp(
      tester,
      demoImages: const [1],
      response: const AiRecognizeResponse(images: [], drafts: [], unassignedImageIndexes: []),
    );
    Map<String, dynamic> add(String id, String name) => {
      'reply': '先建分类「$name」。',
      'more': true,
      'actions': [
        {
          'id': id,
          'name': 'config.update',
          'arguments': {
            'changes': [
              {'do': 'category.add', 'kind': 'expense', 'name': name, 'parent': '餐饮'},
            ],
          },
        },
      ],
    };
    final api = _ScriptedAgentApi([
      add('c1', '夜宵'),
      {'reply': '分类建好了，都弄完了。', 'final': true},
      add('c2', '早茶'),
    ]);
    _assistantFactory.api = api;
    await _openAssistant(tester);
    Future<void> say(String text) async {
      await tester.enterText(find.byKey(const ValueKey('assistant-input')), text);
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('assistant-send')));
      await _waitIdle(tester, h);
    }

    await say('建一个夜宵分类，再把昨晚那笔改过去');
    var reply = h.container.read(assistantProvider).last;
    expect(reply.more, isTrue);
    expect(reply.text, contains('确认后我会接着做下一步'));
    expect(api.bodies, hasLength(1), reason: '没确认之前不会自己往下走');

    final first = 'assistant-action-${reply.id}-c1';
    await tester.ensureVisible(find.byKey(ValueKey('$first-confirm')));
    await tester.tap(find.byKey(ValueKey('$first-confirm')));
    await _waitIdle(tester, h);
    final names = (await tester.runAsync(() => h.db.select(h.db.categories).get()))!.map((c) => c.name);
    expect(names, contains('夜宵'));
    expect(api.bodies, hasLength(2), reason: '确认后自动问了下一步');
    final history = (api.bodies.last['messages'] as List).cast<Map<String, dynamic>>();
    expect(history.last, {'role': 'user', 'content': '已确认，继续'});
    expect(history[history.length - 2]['content'], contains('（已完成）'));
    final all = h.container.read(assistantProvider);
    expect(all[all.length - 2].text, '已确认，继续');
    expect(all.last.text, '分类建好了，都弄完了。');
    expect(all.last.more, isFalse);

    // 用户取消了：不接着做，等用户自己说。
    await say('再建一个早茶');
    reply = h.container.read(assistantProvider).last;
    expect(reply.more, isTrue);
    final second = 'assistant-action-${reply.id}-c2';
    await tester.ensureVisible(find.byKey(ValueKey('$second-cancel')));
    await tester.tap(find.byKey(ValueKey('$second-cancel')));
    await _waitIdle(tester, h);
    expect(api.bodies, hasLength(3));
    expect(h.container.read(assistantProvider).last.id, reply.id);
  });

  testWidgets('AI 助手：草稿带优惠、已退款、待报销和每月重复，保存后都记上；「改一改再存」也带过去', (tester) async {
    final h = await _pumpAiApp(
      tester,
      demoImages: const [1],
      response: const AiRecognizeResponse(images: [], drafts: [], unassignedImageIndexes: []),
    );
    Map<String, dynamic> draft(String title) => {
      'id': 'act_1',
      'name': 'bill.create',
      'arguments': {
        'type': 'expense',
        'amount_cents': 9000,
        'original_amount_cents': 10000,
        'discount_cents': 1000,
        'refunded_cents': 2000,
        'reimburse_status': 'pending',
        'recurring': {'frequency': 'monthly', 'every_n': 1, 'end_date': '2027-12-31'},
        'occurred_at': '2026-12-05T10:00:00+08:00',
        'title': title,
        'category': '餐饮/正餐',
        'account': '微信支付',
      },
    };
    _assistantFactory.api = _ScriptedAgentApi([
      {'reply': '记好草稿了', 'actions': [draft('网费')]},
      {'reply': '再来一条', 'actions': [draft('话费')]},
    ]);
    await _openAssistant(tester);
    Future<int> say(String text) async {
      await tester.enterText(find.byKey(const ValueKey('assistant-input')), text);
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('assistant-send')));
      await _waitIdle(tester, h);
      return h.container.read(assistantProvider).last.id;
    }

    final id = await say('网费原价 100 优惠 10，退了 20，要报销，每个月都记，到明年底');
    expect(find.textContaining('优惠 ¥10.00 · 已退 ¥20.00 · 待报销 · 每月自动记，到 2027-12-31'), findsOneWidget);
    await tester.ensureVisible(find.byKey(ValueKey('assistant-save-$id-0')));
    await tester.tap(find.byKey(ValueKey('assistant-save-$id-0')));
    await _advance(tester, 600);
    final bill = (await tester.runAsync(() => h.db.select(h.db.bills).get()))!.singleWhere((b) => b.title == '网费');
    final rule = (await tester.runAsync(() => h.db.select(h.db.recurringRules).get()))!.single;
    final refund = (await tester.runAsync(() => h.db.select(h.db.refunds).get()))!.single;
    expect((bill.amount, bill.originalAmount, bill.discountAmount), (9000, 10000, 1000));
    expect(bill.reimburseStatus, ReimburseStatus.pending);
    expect((bill.recurringRuleId, bill.recurringOccurrence), (rule.id, '2026-12-05'));
    expect((rule.amount, rule.frequency, rule.endDate), (9000, RecurringFrequency.monthly, DateTime(2027, 12, 31)));
    expect((refund.billId, refund.amount), (bill.id, 2000));

    // 另一条在「记一笔」页面里改了再存。
    await tester.pump(const Duration(seconds: 8)); // 等「已记好一笔」的提示收起
    await tester.pumpAndSettle();
    final other = await say('话费也一样');
    await tester.ensureVisible(find.byKey(ValueKey('assistant-save-edit-$other-0')));
    await tester.tap(find.byKey(ValueKey('assistant-save-edit-$other-0')));
    await tester.pumpAndSettle();
    final page = tester.widget<AddBillPage>(find.byType(AddBillPage));
    expect(page.prefill!.discountAmountCents, 1000);
    expect(page.prefill!.refundedCents, 2000);
    expect(page.prefill!.reimburse, ReimburseStatus.pending);
    expect(page.prefill!.recurring!.frequency, RecurringFrequency.monthly);
    await tester.tap(find.text('记下这笔'));
    await _advance(tester, 800);
    final saved = (await tester.runAsync(() => h.db.select(h.db.bills).get()))!.singleWhere((b) => b.title == '话费');
    expect((saved.discountAmount, saved.reimburseStatus), (1000, ReimburseStatus.pending));
    expect(saved.recurringRuleId, isNotNull);
    expect(await tester.runAsync(() => h.db.select(h.db.recurringRules).get()), hasLength(2));
    expect(await tester.runAsync(() => h.db.select(h.db.refunds).get()), hasLength(2));
  });

  testWidgets('AI 助手：不用确认的直接做好、能撤销，做完自动接下一步；写错了自己重来；打开页面会跳过去', (tester) async {
    final h = await _pumpAiApp(
      tester,
      demoImages: const [1],
      response: const AiRecognizeResponse(images: [], drafts: [], unassignedImageIndexes: []),
    );
    Map<String, dynamic> act(String reply, String name, Map<String, dynamic> args, {bool more = false}) => {
      'reply': reply,
      'more': more,
      'actions': [
        {'id': 'act_1', 'name': name, 'arguments': args},
      ],
    };
    Map<String, dynamic> theme(String name) => {
      'changes': [
        {'key': 'theme', 'value': name},
      ],
    };
    final api = _ScriptedAgentApi([
      act('换成抹茶牛奶。', 'settings.update', theme('抹茶牛奶'), more: true),
      act('主题换好了，统计也打开了。', 'page.open', {'page': '统计', 'month': '2026-11'}),
      act('主题改好了。', 'settings.update', theme('不存在')),
      act('改用自己的 AI。', 'settings.update', {
        'changes': [
          {'key': 'ai_channel', 'value': '自己的 AI'},
        ],
      }),
    ]);
    _assistantFactory.api = api;
    await _openAssistant(tester);
    Future<AssistantMessage> say(String text) async {
      await tester.enterText(find.byKey(const ValueKey('assistant-input')), text);
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('assistant-send')));
      await _waitIdle(tester, h);
      await tester.pumpAndSettle();
      return h.container.read(assistantProvider).last;
    }

    final before = h.container.read(themeControllerProvider).themeId;
    final done = await say('换成抹茶主题，再打开上个月的统计');
    expect(h.container.read(themeControllerProvider).themeId, 'matcha-milk', reason: '没有点确认');
    expect(api.bodies, hasLength(2), reason: '直接做完后自己接着问下一步');
    expect(jsonEncode(api.bodies.last), contains('已改好'), reason: '把做好的结果告诉 AI');
    expect([for (final a in done.actions) a.action.id], ['act_1', 'act_1_2'], reason: '同一条回复里编号不能重复');
    expect(done.text, '主题换好了，统计也打开了。');
    expect(find.textContaining('11月支出'), findsOneWidget, reason: '已经在统计页');

    // 按系统返回键还是刚才的对话，卡片上能撤销。
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('assistant-input')), findsOneWidget);
    final undo = find.byKey(ValueKey('assistant-action-${done.id}-act_1-undo'));
    await tester.ensureVisible(undo);
    await tester.tap(undo);
    await _advance(tester, 400);
    expect(h.container.read(themeControllerProvider).themeId, before);
    final logs = (await tester.runAsync(() => h.db.select(h.db.aiActionLogs).get()))!;
    expect([for (final l in logs) l.name], ['settings.update'], reason: '打开页面不算修改');

    // 写错了会把原因告诉 AI 重来，之前说的「改好了」不给用户看；
    // 会把文字发到别处的设置，照旧要点确认。
    final asked = await say('换个主题，再改用我自己的 AI');
    expect(jsonEncode(api.bodies.last), contains('只能选'));
    expect(asked.text, isNot(contains('改好了')));
    expect(asked.actions.single.status.name, 'pending');
    expect(asked.text, contains('请确认下面的操作'));
  });

  testWidgets('AI 助手画图标：几个样子摆出来，点一个再换上，能撤销；都不要就不变', (tester) async {
    final h = await _pumpAiApp(
      tester,
      demoImages: const [1],
      response: const AiRecognizeResponse(images: [], drafts: [], unassignedImageIndexes: []),
    );
    final turn = {
      'reply': '画了三个，挑一个吧。',
      'actions': [
        {
          'id': 'act_1',
          'name': 'app.run',
          'arguments': {
            'do': 'icon.draw',
            'icons': [
              {
                'category': '餐饮/奶茶',
                'ideas': [
                  {'name': '听诊器', 'draw': "<path d='M22 14v14a10 10 0 0 0 20 0V14' fill='none'/><circle cx='48' cy='36' r='6' fill='white'/>"},
                  {'name': '猫爪', 'draw': "<ellipse cx='32' cy='40' rx='14' ry='11' fill='white'/><circle cx='18' cy='26' r='5' fill='white'/>"},
                  {'name': '药箱', 'draw': "<rect x='14' y='24' width='36' height='26' rx='6' fill='white'/>"},
                ],
              },
            ],
          },
        },
      ],
    };
    _assistantFactory.api = _ScriptedAgentApi([turn, turn]);
    await _openAssistant(tester);
    Future<AssistantMessage> say(String text) async {
      await tester.enterText(find.byKey(const ValueKey('assistant-input')), text);
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('assistant-send')));
      await _waitIdle(tester, h);
      await tester.pumpAndSettle();
      return h.container.read(assistantProvider).last;
    }

    Future<Category> cat() async => (await tester.runAsync(
      () => (h.db.select(h.db.categories)..where((c) => c.name.equals('奶茶'))).getSingle(),
    ))!;
    Future<void> tap(String key) async {
      await tester.ensureVisible(find.byKey(ValueKey(key)));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(ValueKey(key)));
      await _advance(tester, 800);
      // 机器忙的时候 800 毫秒不一定做得完，还在转圈就不能 pumpAndSettle。
      await _pumpUntil(tester, () => find.byType(CircularProgressIndicator).evaluate().isEmpty);
      await tester.pumpAndSettle();
    }

    final before = await cat();
    final m = await say('给奶茶画个图标');
    for (final name in ['听诊器', '猫爪', '药箱']) {
      expect(find.text(name), findsOneWidget);
    }
    await tap('assistant-icon-act_1-0-1');
    expect((await cat()).iconRef, before.iconRef, reason: '只是挑，还没换');
    await tap('assistant-action-${m.id}-act_1-confirm');
    expect((await cat()).iconType, 'custom');
    expect(find.textContaining('餐饮/奶茶 → 猫爪'), findsOneWidget);
    await tap('assistant-action-${m.id}-act_1-undo');
    expect((await cat()).iconRef, before.iconRef);

    final again = await say('再画一次');
    await tap('assistant-action-${again.id}-act_1-cancel');
    expect((await cat()).iconRef, before.iconRef);
  });

  testWidgets('AI 助手：查到的账单能点开、能接着说「这些」批量改、去掉几笔、撤销；重启后对话还在', (tester) async {
    final bills = <int>[];
    final h = await _pumpAiApp(
      tester,
      demoImages: const [1],
      response: const AiRecognizeResponse(images: [], drafts: [], unassignedImageIndexes: []),
      prepare: (db, paths) async {
        for (var i = 0; i < 25; i++) {
          bills.add(await _addBill(db, merchant: '示例咖啡', title: '拿铁$i', cents: 1000, categoryName: '正餐', accountName: '微信支付', occurredAt: DateTime(2026, 12, 1, 8, i)));
        }
      },
    );
    final api = _ScriptedAgentApi([
      {
        'reply': '我先查一下',
        'actions': [
          {'id': 'a', 'name': 'bill.query', 'summary': '查咖啡', 'arguments': {'keywords': ['示例咖啡']}},
        ],
      },
      {
        'reply': '一共 [[25 笔|s1]]，花了 [[¥250.00|s1]]。',
        'final': true,
        'suggestions': ['把这些改成奶茶'],
      },
      {
        'reply': '把这 25 笔都改成奶茶，确认后生效。',
        'actions': [
          {'id': 'act_1', 'name': 'bill.batch_update', 'arguments': {'set': 's1', 'patch': {'category': '餐饮/奶茶'}}},
        ],
      },
    ]);
    _assistantFactory.api = api;
    await _openAssistant(tester);
    await tester.enterText(find.byKey(const ValueKey('assistant-input')), '咖啡花了多少');
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('assistant-send')));
    await _waitIdle(tester, h);
    expect(find.text('一共 25 笔，花了 ¥250.00。', findRichText: true), findsWidgets);
    var reply = h.container.read(assistantProvider).last;
    expect(reply.links, hasLength(2));

    // 点回答里的字，看到那一组账单；清掉关键词就按新条件筛。
    final spans = <TapGestureRecognizer>[];
    tester
        .widget<SelectableText>(
          find.descendant(of: find.byKey(ValueKey('assistant-reply-${reply.id}')), matching: find.byType(SelectableText)),
        )
        .textSpan!
        .visitChildren((s) {
          if (s is TextSpan && s.recognizer is TapGestureRecognizer) spans.add(s.recognizer! as TapGestureRecognizer);
          return true;
        });
    spans.first.onTap!();
    await _settle(tester);
    expect(find.text('25 笔账单'), findsOneWidget);
    expect(find.text('支出 ¥250.00'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('bill-set-filter-keyword')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('bill-set-keyword-field')), '拿铁3 拿铁4');
    await tester.tap(find.byKey(const ValueKey('bill-set-keyword-ok')));
    await _settle(tester);
    expect(find.text('2 笔账单'), findsOneWidget);
    await tester.tap(find.byTooltip('返回'));
    await tester.pumpAndSettle();

    // 点建议接着说「这些」。
    await tester.tap(find.byKey(const ValueKey('assistant-suggest-把这些改成奶茶')));
    await _waitIdle(tester, h);
    final history = (api.bodies.last['messages'] as List).cast<Map<String, dynamic>>();
    expect(history[1]['content'], contains('查到的账单 s1：全部时间 · 支出 · 关键词「示例咖啡」，25 笔'));
    expect(history[1]['content'], contains('[[25 笔|s1]]'));
    reply = h.container.read(assistantProvider).last;
    expect(reply.actions.single.preview.billIds, hasLength(25));

    // 去掉一笔再确认。
    final card = 'assistant-action-${reply.id}-act_1';
    await tester.ensureVisible(find.byKey(ValueKey('$card-pick')));
    await tester.tap(find.byKey(ValueKey('$card-pick')));
    await _settle(tester);
    await tester.tap(find.byKey(ValueKey('bill-pick-${bills.last}')));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('bill-pick-done')));
    await _settle(tester);
    expect(find.text('批量修改 24 笔账单'), findsOneWidget);
    expect(find.text('已去掉 1 笔，再挑一下'), findsOneWidget);

    // 还没确认就重启：对话和待确认的卡片都在。
    h.container.invalidate(assistantProvider);
    await _settle(tester);
    reply = h.container.read(assistantProvider).last;
    expect(reply.actions.single.status, AgentCardStatus.pending);
    expect(reply.actions.single.candidates, hasLength(25));
    await tester.ensureVisible(find.byKey(ValueKey('$card-confirm')));
    await tester.tap(find.byKey(ValueKey('$card-confirm')));
    await _settle(tester);
    Future<int> teaCount() async {
      final rows = (await tester.runAsync(() => h.db.select(h.db.bills).get()))!;
      final tea = (await tester.runAsync(() => h.db.select(h.db.categories).get()))!
          .firstWhere((c) => c.name == '奶茶' && c.kind == CategoryKind.expense);
      return rows.where((b) => b.categoryId == tea.id).length;
    }

    expect(await teaCount(), 24);

    // 改完再重启，仍然可以撤销。
    h.container.invalidate(assistantProvider);
    await _settle(tester);
    await tester.ensureVisible(find.byKey(ValueKey('$card-undo')));
    await tester.tap(find.byKey(ValueKey('$card-undo')));
    await _settle(tester);
    expect(await teaCount(), 0);

    // 清空后重启也不会回来。
    await tester.tap(find.byKey(const ValueKey('assistant-clear')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('assistant-clear-confirm')));
    await _settle(tester);
    h.container.invalidate(assistantProvider);
    await _settle(tester);
    expect(h.container.read(assistantProvider), isEmpty);
  });

  testWidgets('AI 助手导入文件：选文件、问密码、AI 分步整理、预览里改分类、确认入账、撤销', (tester) async {
    final h = await _pumpAiApp(tester, demoImages: const [1], response: const AiRecognizeResponse(images: [], drafts: [], unassignedImageIndexes: []));
    final path = '${h.tmpDir.path}/import';
    File(path).writeAsBytesSync(
      ZipEncoder(password: '123456').encode(
        Archive()..addFile(ArchiveFile.string('流水.csv', '日期,事项,金额\n2026-12-01,买菜,30\n2026-12-02,奶茶,18\n合计,,48')),
      ),
    );
    _filePicker.next = (name: '流水.zip', path: path);
    Map<String, dynamic> run(String code) => {
      'reply': '整理中',
      'actions': [
        {'id': 'r', 'name': 'import.run', 'summary': '整理每一行', 'arguments': {'file': 'f1', 'code': code}},
      ],
    };
    final api = _ScriptedAgentApi([
      run('draft = objects(tables[0], 0).map((o) => ({ row: o._row, time: o["日期"], type: "expense", amount: Number(o["金额"]), title: o["事项"] }));'),
      run('draft.find((b) => b.row === 4).skip = "合计行"; draft[1].category = "餐饮/奶茶"; print("改好了");'),
      {
        'reply': '整理好了，2 笔要导入，合计行跳过。',
        'actions': [
          {'id': 'p', 'name': 'import.preview', 'arguments': {'file': 'f1'}},
        ],
      },
    ]);
    _assistantFactory.api = api;
    await _openAssistant(tester);
    await tester.tap(find.byKey(const ValueKey('assistant-attach')));
    await _settle(tester);
    expect(find.text('这个压缩包有密码'), findsOneWidget);
    await tester.enterText(find.byKey(const ValueKey('import-password')), '000');
    await tester.tap(find.byKey(const ValueKey('import-password-ok')));
    await _settle(tester);
    expect(find.text('密码不对，再试一次'), findsOneWidget);
    await tester.enterText(find.byKey(const ValueKey('import-password')), '123456');
    await tester.tap(find.byKey(const ValueKey('import-password-ok')));
    await _settle(tester);
    expect(find.text('流水.zip · 4 行'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('assistant-send')));
    await _waitIdle(tester, h);

    expect(jsonEncode(api.bodies), isNot(contains('123456')), reason: '密码不能发给 AI');
    expect(api.bodies.first['with_file'], isTrue);
    expect((api.bodies.first['observations'] as List).single['action'], 'import.open');
    expect(((api.bodies[1]['observations'] as List).last as Map)['data']['report']['problems'], isNotNull);
    final reply = h.container.read(assistantProvider).last;
    expect(find.text('导入 2 笔账单'), findsOneWidget);
    expect(await tester.runAsync(() => h.db.select(h.db.bills).get()), isEmpty, reason: '确认前不写账本');

    await tester.ensureVisible(find.byKey(ValueKey('assistant-action-${reply.id}-p-preview')));
    await tester.tap(find.byKey(ValueKey('assistant-action-${reply.id}-p-preview')));
    await _settle(tester);
    expect(find.text('新账单 2'), findsOneWidget);
    expect(find.text('不导入 1'), findsOneWidget);
    expect(find.text('还没分类，点这里选'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('import-bill-0')));
    await tester.pump();
    expect(find.text('导入选中的 1 笔'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('import-confirm')));
    await _settle(tester);
    await _advance(tester, 300);
    final bills = (await tester.runAsync(() => h.db.select(h.db.bills).get()))!;
    expect(bills.single.title, '奶茶');
    expect(bills.single.memberId, isNotNull, reason: '没写谁付的就算自己记的');
    await tester.ensureVisible(find.byKey(ValueKey('assistant-action-${reply.id}-p-undo')));
    await tester.tap(find.byKey(ValueKey('assistant-action-${reply.id}-p-undo')));
    await _settle(tester);
    expect((await tester.runAsync(() => h.db.select(h.db.bills).get()))!.single.deletedAt, isNotNull);
  });

  testWidgets('AI 用不了时，认得的格式照样能导入', (tester) async {
    final h = await _pumpAiApp(tester, demoImages: const [1], response: const AiRecognizeResponse(images: [], drafts: [], unassignedImageIndexes: []));
    final path = '${h.tmpDir.path}/import';
    File(path).writeAsStringSync(
      '交易时间,交易类型,交易对方,商品,收/支,金额(元),支付方式,当前状态,交易单号,商户单号,备注\n'
      '2026-11-07 12:00:00,商户消费,示例咖啡,拿铁,支出,¥19.90,零钱,支付成功,3,3,/',
    );
    _filePicker.next = (name: '微信.csv', path: path);
    _assistantFactory.api = _ScriptedAgentApi([])..error = const AiImportException('AI 正忙，请稍后重试', code: 'timeout');
    await _openAssistant(tester);
    await tester.tap(find.byKey(const ValueKey('assistant-attach')));
    await _settle(tester);
    await tester.tap(find.byKey(const ValueKey('assistant-send')));
    await _waitIdle(tester, h);
    expect(find.textContaining('已经按「微信支付账单」的格式整理好'), findsOneWidget);
    expect(find.textContaining('先别导入'), findsOneWidget);
    expect(find.text('导入 1 笔账单'), findsOneWidget);
    expect(find.textContaining('→'), findsNothing, reason: '说明不是改动，不画箭头');

    // 导入以后，「先别导入」这句就不对了。
    final id = h.container.read(assistantProvider).last.id;
    await tester.ensureVisible(find.byKey(ValueKey('assistant-action-$id-preset-confirm')));
    await tester.tap(find.byKey(ValueKey('assistant-action-$id-preset-confirm')));
    await _settle(tester);
    expect(find.text('已导入 1 笔'), findsOneWidget);
    expect(find.textContaining('先别导入'), findsNothing);
  });

  testWidgets('AI 整理文件时原地打转：一直看得到最近的报告，几次没进展就直接给用户确认', (tester) async {
    final h = await _pumpAiApp(tester, demoImages: const [1], response: const AiRecognizeResponse(images: [], drafts: [], unassignedImageIndexes: []));
    final path = '${h.tmpDir.path}/import';
    File(path).writeAsStringSync(
      '交易时间,交易类型,交易对方,商品,收/支,金额(元),支付方式,当前状态,交易单号,商户单号,备注\n'
      '2026-11-07 12:00:00,商户消费,示例咖啡,拿铁,支出,¥19.90,零钱,支付成功,3,3,/',
    );
    _filePicker.next = (name: '微信.csv', path: path);
    final api = _ScriptedAgentApi([
      for (var i = 0; i < 24; i++)
        {
          'reply': '正在分类',
          'actions': [
            {'id': 'r$i', 'name': 'import.run', 'arguments': {'file': 'f1', 'code': 'draft[0].category = "餐饮/奶茶";'}},
          ],
        },
    ]);
    _assistantFactory.api = api;
    await _openAssistant(tester);
    await tester.tap(find.byKey(const ValueKey('assistant-attach')));
    await _settle(tester);
    await tester.tap(find.byKey(const ValueKey('assistant-send')));
    await _waitIdle(tester, h);

    expect(api.bodies, hasLength(5), reason: '改好一次，再重复四次就停');
    for (final body in api.bodies) {
      final reports = [
        for (final o in body['observations'] as List)
          if (((o as Map)['data'] as Map?)?['report'] case final Map r) r,
      ];
      expect(reports, hasLength(1), reason: '只带最近一份报告，但不能一份都没有');
    }
    expect(find.text('导入 1 笔账单'), findsOneWidget);
    expect(find.textContaining('整理好了，核对一下再导入'), findsOneWidget);
    expect(find.textContaining('没分类'), findsNothing);
  });

  testWidgets('AI 助手：可以停止；写动作出错时把原因告诉模型再试', (tester) async {
    final h = await _pumpAiApp(tester, demoImages: const [1], response: const AiRecognizeResponse(images: [], drafts: [], unassignedImageIndexes: []));
    final api = _ScriptedAgentApi([
      {'reply': '不会显示', 'final': true},
      {
        'reply': '改一下',
        'actions': [
          {'id': 'a', 'name': 'bill.batch_update', 'arguments': {'set': 's5', 'patch': {'category': '餐饮/奶茶'}}},
        ],
      },
      {'reply': '没找到要改的账单', 'final': true},
    ])..gate = Completer<void>();
    _assistantFactory.api = api;
    await _openAssistant(tester);
    await tester.enterText(find.byKey(const ValueKey('assistant-input')), '你好');
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('assistant-send')));
    await _advance(tester, 300);
    await tester.tap(find.byTooltip('停止'));
    await _advance(tester, 200);
    expect(find.text('已停止'), findsOneWidget);
    api.gate!.complete();
    api.gate = null;
    await _advance(tester, 200);
    expect(find.text('不会显示'), findsNothing);

    await tester.enterText(find.byKey(const ValueKey('assistant-input')), '都改成奶茶');
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('assistant-send')));
    await _waitIdle(tester, h);
    expect((api.bodies.last['observations'] as List).single['error'], contains('没有「s5」这组账单'));
    expect(find.text('没找到要改的账单'), findsOneWidget);
  });

  testWidgets('AI 助手：出错可重试；请求中离开页面不影响，回来能看到回答', (tester) async {
    var fail = true;
    final gate = Completer<void>();
    _assistant.handler = (body) async {
      if (fail) {
        fail = false;
        throw const AiImportException('AI 没能给出回答，换个说法再试试', code: 'llm_failed');
      }
      await gate.future;
      return AssistantReply.fromJson({'intent': 'chat', 'reply': '你好呀，我可以帮你记账和查账～'});
    };
    final h = await _pumpAiApp(tester, demoImages: const [1], response: const AiRecognizeResponse(images: [], drafts: [], unassignedImageIndexes: []));
    await _openAssistant(tester);
    await tester.enterText(find.byKey(const ValueKey('assistant-input')), '你好');
    await tester.pump(); // 有文字后发送按钮才可点
    await tester.tap(find.byKey(const ValueKey('assistant-send')));
    await _waitIdle(tester, h);
    expect(find.text('AI 没能给出回答，换个说法再试试'), findsOneWidget);
    final reply = h.container.read(assistantProvider).last;

    await tester.tap(find.byKey(ValueKey('assistant-retry-${reply.id}')));
    await _advance(tester, 300);
    expect(find.byKey(const ValueKey('assistant-pending')), findsOneWidget);
    // 离开页面。
    await tester.tap(find.byTooltip('返回'));
    await _advance(tester, 600);
    expect(find.byKey(const ValueKey('assistant-input')), findsNothing);
    await tester.runAsync(() async {
      gate.complete();
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await _advance(tester, 300);
    await _openAssistant(tester);
    expect(find.text('你好呀，我可以帮你记账和查账～'), findsOneWidget);
    // 第二次请求带上了之前的用户原话。
    expect((_assistant.bodies.last['messages'] as List).last['content'], '你好');

    // 清空对话。
    await tester.tap(find.byKey(const ValueKey('assistant-clear')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('assistant-clear-confirm')));
    await tester.pumpAndSettle();
    expect(find.text('你好，我是橙团记账的 AI 助手'), findsOneWidget);
  });

  testWidgets('AI 助手草稿：保存前改金额标题、不要了可撤销；示例填进输入框；没发出去的字离开后还在', (tester) async {
    _assistant.handler = (body) async => AssistantReply.fromJson({
      'intent': 'record',
      'reply': '',
      'drafts': [
        {'type': 'expense', 'amount_cents': 2500, 'occurred_at': null, 'title': '面', 'note': '', 'category': '餐饮/奶茶', 'tags': [], 'account': '微信支付', 'member': null},
      ],
    });
    final h = await _pumpAiApp(tester, demoImages: const [1], response: const AiRecognizeResponse(images: [], drafts: [], unassignedImageIndexes: []));
    await _openAssistant(tester);
    IconButton sendButton() => tester.widget<IconButton>(find.byKey(const ValueKey('assistant-send')));
    expect(sendButton().onPressed, isNull, reason: '没输入文字时发送按钮不可点');

    // 记账示例只填进输入框，不直接发。
    await tester.tap(find.byKey(const ValueKey('assistant-example-中午吃面 25 微信')));
    await tester.pump();
    expect(_assistant.bodies, isEmpty);
    expect(tester.widget<TextField>(find.byKey(const ValueKey('assistant-input'))).controller!.text, '中午吃面 25 微信');
    expect(sendButton().onPressed, isNotNull);
    await tester.enterText(find.byKey(const ValueKey('assistant-input')), '中午吃面 28 微信');
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('assistant-send')));
    await _waitIdle(tester, h);
    final reply = h.container.read(assistantProvider).last;

    // 保存前改金额和标题。
    await tester.tap(find.byKey(ValueKey('assistant-edit-${reply.id}-0')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('assistant-edit-amount')), '28');
    await tester.enterText(find.byKey(const ValueKey('assistant-edit-title')), '牛肉面');
    await tester.tap(find.byKey(const ValueKey('assistant-edit-save')));
    await _advance(tester, 300);
    await tester.pumpAndSettle();
    expect(find.text('¥28.00'), findsOneWidget);
    expect(find.text('牛肉面'), findsOneWidget);

    // 不要了 → 可以撤销。
    await tester.tap(find.byKey(ValueKey('assistant-discard-${reply.id}-0')));
    await tester.pumpAndSettle();
    expect(find.text('已放弃'), findsOneWidget);
    await tester.tap(find.byKey(ValueKey('assistant-restore-${reply.id}-0')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(ValueKey('assistant-save-${reply.id}-0')));
    await _pumpUntil(tester, () => find.byKey(ValueKey('assistant-view-${reply.id}-0')).evaluate().isNotEmpty);
    final bills = await tester.runAsync(() => h.db.select(h.db.bills).get());
    expect(bills!.singleWhere((b) => b.title == '牛肉面').amount, 2800);

    // 输入一半离开页面，回来文字还在。
    await tester.enterText(find.byKey(const ValueKey('assistant-input')), '上个月奶茶');
    await tester.tap(find.byTooltip('返回'));
    await tester.pumpAndSettle();
    await _openAssistant(tester);
    expect(tester.widget<TextField>(find.byKey(const ValueKey('assistant-input'))).controller!.text, '上个月奶茶');
  });
}
