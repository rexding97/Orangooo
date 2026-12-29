import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:drift/native.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image_picker/image_picker.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:chengtuan_ledger/ai/ai_channel.dart';
import 'package:chengtuan_ledger/ai/bill_review.dart' show ReviewUndoConflict;
import 'package:chengtuan_ledger/ai/ai_import_api.dart';
import 'package:chengtuan_ledger/ai/ai_draft_store.dart';
import 'package:chengtuan_ledger/ai/ai_import_job.dart';
import 'package:chengtuan_ledger/ai/ai_import_models.dart';
import 'package:chengtuan_ledger/ai/ai_providers.dart';
import 'package:chengtuan_ledger/ai/ai_time.dart';
import 'package:chengtuan_ledger/app.dart';
import 'package:chengtuan_ledger/core/router/app_router.dart';
import 'package:chengtuan_ledger/core/services/gallery_service.dart';
import 'package:chengtuan_ledger/core/services/image_picker_service.dart';
import 'package:chengtuan_ledger/core/theme/app_themes.dart';
import 'package:chengtuan_ledger/core/theme/theme_controller.dart';
import 'package:chengtuan_ledger/core/widgets/svg_asset_cache.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/media/media_store.dart';
import 'package:chengtuan_ledger/data/providers.dart';
import 'package:chengtuan_ledger/data/repositories/account_repository.dart';
import 'package:chengtuan_ledger/data/repositories/attachment_repository.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/repositories/member_repository.dart';
import 'package:chengtuan_ledger/data/repositories/refund_repository.dart';
import 'package:chengtuan_ledger/data/repositories/tag_repository.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
import 'package:chengtuan_ledger/features/add_bill/add_bill_page.dart';
import 'package:chengtuan_ledger/features/add_bill/widgets/ai_remember_row.dart';
import 'package:chengtuan_ledger/features/bill_detail/duplicate_bills.dart';
import 'package:chengtuan_ledger/features/categories/category_grid_picker.dart';
import 'package:chengtuan_ledger/ai/ai_preferences.dart';
import 'package:chengtuan_ledger/features/bill_detail/bill_detail_page.dart';
import 'package:chengtuan_ledger/features/home/home_page.dart';
import 'package:chengtuan_ledger/features/home/widgets/bill_card.dart';
import 'package:chengtuan_ledger/features/ai_import/ai_import_page.dart';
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

/// 选到的图在手机相册里的编号依次是 [ids]；0 表示不知道是哪一张。
class _FakeGallery extends GalleryService {
  _FakeGallery(this.ids);

  final List<int> ids;
  final List<List<int>> trashed = [];
  Object? error;
  late List<String> source;
  SilentTrash silent = SilentTrash.none;

  @override
  Future<SilentTrash> getSilentTrash() async => silent;

  @override
  Future<SilentTrash> askSilentTrash() async => silent = SilentTrash.on;

  @override
  Future<({List<String> paths, int skipped})?> pick({required int limit}) async => (
    paths: [
      for (final (i, id) in ids.indexed)
        File(source[i]).copySync('${File(source[i]).parent.path}/share_1_$i${id == 0 ? '' : '_m$id'}.png').path,
    ],
    skipped: 0,
  );

  @override
  Future<bool> trash(List<int> ids) async {
    trashed.add(ids);
    if (error != null) throw error!;
    return true;
  }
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

Future<void> _ensureAiVisible(WidgetTester tester, Finder finder) async {
  if (finder.evaluate().isNotEmpty) {
    await tester.ensureVisible(finder);
    await tester.pumpAndSettle();
    return;
  }
  await tester.scrollUntilVisible(
    finder,
    180,
    scrollable: find.byType(Scrollable).last,
  );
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
  _FakeGallery? gallery,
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
      if (gallery != null) galleryServiceProvider.overrideWithValue(gallery..source = paths),
      aiImportApiFactoryProvider.overrideWithValue(factory),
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

Future<void> _waitAddBill(WidgetTester tester) async {
  await _pumpUntil(
    tester,
    () => find.byType(AddBillPage).evaluate().isNotEmpty,
  );
  await tester.pump(const Duration(milliseconds: 400));
  await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
  await tester.pumpAndSettle();
}

/// 等清单列出来。
Future<void> _waitReview(WidgetTester tester) async {
  await _pumpUntil(tester, () => _k('review-list').evaluate().isNotEmpty);
  await tester.pumpAndSettle();
}

Finder _k(String key) => find.byKey(ValueKey(key));

Future<void> _tapOn(WidgetTester tester, String key) async {
  await _ensureAiVisible(tester, _k(key));
  await tester.tap(_k(key));
  await _settle(tester);
}

Future<void> _tapAddBillSave(WidgetTester tester) async {
  final bottom = find.byKey(const ValueKey('add-bill-confirm'));
  // 键盘收起时只有底部的保存按钮，打开时只有右上角的。
  expect(find.text('保存'), bottom.evaluate().isEmpty ? findsOneWidget : findsNothing);
  await tester.tap(bottom.evaluate().isEmpty ? find.text('保存') : bottom);
  await _pumpUntil(tester, () => find.byType(AddBillPage).evaluate().isEmpty);
}

Future<void> _saveInAddBill(WidgetTester tester) async {
  await _waitAddBill(tester);
  await _tapAddBillSave(tester);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    await loadTestFonts();
    await SvgAssetCache.preload();
  });

  testWidgets('手账可只存照片，选图副本清理后仍可打开，不触发识别和记账', (tester) async {
    final h = await _pumpAiApp(tester, demoImages: const [1, 2]);
    await tester.tap(find.byKey(const ValueKey('nav-time')));
    await _settle(tester);
    await tester.tap(find.text('写一篇'));
    await _settle(tester);
    await tester.tap(find.text('添加照片'));
    await _settle(tester);
    expect(h.picker.pickCalls, 1);
    await tester.ensureVisible(find.text('保存到本机'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存到本机'));
    final photo = find.byKey(const ValueKey('journal-photo-1'));
    await _pumpUntil(tester, () => photo.evaluate().isNotEmpty);
    await _settle(tester);
    await tester.runAsync(() async {
      for (final path in h.imagePaths) {
        await File(path).delete();
      }
    });
    await tester.tap(find.byTooltip('上个月'));
    await _settle(tester);
    await tester.tap(find.byTooltip('下个月'));
    await _pumpUntil(tester, () => photo.evaluate().isNotEmpty);
    await _settle(tester);
    expect(find.text('当天小票'), findsNothing);
    await tester.tap(photo);
    await _settle(tester);
    expect(find.text('2 / 2'), findsOneWidget);
    expect(h.api.calls, 0);
    expect(h.container.read(aiJobsProvider), isEmpty);
  });

  testWidgets('手账编辑时照片读取失败保留原文，退出需确认', (tester) async {
    final h = await _pumpAiApp(tester, demoImages: const [1, 2]);
    await tester.tap(find.byKey(const ValueKey('nav-time')));
    await _settle(tester);
    await tester.tap(find.text('写一篇'));
    await _settle(tester);
    final field = find.byKey(const ValueKey('journal-text'));
    await tester.enterText(field, '第一次去公园');
    await tester.tap(find.text('保存到本机'));
    await _pumpUntil(tester, () => find.text('仅本机').evaluate().isNotEmpty);
    await _settle(tester);
    await tester.tap(find.text('第一次去公园'));
    await _settle(tester);
    await tester.enterText(field, '新的文字');
    await tester.tap(find.text('添加照片'));
    await _settle(tester);
    await tester.runAsync(() => File(h.imagePaths.last).delete());
    await tester.ensureVisible(find.text('保存到本机'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存到本机'));
    await _pumpUntil(tester, () => find.textContaining('未能保存').evaluate().isNotEmpty);
    expect(find.text('新的文字'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await _settle(tester);
    await tester.tap(find.text('放弃修改'));
    await _settle(tester);
    await tester.tap(find.byTooltip('上个月'));
    await _settle(tester);
    await tester.tap(find.byTooltip('下个月'));
    await _pumpUntil(tester, () => find.text('第一次去公园').evaluate().isNotEmpty);
    expect(find.text('新的文字'), findsNothing);
    expect(h.api.calls, 0);
  });

  testWidgets('切到时光或助手点图记，取消选图保留当前页和未发出的文字', (tester) async {
    final h = await _pumpAiApp(tester, demoImages: const []);
    Finder entry(String name) => find.byKey(ValueKey(name));
    await tester.tap(entry('nav-assistant'));
    await _settle(tester);
    await tester.enterText(entry('assistant-input'), '昨天的午餐');
    tester.view.viewInsets = const FakeViewPadding(bottom: 600);
    addTearDown(tester.view.resetViewInsets);
    await _settle(tester);
    expect(tester.getBottomLeft(entry('assistant-input')).dy, lessThanOrEqualTo(544));
    tester.view.resetViewInsets();
    await _settle(tester);
    await tester.tap(entry('home-ai-button'));
    await _settle(tester);
    expect(h.picker.pickCalls, 1);
    expect(find.text('昨天的午餐'), findsOneWidget);
    await tester.tap(entry('nav-time'));
    await _settle(tester);
    await tester.tap(entry('home-ai-button'));
    await _settle(tester);
    expect(h.picker.pickCalls, 2);
    expect(find.byTooltip('上个月'), findsOneWidget);
    await tester.tap(entry('nav-assistant'));
    await _settle(tester);
    expect(find.text('昨天的午餐'), findsOneWidget);
    expect(find.byType(AiImportPage), findsNothing);
  });

  for (final conflict in [false, true]) {
    testWidgets('撤销写入失败可重试，账单冲突不重试：冲突=$conflict', (tester) async {
      await tester.pumpWidget(MaterialApp(theme: buildAppTheme(appThemes.first), home: const Scaffold()));
      final context = tester.element(find.byType(Scaffold));
      var attempts = 0, opened = 0;
      final saved = AiImportSaveResult(
        count: 1, billDates: const [], canRetryUndo: () => true,
        undo: () async {
          attempts++;
          if (conflict) throw const ReviewUndoConflict();
          if (attempts == 1) throw StateError('write failed');
        },
      );
      await saved.undoWithFeedback(context, onSuccess: () async { opened++; });
      await tester.pumpAndSettle();
      expect(opened, 0);
      final retry = find.text('重试撤销');
      if (conflict) {
        expect(retry, findsNothing);
        expect(find.textContaining('已保留当前记录'), findsOneWidget);
      } else {
        await tester.tap(retry);
        await tester.pumpAndSettle();
        expect(attempts, 2);
        expect(opened, 1);
      }
    });
  }

  testWidgets('AI 导入主流程：组装 context、合并/未归类/编辑/排序、保存账单退款与图片顺序', (tester) async {
    late int parentTagId;
    late int teaTagId;
    late int coffeeTagId;
    late int milkTeaCatId;
    late int coffeeCatId;
    late int milkTeaTopId;
    late int alipayId;
    late int bankId;

    final response = AiRecognizeResponse(
      images: const [
        AiOcrImageInfo(index: 0, kind: 'payment', ocrChars: 100),
        AiOcrImageInfo(index: 1, kind: 'order', ocrChars: 50),
        AiOcrImageInfo(index: 2, kind: 'refund', ocrChars: 30),
        AiOcrImageInfo(index: 3, kind: 'payment', ocrChars: 40),
        AiOcrImageInfo(index: 4, kind: 'payment', ocrChars: 20),
        AiOcrImageInfo(index: 5, kind: 'other', ocrChars: 0),
      ],
      drafts: [
        AiRecognizeDraft(
          type: 'expense',
          amountCents: 2350,
          occurredAt: DateTime(2026, 12, 18, 19, 42),
          merchant: '喜茶',
          note: '多肉葡萄 ×1',
          title: '多肉葡萄',
          category: '餐饮/奶茶',
          tags: ['下午茶'],
          account: '微信支付',
          member: 'Demo',
          imageIndexes: [0, 1],
          reason: '微信支付账单截图，商户喜茶',
        ),
        AiRecognizeDraft(
          type: 'refund',
          amountCents: 500,
          merchant: '喜茶退款',
          note: '少冰退差价',
          account: '微信支付',
          member: 'Demo',
          imageIndexes: [2],
          refundOf: 0,
          reason: '退款截图，金额 5 元',
        ),
        AiRecognizeDraft(
          type: 'expense',
          amountCents: 1200,
          merchant: '便利店',
          note: '矿泉水',
          title: '矿泉水',
          account: '支付宝',
          imageIndexes: [3],
          reason: '订单截图',
        ),
        AiRecognizeDraft(
          type: 'income',
          amountCents: 800000,
          merchant: '工资',
          note: '12月工资',
          title: '12月工资',
          category: '工资/月薪',
          account: '银行卡',
          member: 'Demo',
          imageIndexes: [4],
          reason: '工资入账通知',
        ),
      ],
      unassignedImageIndexes: [5],
      model: 'deepseek-chat',
      elapsedMs: 1234,
    );

    final h = await _pumpAiApp(
      tester,
      response: response,
      prepare: (db, paths) async {
        final ledger = (await db.select(db.ledgers).get()).first;
        final members = await MemberRepository(db).getMembers();
        final me = members.firstWhere((m) => m.isDefault);
        final tagRepo = TagRepository(db);
        parentTagId = await tagRepo.createTag(ledgerId: ledger.id, name: '饮品');
        teaTagId = await tagRepo.createTag(
          ledgerId: ledger.id,
          name: '下午茶',
          parentId: parentTagId,
        );
        coffeeTagId = await tagRepo.createTag(
          ledgerId: ledger.id,
          name: '咖啡',
          parentId: parentTagId,
        );
        final cats = await db.select(db.categories).get();
        milkTeaCatId =
            cats.firstWhere((c) => c.name == '奶茶' && c.kind == CategoryKind.expense).id;
        coffeeCatId =
            cats.firstWhere((c) => c.name == '咖啡' && c.kind == CategoryKind.expense).id;
        milkTeaTopId = cats.firstWhere((c) => c.id == milkTeaCatId).parentId!;
        final accountRepo = AccountRepository(db);
        final accounts = await accountRepo.getAccounts();
        alipayId = accounts.firstWhere((a) => a.name == '支付宝').id;
        bankId = accounts.firstWhere((a) => a.name == '银行卡').id;
        final cash = accounts.firstWhere((a) => a.name == '现金');
        await accountRepo.setArchived(cash.id, true);

        await _addBill(
          db,
          merchant: '喜茶',
          note: '多肉葡萄',
          title: '下午茶',
          cents: 1800,
          categoryName: '奶茶',
          accountName: '微信支付',
          occurredAt: DateTime(2026, 12, 10, 15),
          tagIds: [teaTagId],
          memberId: me.id,
        );
        await _addBill(
          db,
          merchant: '地铁',
          note: '通勤',
          cents: 400,
          categoryName: '交通',
          accountName: '支付宝',
          occurredAt: DateTime(2026, 12, 9, 8),
          memberId: me.id,
        );
      },
    );

    // 点主页「AI 记账」→ 选图 → 自动识别。
    await tester.tap(find.byKey(const ValueKey('home-ai-button')));
    await _waitReview(tester);
    await tester.pumpAndSettle();

    expect(h.picker.pickCalls, 1);
    expect(h.picker.lastLimit, 30);
    expect(h.api.lastContext!['mode'], 'auto');
    expect(h.factory.createCalls, 1);
    expect(h.factory.lastBaseUrl, 'https://ledger.test');
    expect(h.factory.lastToken, isNotNull);
    expect(h.factory.lastToken, isNotEmpty);
    expect(h.api.lastImages!.length, 6);
    expect(h.api.lastImages!.every((i) => i.filename.endsWith('.jpg') && i.bytes.isNotEmpty), isTrue);

    final ctx = h.api.lastContext!;
    expect(ctx['timezone'], aiTimezoneName(DateTime.now().timeZoneOffset));
    expect(ctx['today'], isA<String>());
    expect(ctx['me'], 'Demo');
    expect((ctx['members'] as List).toSet(), {'Demo', '小团'});
    final expenseCats = (ctx['expense_categories'] as List).cast<Map<String, dynamic>>();
    expect(
      expenseCats.firstWhere((c) => c['name'] == '餐饮')['children'],
      contains('奶茶'),
    );
    final ctxTags = (ctx['tags'] as List).cast<Map<String, dynamic>>();
    expect(ctxTags.firstWhere((t) => t['name'] == '饮品')['children'], containsAll(['下午茶', '咖啡']));
    final ctxAccounts = (ctx['accounts'] as List).cast<Map<String, dynamic>>();
    expect(ctxAccounts.map((a) => a['name']), contains('微信支付'));
    expect(ctxAccounts.map((a) => a['name']), isNot(contains('现金')));
    expect(ctx['hints'], isEmpty, reason: '手机没认出文字，不知道哪些旧账相似，就不带');

    final id = h.container.read(aiJobsProvider).single.id;
    String row(int n) => 'review-row-$id-$n';
    expect(find.text('核对 4 笔'), findsOneWidget);
    expect(find.text('多肉葡萄'), findsOneWidget);
    expect(find.textContaining('退到「多肉葡萄」'), findsOneWidget);
    // 矿泉水没认出分类，放在前面，不选就先不记。
    expect(find.text('先看这 1 笔'), findsOneWidget);
    expect(find.text('这 3 笔没问题  点一笔可以改', findRichText: true), findsOneWidget);
    expect(find.text('记下 3 笔'), findsOneWidget);
    expect(find.text('矿泉水还没选分类，先留在首页'), findsOneWidget);

    // 把矿泉水合并到多肉葡萄，金额用多肉葡萄的。
    await _ensureAiVisible(tester, _k(row(0)));
    await tester.longPress(_k(row(0)));
    await tester.pumpAndSettle();
    await _tapOn(tester, row(2));
    await _tapOn(tester, 'review-batch-merge');
    await _tapOn(tester, 'review-merge-2350');
    await _pumpUntil(tester, () => find.text('核对 3 笔').evaluate().isNotEmpty);
    expect(find.text('核对 3 笔'), findsOneWidget);
    expect(find.text('记下 3 笔'), findsOneWidget);

    // 去掉勾就是不记，再点一下又记。
    await _tapOn(tester, 'review-check-$id-1');
    expect(find.text('记下 2 笔'), findsOneWidget);
    await _tapOn(tester, 'review-check-$id-1');
    expect(find.text('记下 3 笔'), findsOneWidget);

    // 没用上的图片放到工资那笔。
    await _tapOn(tester, 'ai-unassigned-5');
    await _tapOn(tester, 'review-assign-2');
    expect(_k('ai-unassigned-section'), findsNothing);

    // 点开多肉葡萄，用「记一笔」的页面改：金额、标题、备注、分类、标签、账户、成员、图片顺序。
    await _tapOn(tester, row(0));
    await _tapOn(tester, 'add-bill-amount');
    for (final key in ['⌫', '⌫', '⌫', '⌫', '⌫', '3', '0', '.', '5']) {
      await tester.tap(_k('keypad-$key'));
    }
    await tester.pump();
    await tester.tap(_k('keypad-collapse'));
    await tester.pumpAndSettle();
    await tester.enterText(_k('add-bill-title-field'), '生椰拿铁');
    await tester.enterText(_k('add-bill-note-field'), '多肉葡萄 ×2');
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pumpAndSettle();
    await _tapOn(tester, 'add-bill-category-change');
    await _tapOn(tester, 'add-bill-cat-child-$coffeeCatId');
    await _tapOn(tester, 'add-bill-tags-open');
    await _tapOn(tester, 'tag-toggle-$coffeeTagId');
    await _tapOn(tester, 'add-bill-tags-confirm');
    await _tapOn(tester, 'add-bill-account-chip');
    await _tapOn(tester, 'add-bill-account-$alipayId');
    final membersNow = await tester.runAsync(() => MemberRepository(h.db).getMembers());
    final tuanId = membersNow!.firstWhere((m) => m.uuid == 'member-xiaotuan').id;
    await _ensureAiVisible(tester, find.text('我记'));
    await tester.tap(find.text('我记'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('小团记'));
    await tester.pumpAndSettle();
    await _tapOn(tester, 'open-image-order');
    await _tapOn(tester, 'order-down-0');
    await _tapOn(tester, 'image-order-done');

    // 接着看下一笔（退款），再下一笔（工资）改成支出。
    await _tapOn(tester, 'draft-next');
    expect(find.text('第 2 笔 · 共 3 笔'), findsOneWidget);
    expect(find.text('退到「生椰拿铁」'), findsOneWidget);
    await _tapOn(tester, 'draft-next');
    await tester.tap(find.text('支出').first);
    await tester.pumpAndSettle();
    await _tapOn(tester, 'add-bill-cat-top-$milkTeaTopId');
    await _tapOn(tester, 'add-bill-cat-child-$milkTeaCatId');
    await _tapOn(tester, 'add-bill-confirm');
    expect(find.text('生椰拿铁'), findsOneWidget);

    // 保存。
    await _tapOn(tester, 'ai-save-button');
    await _pumpUntil(tester, () => find.textContaining('记好了 3 笔').evaluate().isNotEmpty);

    // ---- 数据库断言 ----
    final billRepo = BillRepository(h.db);
    final activeBills = await tester.runAsync(() async {
      final rows = await h.db.select(h.db.bills).get();
      return rows.where((b) => b.deletedAt == null).toList();
    });
    expect(activeBills!.length, 4, reason: '2 条预置 hint 账单 + AI 导入 2 笔账单');

    final teaBill = activeBills.firstWhere((b) => b.title == '生椰拿铁');
    expect(teaBill.amount, 3050);
    expect(teaBill.type, BillType.expense);
    expect(teaBill.title, '生椰拿铁');
    expect(teaBill.note, '多肉葡萄 ×2');
    expect(teaBill.categoryId, coffeeCatId);
    expect(teaBill.accountId, alipayId);
    expect(teaBill.account, '支付宝');
    expect(teaBill.memberId, tuanId);
    final expectedTeaTime = DateTime(2026, 12, 18, 19, 42);
    expect(teaBill.occurredAt.year, expectedTeaTime.year);
    expect(teaBill.occurredAt.month, expectedTeaTime.month);
    expect(teaBill.occurredAt.day, expectedTeaTime.day);
    expect(teaBill.occurredAt.hour, expectedTeaTime.hour);
    expect(teaBill.occurredAt.minute, expectedTeaTime.minute);
    final teaTags = await tester.runAsync(() => TagRepository(h.db).getTagsForBill(teaBill.id));
    expect(teaTags!.map((t) => t.name).toSet(), {'下午茶', '咖啡'});

    final attRepo = AttachmentRepository(h.db);
    final teaAtts = await tester.runAsync(
      () => attRepo.getAttachments(AttachmentOwnerType.bill, teaBill.id),
    );
    expect(teaAtts!.map((a) => a.sha256).toList(),
        [h.imageShas[1], h.imageShas[0], h.imageShas[3]]);

    final refunds = await tester.runAsync(() => RefundRepository(h.db).getRefunds(teaBill.id));
    expect(refunds!.length, 1);
    expect(refunds.single.amount, 500);
    expect(refunds.single.reason, '少冰退差价');
    final refundAtts = await tester.runAsync(
      () => attRepo.getAttachments(AttachmentOwnerType.refund, refunds.single.id),
    );
    expect(refundAtts!.map((a) => a.sha256).toList(), [h.imageShas[2]]);

    final salaryBill = activeBills.firstWhere((b) => b.merchant == '工资');
    expect(salaryBill.amount, 800000);
    expect(salaryBill.title, '12月工资');
    expect(salaryBill.type, BillType.expense, reason: '类型被改成了支出');
    expect(salaryBill.note, '12月工资');
    expect(salaryBill.categoryId, milkTeaCatId);
    expect(salaryBill.accountId, bankId);
    expect(salaryBill.account, '银行卡');
    expect(DateTime.now().difference(salaryBill.occurredAt).abs().inMinutes, lessThan(2));
    final salaryAtts = await tester.runAsync(
      () => attRepo.getAttachments(AttachmentOwnerType.bill, salaryBill.id),
    );
    expect(salaryAtts!.map((a) => a.sha256).toList(),
        [h.imageShas[4], h.imageShas[5]]);

    // 没勾「记住」就什么都不记；AI 原始草稿留着给每日总结对比。
    expect(await tester.runAsync(() => h.db.select(h.db.aiMemories).get()), isEmpty);
    final kept = await tester.runAsync(() => h.db.select(h.db.aiBillDrafts).get());
    expect(kept!.map((d) => d.billUuid), containsAll([teaBill.uuid, salaryBill.uuid]));

    // 预置 hint 账单仍在。
    expect(activeBills.any((b) => b.merchant == '喜茶' && b.amount == 1800), isTrue);
    expect(activeBills.any((b) => b.merchant == '地铁'), isTrue);
    // 分类 id 使用到了正确分类。
    expect(milkTeaCatId, isNot(coffeeCatId));
    expect(billRepo, isNotNull);
  });

  testWidgets('AI 导入：退款草稿 refund_of 为 null → 从已有账单选或跳过', (tester) async {
    late int existingBillId;
    final response = AiRecognizeResponse(
      images: const [
        AiOcrImageInfo(index: 0, kind: 'refund', ocrChars: 10),
        AiOcrImageInfo(index: 1, kind: 'refund', ocrChars: 10),
      ],
      drafts: const [
        AiRecognizeDraft(
          type: 'refund',
          amountCents: 500,
          merchant: '退款1',
          note: '退运费',
          imageIndexes: [0],
        ),
        AiRecognizeDraft(
          type: 'refund',
          amountCents: 300,
          merchant: '退款2',
          note: '跳过这笔',
          imageIndexes: [1],
        ),
        AiRecognizeDraft(
          type: 'expense',
          amountCents: 1500,
          merchant: '新账单',
          note: '随手买',
          category: '餐饮/奶茶',
          imageIndexes: [],
        ),
      ],
      unassignedImageIndexes: const [],
    );

    final h = await _pumpAiApp(
      tester,
      demoImages: const [1, 2],
      response: response,
      prepare: (db, paths) async {
        existingBillId = await _addBill(
          db,
          merchant: '已有账单',
          note: '之前买的',
          cents: 2000,
          categoryName: '奶茶',
          accountName: '微信支付',
          occurredAt: DateTime(2026, 12, 12, 12),
        );
      },
    );

    await tester.tap(find.byKey(const ValueKey('home-ai-button')));
    await _waitReview(tester);
    await tester.pumpAndSettle();
    final id = h.container.read(aiJobsProvider).single.id;
    expect(find.text('退的是哪一笔？'), findsNWidgets(2));
    expect(find.text('记下 1 笔'), findsOneWidget, reason: '没选原账单的先留着');

    // 第一笔退款：选已有账单。
    await _tapOn(tester, 'review-refund-other-$id-0');
    await _pumpUntil(
      tester,
      () => find.byKey(ValueKey('ai-refund-pick-$existingBillId')).evaluate().isNotEmpty,
    );
    await _advance(tester, 400);
    await tester.tap(find.byKey(ValueKey('ai-refund-pick-$existingBillId')));
    await _advance(tester, 600);
    expect(find.textContaining('退到「奶茶」'), findsOneWidget);
    // 第二笔退款：不记。
    await _tapOn(tester, 'review-refund-other-$id-1');
    await _pumpUntil(
      tester,
      () =>
          find.textContaining('退款2').evaluate().isNotEmpty &&
          find.byKey(const ValueKey('ai-refund-skip')).evaluate().length == 1,
    );
    await tester.tap(find.byKey(const ValueKey('ai-refund-skip')));
    await _settle(tester);
    await _tapOn(tester, 'ai-save-button');
    await _pumpUntil(tester, () => find.textContaining('记好了 2 笔').evaluate().isNotEmpty);
    await tester.pumpAndSettle();
    expect(find.textContaining('记好了 2 笔'), findsOneWidget);

    final refunds = await tester.runAsync(
      () => RefundRepository(h.db).getRefunds(existingBillId),
    );
    expect(refunds!.length, 1);
    expect(refunds.single.amount, 500);
    expect(refunds.single.reason, '退运费');
    final atts = await tester.runAsync(
      () => AttachmentRepository(h.db)
          .getAttachments(AttachmentOwnerType.refund, refunds.single.id),
    );
    expect(atts!.map((a) => a.sha256).toList(), [h.imageShas[0]]);
    final allRefunds = await tester.runAsync(() => h.db.select(h.db.refunds).get());
    expect(allRefunds!.length, 1, reason: '跳过的退款不保存');
    final bills = await tester.runAsync(() => h.db.select(h.db.bills).get());
    expect(bills!.any((b) => b.merchant == '新账单' && b.amount == 1500), isTrue);
  });

  testWidgets('AI 导入：账单日期在过去的月份 → 保存后主页自动切到那个月并能看到', (tester) async {
    final now = DateTime.now();
    final past = DateTime(now.year, now.month - 1, 24, 16, 40);
    final response = AiRecognizeResponse(
      images: const [AiOcrImageInfo(index: 0, kind: 'order', ocrChars: 30)],
      drafts: [
        AiRecognizeDraft(
          type: 'expense',
          amountCents: 2680,
          title: '茉莉花茶',
          category: '餐饮/奶茶',
          merchant: '示例茶叶铺',
          note: '花茶 500g',
          occurredAt: past,
          imageIndexes: const [0],
        ),
      ],
      unassignedImageIndexes: const [],
    );
    await _pumpAiApp(tester, demoImages: const [1], response: response);

    await tester.tap(find.byKey(const ValueKey('home-ai-button')));
    await _saveInAddBill(tester);
    await _pumpUntil(tester, () => find.textContaining('记好了 1 笔').evaluate().isNotEmpty);
    await tester.pumpAndSettle();

    final label = past.year == now.year ? '${past.month}月' : '${past.year}年${past.month}月';
    expect(find.textContaining('日期在 ${past.month}月24日，已切到$label'), findsOneWidget);
    expect(find.text(label), findsWidgets);
    expect(find.text('茉莉花茶'), findsOneWidget);

    // 往后翻回本月：这笔不在本月，看不到；本月不能再往后翻。
    await tester.tap(find.byKey(const ValueKey('home-next-month')));
    await tester.pumpAndSettle();
    expect(find.text('茉莉花茶'), findsNothing);
    expect(find.textContaining('本月支出'), findsOneWidget);
    // 再往前翻一个月又能看到。
    await tester.tap(find.byKey(const ValueKey('home-prev-month')));
    await tester.pumpAndSettle();
    expect(find.text('茉莉花茶'), findsOneWidget);
  });

  testWidgets('AI 导入：未登录账号时提示先登录，不调用选图与识别', (tester) async {
    final h = await _pumpAiApp(tester, login: false, response: const AiRecognizeResponse(images: [], drafts: [], unassignedImageIndexes: []));
    await tester.tap(find.byKey(const ValueKey('home-ai-button')));
    await tester.pumpAndSettle();
    expect(find.text('先登录账号'), findsOneWidget);
    expect(find.byKey(const ValueKey('confirm-ok')), findsOneWidget);
    expect(h.picker.pickCalls, 0);
    expect(h.api.calls, 0);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.text('先登录账号'), findsNothing);
  });

  testWidgets('AI 导入：用自己的 AI 渠道时不登录也能选图识别', (tester) async {
    final h = await _pumpAiApp(tester, login: false, response: const AiRecognizeResponse(images: [], drafts: [], unassignedImageIndexes: []));
    final prefs = await SharedPreferences.getInstance();
    await tester.runAsync(() => const AiChannelSettings(mode: 'custom', apiKey: 'sk-test').save(prefs));
    await tester.tap(find.byKey(const ValueKey('home-ai-button')));
    await _pumpUntil(tester, () => h.picker.pickCalls == 1);
    expect(find.text('先登录账号'), findsNothing);
    expect(h.api.calls, 0);
  });

  testWidgets('AI 导入错误：503 未配置 AI；重试 502 可查看 OCR 原文', (tester) async {
    final h = await _pumpAiApp(
      tester,
      error: const AiImportException(
        '服务器还没配置 AI（需要配置 DeepSeek）',
        code: 'ai_not_configured',
        statusCode: 503,
      ),
    );
    await tester.tap(find.byKey(const ValueKey('home-ai-button')));
    await _pumpUntil(tester, () => find.byKey(const ValueKey('ai-error-message')).evaluate().isNotEmpty);
    await tester.pumpAndSettle();
    expect(
      tester.widget<Text>(find.byKey(const ValueKey('ai-error-message'))).data,
      contains('服务器还没配置 AI'),
    );
    expect(find.byKey(const ValueKey('ai-retry-button')), findsOneWidget);

    // 重试遇到模型失败 502 → 可查看 OCR 原文。
    h.api.error = const AiImportException(
      'AI 识别失败，可以查看 OCR 原文后重试',
      code: 'llm_failed',
      statusCode: 502,
      ocrImages: [
        AiOcrImageInfo(
          index: 0,
          kind: 'payment',
          ocrChars: 12,
          ocrText: '微信支付\n-23.50',
        ),
      ],
    );
    await tester.tap(find.byKey(const ValueKey('ai-retry-button')));
    await _pumpUntil(
      tester,
      () {
        final f = find.byKey(const ValueKey('ai-error-message'));
        if (f.evaluate().isEmpty) return false;
        final w = tester.widget<Text>(f);
        return h.api.calls >= 2 && (w.data ?? '').contains('AI 识别失败');
      },
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('ai-view-ocr')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('ai-view-ocr')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('ai-ocr-text-0')), findsOneWidget);
    expect(
      tester.widget<SelectableText>(find.byKey(const ValueKey('ai-ocr-text-0'))).data,
      contains('-23.50'),
    );
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('ai-ocr-text-0')), findsNothing);
  });

  testWidgets('AI 导入：识别中可取消，取消后关闭页面且不再应用结果', (tester) async {
    final gate = Completer<void>();
    final h = await _pumpAiApp(
      tester,
      demoImages: const [1],
      gate: gate,
      response: const AiRecognizeResponse(images: [], drafts: [], unassignedImageIndexes: []),
    );
    await tester.tap(find.byKey(const ValueKey('home-ai-button')));
    await _pumpUntil(
      tester,
      () => h.api.calls >= 1 && find.byKey(const ValueKey('ai-cancel-button')).evaluate().isNotEmpty,
    );
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.textContaining('AI 正在识别账单'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('ai-cancel-button')));
    await tester.pumpAndSettle();
    expect(find.byType(AiImportPage), findsNothing);
    expect(h.api.closed, isTrue);

    await tester.runAsync(() async {
      gate.complete();
      await Future<void>.delayed(const Duration(milliseconds: 40));
    });
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  testWidgets('AI 记账（单笔）：所有图片都归到这一条，备注多行完整显示', (tester) async {
    final response = AiRecognizeResponse(
      images: const [
        AiOcrImageInfo(index: 0, kind: 'order', ocrChars: 30),
        AiOcrImageInfo(index: 1, kind: 'order', ocrChars: 30),
        AiOcrImageInfo(index: 2, kind: 'product_photo', ocrChars: 0),
      ],
      drafts: [
        AiRecognizeDraft(
          type: 'expense',
          amountCents: 5990,
          title: '加厚连帽卫衣',
          category: '餐饮/奶茶',
          merchant: '淘宝',
          note: '冬季加厚连帽卫衣 女款宽松显瘦百搭\n颜色：燕麦色 尺码：M ×1\n运费险 已赠送',
          occurredAt: DateTime(2026, 12, 3, 10, 5),
          imageIndexes: const [1, 0],
        ),
      ],
      unassignedImageIndexes: const [2],
    );
    final h = await _pumpAiApp(tester, demoImages: const [1, 2, 3], response: response);
    expect(find.text('图记'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('home-ai-button')));
    await _waitAddBill(tester);
    expect(h.api.lastContext!['mode'], 'auto');
    expect(h.picker.lastLimit, 30);
    // 识别好后直接打开「记一笔」：金额、标题、备注、图片都填好，核对后点保存。
    expect(find.byType(DuplicateBills), findsNothing, reason: '没有异常就不提示');
    expect(find.textContaining('59.9'), findsWidgets);
    expect(tester.widget<TextField>(find.byKey(const ValueKey('add-bill-title-field'))).controller!.text, '加厚连帽卫衣');
    final noteText = tester.widget<TextField>(find.byKey(const ValueKey('add-bill-note-field'))).controller!.text;
    expect(noteText, contains('颜色：燕麦色 尺码：M ×1'));
    expect(noteText, contains('运费险 已赠送'));
    expect(find.text('图片 3 张'), findsOneWidget, reason: '未归类图片也并进这一笔');

    await _tapAddBillSave(tester);
    await _pumpUntil(tester, () => find.textContaining('记好了 1 笔').evaluate().isNotEmpty);
    final bills = await tester.runAsync(() => h.db.select(h.db.bills).get());
    final saved = bills!.singleWhere((b) => b.amount == 5990);
    expect(saved.note, contains('运费险 已赠送'));
    expect(saved.merchant, '淘宝');
    final atts = await tester.runAsync(
      () => AttachmentRepository(h.db).getAttachments(AttachmentOwnerType.bill, saved.id),
    );
    expect(atts!.map((a) => a.sha256).toList(), [h.imageShas[1], h.imageShas[0], h.imageShas[2]]);
    expect(h.container.read(aiJobsProvider), isEmpty, reason: '保存后任务移除');
  });

  testWidgets('后台识别：识别中可以先离开，主页任务条显示进度，完成后提示并可回来确认', (tester) async {
    final gate = Completer<void>();
    final response = AiRecognizeResponse(
      images: const [AiOcrImageInfo(index: 0, kind: 'payment', ocrChars: 30)],
      drafts: [
        AiRecognizeDraft(
          type: 'expense',
          amountCents: 990,
          title: '生椰拿铁',
          category: '餐饮/奶茶',
          merchant: '瑞幸咖啡',
          occurredAt: DateTime(2026, 12, 3, 9, 30),
          imageIndexes: const [0],
        ),
      ],
      unassignedImageIndexes: const [],
    );
    final h = await _pumpAiApp(tester, demoImages: const [1], response: response, gate: gate);
    await tester.tap(find.byKey(const ValueKey('home-ai-button')));
    await _pumpUntil(
      tester,
      () => h.api.calls >= 1 && find.byKey(const ValueKey('ai-background-button')).evaluate().isNotEmpty,
    );
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.byKey(const ValueKey('ai-background-button')));
    await _advance(tester, 600); // 任务条有转圈动画，不能 pumpAndSettle
    expect(find.byType(AiImportPage), findsNothing);
    final jobId = h.container.read(aiJobsProvider).single.id;
    expect(find.byKey(ValueKey('ai-job-$jobId')), findsOneWidget);
    expect(find.textContaining('正在识别'), findsOneWidget);

    // 识别期间可以正常用别的功能：比如打开搜索再回来。
    await tester.tap(find.byKey(const ValueKey('home-search-button')));
    await _advance(tester, 600);
    expect(find.byKey(const ValueKey('home-search-button')), findsNothing);
    h.container.read(appRouterProvider).pop();
    await _advance(tester, 600);
    expect(find.byKey(const ValueKey('home-search-button')), findsOneWidget);

    await tester.runAsync(() async {
      gate.complete();
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await _pumpUntil(tester, () => find.text('去确认').evaluate().isNotEmpty);
    expect(find.textContaining('识别好了'), findsWidgets);
    expect(h.container.read(aiJobsProvider).single.status, AiJobStatus.ready, reason: '离开页面不取消识别');

    expect(find.text('1 笔待核对'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('ai-pending')));
    await _waitAddBill(tester);
    // 想退出时会先问一句，选「继续编辑」还在记一笔页面。
    await tester.tap(find.byTooltip('关闭'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('add-bill-keep-editing')));
    await tester.pumpAndSettle();
    expect(find.byType(AddBillPage), findsOneWidget);
    await _tapAddBillSave(tester);
    await _pumpUntil(tester, () => find.textContaining('记好了 1 笔').evaluate().isNotEmpty);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('ai-pending')), findsNothing);
    expect(h.api.calls, 1, reason: '回来确认不会重复识别');
  });

  testWidgets('重复账单：同金额同时间默认不保存；同一天同金额只提醒；同一张截图再导入识别为重复', (tester) async {
    final response = AiRecognizeResponse(
      images: const [
        AiOcrImageInfo(index: 0, kind: 'payment', ocrChars: 30),
        AiOcrImageInfo(index: 1, kind: 'payment', ocrChars: 30),
        AiOcrImageInfo(index: 2, kind: 'payment', ocrChars: 30),
      ],
      drafts: [
        AiRecognizeDraft(
          type: 'expense',
          amountCents: 2680,
          category: '餐饮/奶茶',
          title: '花茶',
          occurredAt: DateTime(2026, 11, 24, 16, 40),
          imageIndexes: const [0],
        ),
        AiRecognizeDraft(
          type: 'expense',
          amountCents: 1800,
          category: '餐饮/奶茶',
          title: '午饭',
          occurredAt: DateTime(2026, 11, 24, 12, 0),
          imageIndexes: const [1],
        ),
        AiRecognizeDraft(
          type: 'expense',
          amountCents: 700,
          category: '餐饮/奶茶',
          title: '豆浆',
          occurredAt: DateTime(2026, 11, 25, 8, 0),
          imageIndexes: const [2],
        ),
      ],
      unassignedImageIndexes: const [],
    );
    final h = await _pumpAiApp(
      tester,
      demoImages: const [1, 2, 3],
      response: response,
      prepare: (db, paths) async {
        await _addBill(db, merchant: '示例茶叶铺', title: '茉莉花茶', cents: 2680, categoryName: '奶茶', accountName: '微信支付', occurredAt: DateTime(2026, 11, 24, 16, 40));
        await _addBill(db, merchant: '食堂', cents: 1800, categoryName: '奶茶', accountName: '微信支付', occurredAt: DateTime(2026, 11, 24, 19, 0));
        // 同一天还有三笔金额一样的：相似账单可以有好几笔。
        for (final hour in [9, 20, 15]) {
          await _addBill(db, merchant: '茶摊', title: '$hour 点的茶', cents: 2680, categoryName: '奶茶', accountName: '微信支付', occurredAt: DateTime(2026, 11, 24, hour));
        }
      },
    );
    await tester.tap(find.byKey(const ValueKey('home-ai-button')));
    await _waitReview(tester);
    await tester.pumpAndSettle();

    // 第 0 条：金额和时间都一样 → 像是记过了，默认不记，已有的那笔摆出来对照。
    final id = h.container.read(aiJobsProvider).single.id;
    expect(find.text('先看这 1 笔'), findsOneWidget);
    expect(find.text('像是已经记过了'), findsOneWidget);
    expect(find.text('茉莉花茶 · 11月24日 16:40'), findsOneWidget);
    await tester.tap(find.byWidgetPredicate((w) => '${w.key}'.contains('duplicate-bill-')));
    await _pumpUntil(tester, () => find.text('相似的 4 笔').evaluate().isNotEmpty);
    await tester.pumpAndSettle();
    await tester.tapAt(const Offset(195, 30));
    await tester.pumpAndSettle();
    expect(_k('bill-peek'), findsNothing);
    // 第 1 条：同一天同金额 → 只提醒，照样勾好；第 2 条（豆浆）没有提示。
    Finder inRow(int n, String text) =>
        find.descendant(of: _k('review-row-$id-$n'), matching: find.textContaining(text));
    expect(inRow(1, '当天金额相同'), findsOneWidget);
    expect(inRow(2, '相同'), findsNothing);
    expect(find.text('1 笔不记'), findsOneWidget);

    await _tapOn(tester, 'ai-save-button');
    await _pumpUntil(tester, () => find.textContaining('记好了 2 笔').evaluate().isNotEmpty);
    expect(find.textContaining('1 笔记过的没再记'), findsOneWidget);
    var bills = await tester.runAsync(() => h.db.select(h.db.bills).get());
    expect(bills!.where((b) => b.amount == 2680).length, 4, reason: '重复的那笔没有再存一次');
    expect(bills.where((b) => b.amount == 1800).length, 2);

    // 再导入同一张豆浆截图（金额 AI 认错了、时间也没认出）→ 按图片识别为重复。
    await tester.pumpAndSettle(const Duration(seconds: 5));
    h.api.response = AiRecognizeResponse(
      images: const [AiOcrImageInfo(index: 0, kind: 'payment', ocrChars: 30)],
      drafts: const [
        AiRecognizeDraft(type: 'expense', amountCents: 70, title: '豆浆', imageIndexes: [0]),
      ],
      unassignedImageIndexes: const [],
    );
    final soyMilk = h.imagePaths[2];
    h.picker.paths
      ..clear()
      ..add(soyMilk);
    await tester.tap(find.byKey(const ValueKey('home-ai-button')));
    await _waitAddBill(tester);
    // 单笔：记一笔页面顶部醒目提示可能重复；选「放弃」就不保存，任务也移除。
    expect(find.textContaining('同一张截图', findRichText: true), findsOneWidget);
    // 不离开这一页就能看到已经记过的那笔。
    final soyBill = bills.firstWhere((b) => b.amount == 700).id;
    await tester.tap(find.byKey(ValueKey('duplicate-bill-$soyBill')));
    await _pumpUntil(tester, () => find.byKey(ValueKey('bill-peek-$soyBill')).evaluate().isNotEmpty);
    await tester.pumpAndSettle();
    expect(find.byKey(ValueKey('bill-peek-image-$soyBill-0')), findsOneWidget);
    expect(find.byType(AddBillPage), findsOneWidget);
    await tester.tapAt(const Offset(195, 60));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('bill-peek')), findsNothing);
    await tester.tap(find.byTooltip('关闭'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('add-bill-discard')));
    await _pumpUntil(tester, () => find.byType(AddBillPage).evaluate().isEmpty);
    await tester.pumpAndSettle();
    expect(h.container.read(aiJobsProvider), isEmpty);
    bills = await tester.runAsync(() => h.db.select(h.db.bills).get());
    expect(bills!.where((b) => b.amount == 70), isEmpty);
  });

  testWidgets('AI 记账（单笔）：识别出优惠后自动填进记一笔，保存带上原价和优惠', (tester) async {
    final response = AiRecognizeResponse(
      images: const [AiOcrImageInfo(index: 0, kind: 'order', ocrChars: 80)],
      drafts: [
        AiRecognizeDraft(
          type: 'expense',
          amountCents: 25341,
          originalAmountCents: 59900,
          discountCents: 34559,
          title: '毛绒翻领外套',
          category: '餐饮/奶茶',
          merchant: '淘宝',
          note: '毛绒翻领外套 落日橘 S\n商品总价 599 店铺优惠/平台优惠共 345.59 实付 253.41',
          occurredAt: DateTime(2026, 12, 18, 12, 30),
          imageIndexes: const [0],
        ),
      ],
      unassignedImageIndexes: const [],
    );
    final h = await _pumpAiApp(tester, demoImages: const [1], response: response);
    expect(find.byKey(const ValueKey('home-ai-button')), findsOneWidget);
    expect(find.byKey(const ValueKey('home-manual-button')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('home-ai-button')));
    await _waitAddBill(tester);
    expect(find.textContaining('原价 ¥599.00 · 已优惠 ¥345.59'), findsOneWidget);
    await _tapAddBillSave(tester);
    final bill = (await h.db.select(h.db.bills).get()).single;
    expect(bill.amount, 25341);
    expect(bill.originalAmount, 59900);
    expect(bill.discountAmount, 34559);

    // AI 保存后点「跳转」回到首页对应账单位置并高亮，不再打开账单详情。
    await _pumpUntil(tester, () => find.text('跳转').evaluate().isNotEmpty);
    expect(find.textContaining('记好了 1 笔'), findsOneWidget);
    await tester.tap(find.text('跳转'));
    await tester.pumpAndSettle();
    expect(find.byType(BillDetailPage), findsNothing);
    expect(find.byType(HomePage), findsOneWidget);
    final cardFinder = find.byKey(ValueKey('bill-${bill.id}'));
    expect(cardFinder, findsOneWidget);
    final card = tester.widget<BillCard>(cardFinder);
    expect(card.selected, isTrue);
    expect(card.item.bill.id, bill.id);
  });

  testWidgets('AI 认出已退款：确认页显示净支出，保存时自动记上退款', (tester) async {
    final h = await _pumpAiApp(
      tester,
      demoImages: const [1],
      response: AiRecognizeResponse(
        images: const [AiOcrImageInfo(index: 0, kind: 'order', ocrChars: 80)],
        drafts: [
          AiRecognizeDraft(
            type: 'expense',
            amountCents: 8800,
            refundedCents: 3000,
            refundedAt: DateTime(2026, 12, 19, 9),
            title: '毛绒拖鞋',
            category: '餐饮/奶茶',
            occurredAt: DateTime(2026, 12, 18, 12, 30),
            imageIndexes: const [0],
          ),
        ],
        unassignedImageIndexes: const [],
      ),
    );
    await tester.tap(find.byKey(const ValueKey('home-ai-button')));
    await _waitAddBill(tester);
    expect(find.text('已退款 ¥30.00 · 净支出 ¥58.00'), findsOneWidget);
    // 可以改，不能超过实付。
    await tester.tap(find.byKey(const ValueKey('refunded-chip')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('refunded-field')), '88.01');
    await tester.tap(find.byKey(const ValueKey('refunded-ok')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('refunded-field')), findsOneWidget);
    await tester.enterText(find.byKey(const ValueKey('refunded-field')), '28');
    await tester.tap(find.byKey(const ValueKey('refunded-ok')));
    await tester.pumpAndSettle();
    await _tapAddBillSave(tester);
    final bill = (await h.db.select(h.db.bills).get()).single;
    expect(bill.amount, 8800);
    final refund = (await h.db.select(h.db.refunds).get()).single;
    expect(refund.billId, bill.id);
    expect(refund.amount, 2800);
    expect(refund.occurredAt, DateTime(2026, 12, 19, 9));
  });

  testWidgets('AI 多笔：已退款的那笔带着退款一起保存', (tester) async {
    AiRecognizeDraft d(int cents, int refunded, String title, int image) => AiRecognizeDraft(
          type: 'expense',
          amountCents: cents,
          refundedCents: refunded,
          title: title,
          category: '餐饮/奶茶',
          occurredAt: DateTime(2026, 12, 3, 10, image),
          imageIndexes: [image],
        );
    final h = await _pumpAiApp(
      tester,
      demoImages: const [1, 2],
      response: AiRecognizeResponse(
        images: const [
          AiOcrImageInfo(index: 0, kind: 'order', ocrChars: 30),
          AiOcrImageInfo(index: 1, kind: 'order', ocrChars: 30),
        ],
        drafts: [d(5000, 5000, '退掉的帽子', 0), d(1200, 0, '矿泉水', 1)],
        unassignedImageIndexes: const [],
      ),
    );
    await tester.tap(find.byKey(const ValueKey('home-ai-button')));
    await _waitReview(tester);
    await tester.pumpAndSettle();
    expect(find.textContaining('已退 ¥50.00'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('ai-save-button')));
    await _pumpUntil(tester, () => find.byType(AiImportPage).evaluate().isEmpty);
    final bills = await h.db.select(h.db.bills).get();
    expect(bills, hasLength(2));
    final refund = (await h.db.select(h.db.refunds).get()).single;
    expect(refund.amount, 5000);
    expect(bills.firstWhere((b) => b.id == refund.billId).title, '退掉的帽子');
  });

  AiRecognizeResponse shots(List<List<int>> imagesOf) => AiRecognizeResponse(
        images: [
          for (var i = 0; i < imagesOf.expand((e) => e).toSet().length; i++)
            AiOcrImageInfo(index: i, kind: 'order', ocrChars: 30),
        ],
        drafts: [
          for (final (i, images) in imagesOf.indexed)
            AiRecognizeDraft(
              type: 'expense',
              amountCents: 1000 + i,
              title: '第 $i 笔',
              category: '餐饮/奶茶',
              occurredAt: DateTime(2026, 12, 3, 10, i),
              imageIndexes: images,
            ),
        ],
        unassignedImageIndexes: const [],
      );
  final trashCheck = find.byKey(const ValueKey('trash-originals'));

  testWidgets('相册原图：默认不勾就不动；单笔勾了保存后移走，去掉的图和不知道是哪张的不算', (tester) async {
    final gallery = _FakeGallery([11, 0, 13]);
    final h = await _pumpAiApp(tester, demoImages: const [1, 2, 3], gallery: gallery, response: shots([[0, 1, 2]]));
    await tester.tap(find.byKey(const ValueKey('home-ai-button')));
    await _waitAddBill(tester);
    await _ensureAiVisible(tester, trashCheck);
    expect(find.text('保存后把这 2 张截图移到相册回收站'), findsOneWidget);
    expect(tester.widget<CheckRow>(trashCheck).value, isFalse);
    await _tapAddBillSave(tester);
    expect(gallery.trashed, isEmpty);
    expect(h.picker.pickCalls, 0);

    await _pumpUntil(tester, () => find.byKey(const ValueKey('home-ai-button')).evaluate().isNotEmpty);
    await tester.pumpAndSettle();
    h.api.response = shots([[0, 1, 2]]);
    await tester.tap(find.byKey(const ValueKey('home-ai-button')));
    await _waitAddBill(tester);
    await _ensureAiVisible(tester, trashCheck);
    await tester.tap(trashCheck);
    await tester.pumpAndSettle();
    await _tapAddBillSave(tester);
    await _settle(tester);
    expect(gallery.trashed, [
      [11, 13],
    ]);
  });

  testWidgets('相册原图：多笔时默认勾好；重复没存的那笔的图留着；没移成会说', (tester) async {
    final gallery = _FakeGallery([11, 12, 13])..error = PlatformException(code: 'pick_failed');
    final h = await _pumpAiApp(
      tester,
      demoImages: const [1, 2, 3],
      gallery: gallery,
      response: shots([[0], [1], [2]]),
      prepare: (db, _) => _addBill(
        db,
        merchant: '',
        title: '第 2 笔',
        cents: 1002,
        categoryName: '奶茶',
        accountName: '微信支付',
        occurredAt: DateTime(2026, 12, 3, 10, 2),
      ),
    );
    await TrashOriginals.setByDefault(h.container.read(sharedPreferencesProvider), true);
    await tester.tap(find.byKey(const ValueKey('home-ai-button')));
    await _waitReview(tester);
    await _pumpUntil(tester, () => h.container.read(aiJobsProvider).single.drafts!.last.skip);
    await tester.pumpAndSettle();
    expect([for (final o in h.container.read(aiJobsProvider).single.originals) o?.id], [11, 12, 13], reason: '存成草稿后文件名变了，编号还在');
    expect(find.text('记下后把这 2 张截图移到相册回收站'), findsOneWidget);
    expect(tester.widget<CheckRow>(trashCheck).value, isTrue);
    await tester.tap(find.byKey(const ValueKey('ai-save-button')));
    await _pumpUntil(tester, () => find.byType(AiImportPage).evaluate().isEmpty);
    await _pumpUntil(tester, () => find.textContaining('没能移到回收站').evaluate().isNotEmpty);
    expect(gallery.trashed, [
      [11, 12],
    ]);
    expect(await h.db.select(h.db.bills).get(), hasLength(3));
  });

  testWidgets('单笔记好后头一次删截图：识别页关掉了才问，点了去打开就删', (tester) async {
    final gallery = _FakeGallery([11])..silent = SilentTrash.off;
    final h = await _pumpAiApp(tester, demoImages: const [1], gallery: gallery, response: shots([[0]]));
    await TrashOriginals.setByDefault(h.container.read(sharedPreferencesProvider), true);
    await tester.tap(find.byKey(const ValueKey('home-ai-button')));
    await _waitAddBill(tester);
    await _tapAddBillSave(tester);
    final go = find.byKey(const ValueKey('silent-trash-go'));
    await _pumpUntil(tester, () => go.evaluate().isNotEmpty);
    await tester.pumpAndSettle();
    expect(find.byType(AiImportPage), findsNothing);
    await tester.tap(go);
    await _pumpUntil(tester, () => gallery.trashed.isNotEmpty);
    await tester.pumpAndSettle();
    expect(go, findsNothing);
    expect(gallery.trashed, [
      [11],
    ]);
  });

  testWidgets('相册原图：不知道是相册里哪一张时没有这个选项', (tester) async {
    await _pumpAiApp(tester, demoImages: const [1, 2], gallery: _FakeGallery([0, 0]), response: shots([[0], [1]]));
    await tester.tap(find.byKey(const ValueKey('home-ai-button')));
    await _waitReview(tester);
    await tester.pumpAndSettle();
    expect(trashCheck, findsNothing);
  });

  test('相册编号从文件名里读，只认自己写的那种', () {
    final picked = GalleryService.originalOf('/c/share_1_0_m123.png')!;
    expect((picked.id, picked.shot, picked.also.length), (123, false, 0));
    final shot = GalleryService.originalOf('/c/share_1_0_s43-42.png')!;
    expect((shot.id, shot.shot), (43, true));
    expect(shot.also, [42]);
    for (final o in [picked, shot]) {
      final back = OriginalImage.fromJson(o.toJson())!;
      expect((back.id, back.shot, back.also.join()), (o.id, o.shot, o.also.join()));
    }
    expect(GalleryService.originalOf('/c_m9/share_1_0.png'), isNull);
    expect(GalleryService.originalOf('/c/0.png'), isNull);
  });

  testWidgets('头一次删截图时说清楚、带去开权限，之后不再问', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final gallery = _FakeGallery(const [])..silent = SilentTrash.off;
    final navigator = GlobalKey<NavigatorState>();
    await tester.pumpWidget(MaterialApp(theme: buildAppTheme(appThemes.first), navigatorKey: navigator, home: const Scaffold()));
    final first = trashOriginals(gallery, navigator.currentState!, prefs, [43, 42]);
    await tester.pumpAndSettle();
    expect(gallery.trashed, isEmpty, reason: '说清楚之前不动');
    await tester.tap(find.byKey(const ValueKey('silent-trash-go')));
    await tester.pumpAndSettle();
    await first;
    expect(gallery.silent, SilentTrash.on);
    gallery.silent = SilentTrash.off;
    await trashOriginals(gallery, navigator.currentState!, prefs, [44]);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('silent-trash-go')), findsNothing);
    expect(gallery.trashed, [
      [43, 42],
      [44],
    ]);
  });

  test('系统截图默认移走，连同被长图替掉的那张；自己选的图不会顺带移走', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    const all = [OriginalImage(11), OriginalImage(43, shot: true, also: [42])];
    expect(TrashOriginals.pick(prefs, all, null), {43, 42});
    expect(TrashOriginals.row(prefs, all, null), (on: true, count: 2));
    expect(TrashOriginals.pick(prefs, all, true), {11, 43, 42});
    expect(TrashOriginals.pick(prefs, all, false), isEmpty);
    expect(TrashOriginals.row(prefs, all, false), (on: false, count: 3));
    await TrashOriginals.setShotsByDefault(prefs, false);
    expect(TrashOriginals.pick(prefs, all, null), isEmpty);
    expect(TrashOriginals.row(prefs, const [], null), (on: false, count: 0));
  });

  test('旧服务端把退款拆成单独草稿：只有一笔消费时并回去，对不上的不动', () {
    AiRecognizeDraft d(String type, int cents, {int? of, List<int> images = const []}) =>
        AiRecognizeDraft(type: type, amountCents: cents, refundOf: of, imageIndexes: images);
    final one = foldSameOrderRefunds([
      d('expense', 5000, images: [0]),
      d('refund', 1000, of: 0, images: [1]),
      d('refund', 500, of: 0, images: [1]),
    ]).single;
    expect(one.amountCents, 5000);
    expect(one.refundedCents, 1500);
    expect(one.imageIndexes, [0, 1]);
    expect(foldSameOrderRefunds([d('expense', 5000), d('refund', 1000)]), hasLength(2));
    expect(foldSameOrderRefunds([d('expense', 5000), d('refund', 6000, of: 0)]), hasLength(2));
    expect(foldSameOrderRefunds([d('expense', 5000), d('expense', 1), d('refund', 10, of: 0)]), hasLength(3));
  });

  testWidgets('AI 保存后点「跳转」滚到首页对应账单位置并高亮', (tester) async {
    final now = DateTime.now();
    final target = DateTime(now.year, now.month, 3, 12, 5);
    final response = AiRecognizeResponse(
      images: const [AiOcrImageInfo(index: 0, kind: 'order', ocrChars: 30)],
      drafts: [
        AiRecognizeDraft(
          type: 'expense',
          amountCents: 1888,
          title: '目标定位账单',
          category: '餐饮/奶茶',
          merchant: '测试商户',
          occurredAt: target,
          imageIndexes: const [0],
        ),
      ],
      unassignedImageIndexes: const [],
    );
    final h = await _pumpAiApp(
      tester,
      demoImages: const [1],
      response: response,
      prepare: (db, paths) async {
        // 铺满列表，让目标账单落在首屏之外。
        for (var i = 0; i < 24; i++) {
          await _addBill(
            db,
            merchant: '填充账单$i',
            cents: 100 + i,
            categoryName: '奶茶',
            accountName: '微信支付',
            occurredAt: DateTime(now.year, now.month, 10 + (i % 10), 12, i),
          );
        }
      },
    );

    await tester.tap(find.byKey(const ValueKey('home-ai-button')));
    await _saveInAddBill(tester);
    await _pumpUntil(tester, () => find.textContaining('记好了 1 笔').evaluate().isNotEmpty);
    final bills = await tester.runAsync(() => h.db.select(h.db.bills).get());
    final targetBill = bills!.singleWhere((b) => b.title == '目标定位账单');
    expect(find.byKey(ValueKey('bill-${targetBill.id}')), findsNothing);

    await tester.tap(find.text('跳转'));
    await tester.pumpAndSettle();
    expect(find.byType(BillDetailPage), findsNothing);
    expect(find.byType(HomePage), findsOneWidget);
    final cardFinder = find.byKey(ValueKey('bill-${targetBill.id}'));
    expect(cardFinder, findsOneWidget);
    expect(tester.widget<BillCard>(cardFinder).selected, isTrue);
    final rect = tester.getRect(cardFinder);
    final screenHeight = tester.view.physicalSize.height / tester.view.devicePixelRatio;
    expect(rect.top, greaterThanOrEqualTo(0));
    expect(rect.top, lessThan(screenHeight));
  });

  testWidgets('AI 只识别出 1 条账单时直接走记一笔界面，优惠一起带上', (tester) async {
    final response = AiRecognizeResponse(
      images: const [AiOcrImageInfo(index: 0, kind: 'order', ocrChars: 80)],
      drafts: [
        AiRecognizeDraft(
          type: 'expense',
          amountCents: 25341,
          originalAmountCents: 59900,
          discountCents: 34559,
          title: '毛绒翻领外套',
          category: '餐饮/奶茶',
          merchant: '淘宝',
          note: '外套 实付 253.41',
          imageIndexes: const [0],
        ),
      ],
      unassignedImageIndexes: const [],
    );
    final h = await _pumpAiApp(tester, demoImages: const [1], response: response);
    await tester.tap(find.byKey(const ValueKey('home-ai-button')));
    await _waitAddBill(tester);
    expect(find.textContaining('原价 ¥599.00 · 已优惠 ¥345.59'), findsOneWidget);
    final drafts = AiDraftStore(h.store.rootDir);
    await _pumpUntil(tester, () => drafts.readAll().any((d) => d.json['drafts'] != null));
    final before = drafts.readAll().single;
    await _tapAddBillSave(tester);
    await _pumpUntil(tester, () => find.textContaining('记好了 1 笔').evaluate().isNotEmpty);
    await tester.pumpAndSettle();
    final bill = (await h.db.select(h.db.bills).get()).single;
    expect(bill.amount, 25341);
    expect(bill.originalAmount, 59900);
    expect(bill.discountAmount, 34559);

    // 记完没来得及清掉草稿就被关了：重开后这条不再待核对。
    await tester.runAsync(() async {
      await drafts.keepImages(before.key, [h.imagePaths.first]);
      drafts.write(before.key, before.json);
      final again = ProviderContainer(
        overrides: [
          appDatabaseProvider.overrideWithValue(h.db),
          mediaStoreProvider.overrideWithValue(h.store),
        ],
      );
      await again.read(aiJobsProvider.notifier).restored;
      expect(again.read(aiJobsProvider), isEmpty);
      again.dispose();
    });
    expect(drafts.readAll(), isEmpty);
  });

  AiRecognizeDraft draft(int cents, String title, List<int> images, {String? category = '餐饮/奶茶'}) => AiRecognizeDraft(
        type: 'expense',
        amountCents: cents,
        title: title,
        category: category,
        occurredAt: DateTime(2026, 12, 3, 10, cents % 60),
        imageIndexes: images,
      );
  AiRecognizeResponse twoImages(List<AiRecognizeDraft> drafts) => AiRecognizeResponse(
        images: const [
          AiOcrImageInfo(index: 0, kind: 'payment', ocrChars: 30),
          AiOcrImageInfo(index: 1, kind: 'order', ocrChars: 30),
        ],
        drafts: drafts,
        unassignedImageIndexes: const [],
      );

  testWidgets('AI 误拆成两笔：点「合成一笔」重新识别，直接进确认页', (tester) async {
    final h = await _pumpAiApp(
      tester,
      demoImages: const [1, 2],
      response: twoImages([draft(2350, '多肉葡萄', const [0]), draft(2600, '多肉葡萄原价', const [1])]),
    );
    await tester.tap(find.byKey(const ValueKey('home-ai-button')));
    await _waitReview(tester);
    await tester.pumpAndSettle();
    expect(find.text('核对 2 笔'), findsOneWidget);

    h.api.response = twoImages([draft(2350, '多肉葡萄', const [0, 1])]);
    await _tapOn(tester, 'review-menu');
    await tester.tap(_k('review-menu-one'));
    await _waitAddBill(tester);
    expect(h.api.lastContext!['mode'], 'single');
    expect(find.byKey(const ValueKey('add-bill-split')), findsNothing, reason: '已经改判过，不再来回切');
    await _tapAddBillSave(tester);
    expect((await h.db.select(h.db.bills).get()).single.amount, 2350);
  });

  testWidgets('AI 误合成一笔：点「拆成多笔」按多笔重新识别，不会留下账单', (tester) async {
    final h = await _pumpAiApp(
      tester,
      demoImages: const [1, 2],
      response: twoImages([draft(2350, '多肉葡萄', const [0, 1])]),
    );
    await tester.tap(find.byKey(const ValueKey('home-ai-button')));
    await _waitAddBill(tester);
    h.api.response = twoImages([draft(2350, '多肉葡萄', const [0]), draft(900, '地铁', const [1])]);
    await tester.tap(find.byKey(const ValueKey('add-bill-split')));
    await _waitReview(tester);
    await tester.pumpAndSettle();
    expect(h.api.lastContext!['mode'], 'batch');
    expect(await h.db.select(h.db.bills).get(), isEmpty);
    await tester.tap(find.byKey(const ValueKey('ai-save-button')));
    await _pumpUntil(tester, () => find.textContaining('记好了 2 笔').evaluate().isNotEmpty);
    expect((await h.db.select(h.db.bills).get()).map((b) => b.amount).toSet(), {2350, 900});
  });

  testWidgets('确认页只显示结果：分类网格、键盘、更多默认收起，点了才展开', (tester) async {
    final h = await _pumpAiApp(
      tester,
      demoImages: const [1],
      response: AiRecognizeResponse(
        images: const [AiOcrImageInfo(index: 0, kind: 'order', ocrChars: 30)],
        drafts: [draft(2350, '多肉葡萄', const [0], category: '餐饮/奶茶')],
        unassignedImageIndexes: const [],
      ),
    );
    await tester.tap(find.byKey(const ValueKey('home-ai-button')));
    await _waitAddBill(tester);
    expect(find.text('餐饮 / 奶茶'), findsOneWidget);
    expect(find.byType(CategoryGridPicker), findsNothing);
    expect(find.byKey(const ValueKey('add-bill-confirm')), findsOneWidget);
    expect(find.byKey(const ValueKey('reimburse-editor-entry')), findsNothing);
    expect(find.byKey(const ValueKey('add-bill-split')), findsNothing, reason: '只有一张图没什么可拆');

    // 手滑点到「收入」「退款」：没选分类时不说要记住哪个；点回「支出」，AI 认出的分类还在。
    await tester.tap(find.text('收入'));
    await tester.pumpAndSettle();
    expect(find.text('餐饮 / 奶茶'), findsNothing);
    expect(find.textContaining('月薪 ·'), findsNothing);
    await tester.tap(find.text('支出').first);
    await tester.pumpAndSettle();
    expect(find.text('餐饮 / 奶茶'), findsOneWidget);
    await tester.tap(find.text('退款').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('支出').first);
    await tester.pumpAndSettle();
    expect(find.text('餐饮 / 奶茶'), findsOneWidget);
    expect(find.byType(CategoryGridPicker), findsNothing);

    await tester.ensureVisible(find.byKey(const ValueKey('add-bill-more-toggle')));
    await tester.tap(find.byKey(const ValueKey('add-bill-more-toggle')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('reimburse-editor-entry')), findsOneWidget);
    expect(find.byKey(const ValueKey('add-bill-discount-button')), findsOneWidget);
    expect(find.byKey(const ValueKey('recurring-toggle')), findsOneWidget);

    await tester.ensureVisible(find.byKey(const ValueKey('add-bill-category-change')));
    await tester.tap(find.byKey(const ValueKey('add-bill-category-change')));
    await tester.pumpAndSettle();
    expect(find.byType(CategoryGridPicker), findsOneWidget);

    // 「记住这家店」默认不勾，这次勾上才会记住。
    expect(find.textContaining('记住「'), findsOneWidget);
    expect(find.byIcon(Icons.check_box_rounded), findsNothing);
    await tester.tap(find.byKey(const ValueKey('add-bill-remember')));
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.check_box_rounded), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('add-bill-confirm')));
    await _pumpUntil(tester, () => find.byType(AddBillPage).evaluate().isEmpty);
    await _settle(tester);
    final memory = (await h.db.select(h.db.aiMemories).get()).single;
    expect(memory.valueJson, contains('餐饮/奶茶'));
    expect(await h.db.select(h.db.aiBillDrafts).get(), hasLength(1));
    final bill = (await h.db.select(h.db.bills).get()).single;
    final cat = (await h.db.select(h.db.categories).get()).firstWhere((c) => c.id == bill.categoryId);
    expect(cat.name, '奶茶');
  });

  testWidgets('AI 没认出分类：确认页直接展开网格，选了才能保存', (tester) async {
    final h = await _pumpAiApp(
      tester,
      demoImages: const [1],
      response: AiRecognizeResponse(
        images: const [AiOcrImageInfo(index: 0, kind: 'order', ocrChars: 30)],
        drafts: [draft(2350, '看不懂的东西', const [0], category: null)],
        unassignedImageIndexes: const [],
      ),
    );
    await tester.tap(find.byKey(const ValueKey('home-ai-button')));
    await _waitAddBill(tester);
    expect(find.byType(CategoryGridPicker), findsOneWidget);
    // 不替用户猜分类：没选之前不能保存。
    expect(find.text('先选一个分类'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('add-bill-confirm')));
    await tester.pumpAndSettle();
    expect(find.byType(AddBillPage), findsOneWidget);
    expect(await h.db.select(h.db.bills).get(), isEmpty);

    final cats = await h.db.select(h.db.categories).get();
    final traffic = cats.firstWhere((c) => c.name == '交通' && c.parentId == null);
    await tester.tap(find.text('交通'));
    await tester.pumpAndSettle();
    expect(find.text('记下这笔'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('add-bill-confirm')));
    await _pumpUntil(tester, () => find.byType(AddBillPage).evaluate().isEmpty);
    expect((await h.db.select(h.db.bills).get()).single.categoryId, traffic.id);
  });

  testWidgets('AI 设置：备注档位、我的要求、记忆开关点了就存；记住的店可以忘掉；渠道是单独一页', (tester) async {
    final h = await _pumpAiApp(
      tester,
      prepare: (db, _) async {
        final ledger = (await db.select(db.ledgers).get()).first;
        final repo = AiPreferencesRepository(db);
        for (var i = 0; i < 7; i++) {
          await repo.learnFromSavedBill(
            ledgerId: ledger.id,
            owner: '',
            merchant: '小店$i',
            title: '',
            note: '',
            categoryPath: '餐饮/奶茶',
          );
        }
      },
    );
    unawaited(h.container.read(appRouterProvider).push(AppRoutes.settingsAi));
    await _settle(tester);
    expect(find.text('备注写多细'), findsOneWidget);
    expect(find.text('AI 记住的事'), findsOneWidget);
    expect(find.text('默认关注点'), findsNothing);
    expect(find.byKey(const ValueKey('ai-channel-mode')), findsNothing);

    await tester.tap(find.text('详细'));
    await _settle(tester);
    expect((await h.db.select(h.db.aiProfiles).get()).single.level, 'detailed');

    // 我的要求：自己写一段，保存后每次识别都带上。
    await tester.tap(find.byKey(const ValueKey('ai-prompt-edit')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('ai-prompt-field')), '标题里带上口味');
    await tester.tap(find.byKey(const ValueKey('ai-prompt-save')));
    await _settle(tester);
    expect(find.text('标题里带上口味'), findsOneWidget);
    expect((await h.db.select(h.db.aiProfiles).get()).single.customFocus, '标题里带上口味');

    final list = find.byType(Scrollable).last;
    await tester.scrollUntilVisible(find.byKey(const ValueKey('ai-memory-show-all')), 200, scrollable: list);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('ai-memory-show-all')));
    await tester.pumpAndSettle();
    expect(find.text('收起', skipOffstage: false), findsOneWidget);
    await tester.tap(find.byTooltip('忘掉').first);
    await _settle(tester);
    expect((await h.db.select(h.db.aiMemories).get()).where((m) => m.deletedAt == null).length, 6);

    // 关掉记忆：店还在库里，但列表说明已暂停，不再发给 AI。
    await tester.scrollUntilVisible(find.byKey(const ValueKey('ai-memory-switch')), -200, scrollable: list);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('ai-memory-switch')));
    await _settle(tester);
    expect((await h.db.select(h.db.aiProfiles).get()).single.autoLearn, isFalse);
    expect(find.byKey(const ValueKey('ai-reflect-switch')), findsNothing);
    await tester.scrollUntilVisible(find.textContaining('另有 6 条'), 200, scrollable: list);

    // 渠道对所有账本生效，单独一页，不在这本账的设置里。
    unawaited(h.container.read(appRouterProvider).push(AppRoutes.settingsAiChannel));
    await _settle(tester);
    expect(find.byKey(const ValueKey('ai-channel-mode')), findsOneWidget);
  });

  test('AI 优惠规整：原价/优惠/实付任意缺失时补齐，收入与矛盾值清空', () {
    expect(normalizeAiDiscount(type: 'expense', amountCents: 25341, originalCents: 59900, discountCents: 34559), (originalCents: 59900, discountCents: 34559));
    expect(normalizeAiDiscount(type: 'expense', amountCents: 25341, originalCents: 59900, discountCents: 0), (originalCents: 59900, discountCents: 34559));
    expect(normalizeAiDiscount(type: 'expense', amountCents: 10000, originalCents: 0, discountCents: 2000), (originalCents: 12000, discountCents: 2000));
    expect(normalizeAiDiscount(type: 'expense', amountCents: 10000, originalCents: 5000, discountCents: 100), (originalCents: 0, discountCents: 0));
    expect(normalizeAiDiscount(type: 'income', amountCents: 10000, originalCents: 12000, discountCents: 2000), (originalCents: 0, discountCents: 0));
  });
}
