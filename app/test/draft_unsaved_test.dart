// 识别成功但草稿没写进手机：要让用户看到，之后自己再试，写成了提示就消失。
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:chengtuan_ledger/ai/ai_import_api.dart';
import 'package:chengtuan_ledger/ai/ai_import_job.dart';
import 'package:chengtuan_ledger/ai/ai_import_models.dart';
import 'package:chengtuan_ledger/ai/ai_providers.dart';
import 'package:chengtuan_ledger/ai/ai_server.dart';
import 'package:chengtuan_ledger/app.dart';
import 'package:chengtuan_ledger/core/theme/theme_controller.dart';
import 'package:chengtuan_ledger/core/widgets/svg_asset_cache.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/media/media_store.dart';
import 'package:chengtuan_ledger/data/providers.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';

import 'test_fonts.dart';

const _warning = '手机空间可能不够，这次识别的结果还没存下来。先核对记账，或腾出空间，别关掉 App。';

class _AnyServer extends Fake implements AiServer {
  @override
  bool get onTrial => false;
  @override
  Future<({String baseUrl, String token})> open() async => (baseUrl: '', token: '');
}

/// 每次都认出 [drafts] 这几笔。
class _Api implements AiImportApi, AiImportApiFactory {
  List<Map<String, dynamic>> drafts = [];

  @override
  AiImportApi create({required String baseUrl, required String token}) => this;

  @override
  Future<AiRecognizeResponse> recognize({
    required Map<String, dynamic> context,
    required List<AiUploadImage> images,
    void Function(int uploadedImages, int totalImages)? onProgress,
    bool Function()? isCancelled,
  }) async => AiRecognizeResponse.fromJson({'drafts': drafts, 'unassigned_image_indexes': <int>[]});

  @override
  void close() {}
}

Map<String, dynamic> _draft(String title, int cents) => {
  'type': 'expense',
  'amount_cents': cents,
  'title': title,
  'category': '餐饮/奶茶',
  'account': '微信支付',
  'occurred_at': '2026-12-18T19:42:00',
  'image_indexes': [0],
};

class _App {
  _App(this.tmp, this.db, this.media, this.prefs);

  final Directory tmp;
  final AppDatabase db;
  final MediaStore media;
  final SharedPreferences prefs;
  final api = _Api();
  late ProviderContainer container;

  Directory get drafts => Directory(p.join(media.rootDir.path, 'ai_drafts'));
  AiJobsController get jobs => container.read(aiJobsProvider.notifier);
  AiJob get job => container.read(aiJobsProvider).single;

  /// 打开 App；再调一次就是重启。
  Future<void> open(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    container = ProviderContainer(
      overrides: [
        sharedPreferencesProvider.overrideWithValue(prefs),
        appDatabaseProvider.overrideWithValue(db),
        mediaStoreProvider.overrideWithValue(media),
        aiServerProvider.overrideWithValue(_AnyServer()),
        aiImportApiFactoryProvider.overrideWithValue(api),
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

  /// 手机空间满：整个草稿目录都建不出来。
  File fill() => File(drafts.path)..createSync();

  /// 草稿说明写不进去（截图已经存好了）。
  Directory blockWrite() {
    final dir = drafts.listSync().whereType<Directory>().single;
    return Directory(p.join(dir.path, 'draft.json.tmp'))..createSync();
  }

  Future<void> recognize(WidgetTester tester, List<Map<String, dynamic>> result) async {
    api.drafts = result;
    final shot = File('assets/demo/demo_1.png').copySync(p.join(tmp.path, 'shot.png')).path;
    jobs.start([shot]);
    await until(tester, () => container.read(aiJobsProvider).firstOrNull?.status == AiJobStatus.ready);
  }

  static Future<void> until(WidgetTester tester, bool Function() done) async {
    for (var i = 0; i < 200 && !done(); i++) {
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

Future<_App> _app(WidgetTester tester) async {
  tester.view.physicalSize = const Size(780, 1688);
  tester.view.devicePixelRatio = 2;
  addTearDown(tester.view.reset);
  late _App app;
  await tester.runAsync(() async {
    SharedPreferences.setMockInitialValues({});
    final tmp = await Directory.systemTemp.createTemp('draft_unsaved_');
    final media = MediaStore(Directory('${tmp.path}/support'));
    await media.ensureDirectories();
    final db = AppDatabase(NativeDatabase.memory(), deviceId: 'unsaved');
    await seedIfNeeded(db, now: DateTime(2026, 12, 1));
    app = _App(tmp, db, media, await SharedPreferences.getInstance());
    addTearDown(() async {
      await db.close();
      await tmp.delete(recursive: true);
    });
    await loadTestFonts();
    await SvgAssetCache.preload();
  });
  await app.open(tester);
  return app;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('第一次没存下：首页和核对页提示，回到前台再试成功，重启还在', (tester) async {
    final app = await _app(tester);
    final full = app.fill();
    await app.recognize(tester, [_draft('橙子奶茶', 1200), _draft('团子饭团', 800)]);
    expect(find.text(_warning), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('ai-pending')));
    await _App.settle(tester);
    expect(find.text(_warning), findsOneWidget);

    full.deleteSync();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await _App.until(tester, () => find.text(_warning).evaluate().isEmpty);

    await app.open(tester);
    expect(app.job.drafts!.map((d) => d.title), ['橙子奶茶', '团子饭团']);
    expect(find.text(_warning), findsNothing);
  });

  testWidgets('打开核对页时也会再试一次', (tester) async {
    final app = await _app(tester);
    final full = app.fill();
    await app.recognize(tester, [_draft('橙子奶茶', 1200), _draft('团子饭团', 800)]);
    full.deleteSync();
    await tester.tap(find.byKey(const ValueKey('ai-pending')));
    await _App.until(tester, () => app.job.stored && find.text(_warning).evaluate().isEmpty);
    expect(app.drafts.listSync(recursive: true).map((f) => p.basename(f.path)), contains('draft.json'));
  });

  testWidgets('只认出一笔时，记一笔页面也提示', (tester) async {
    final app = await _app(tester);
    app.fill();
    await app.recognize(tester, [_draft('橙子奶茶', 1200)]);
    await tester.tap(find.byKey(const ValueKey('ai-pending')));
    await _App.settle(tester);
    expect(find.text(_warning), findsOneWidget);
  });

  testWidgets('存过以后某次改动写失败同样提示，下次写成功就消失', (tester) async {
    final app = await _app(tester);
    await app.recognize(tester, [_draft('橙子奶茶', 1200), _draft('团子饭团', 800)]);
    await _App.until(tester, () => app.job.stored);
    expect(find.text(_warning), findsNothing);

    final block = app.blockWrite();
    app.job.drafts!.first.title = '团子奶茶';
    app.jobs.notifyChanged(app.job.id);
    await _App.settle(tester);
    expect(find.text(_warning), findsOneWidget);

    block.deleteSync();
    app.jobs.notifyChanged(app.job.id);
    await _App.settle(tester);
    expect(find.text(_warning), findsNothing);

    await app.open(tester);
    expect(app.job.drafts!.first.title, '团子奶茶');
  });

  testWidgets('还没存下时加的图，再试时一起存上', (tester) async {
    final app = await _app(tester);
    final full = app.fill();
    await app.recognize(tester, [_draft('橙子奶茶', 1200), _draft('团子饭团', 800)]);
    await _App.until(tester, () => find.text(_warning).evaluate().isNotEmpty);
    final extra = File('assets/demo/demo_2.png').copySync(p.join(app.tmp.path, 'extra.png')).path;
    full.deleteSync();
    // 加图本身会触发再试，复制到一半又来一张。
    await tester.runAsync(() async {
      await app.jobs.addImages(app.job, [extra]);
      await app.jobs.addImages(app.job, [extra]);
    });
    await _App.until(tester, () => !app.job.draftUnsaved && app.job.stored);
    await app.open(tester);
    expect(app.job.imagePaths, hasLength(3));
    expect(app.job.imagePaths.every((path) => File(path).existsSync()), isTrue);
  });
}
