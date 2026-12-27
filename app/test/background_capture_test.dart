// 悬浮团子点对勾：人不离开原来的应用，后台识别，进度告诉团子，点开确认完送回去。
import 'dart:async';
import 'dart:io';

import 'package:chengtuan_ledger/ai/ai_import_api.dart';
import 'package:chengtuan_ledger/ai/ai_import_job.dart';
import 'package:chengtuan_ledger/ai/ai_import_models.dart';
import 'package:chengtuan_ledger/ai/local_ocr_service.dart';
import 'package:chengtuan_ledger/ai/ai_providers.dart';
import 'package:chengtuan_ledger/ai/ai_server.dart';
import 'package:chengtuan_ledger/app.dart';
import 'package:chengtuan_ledger/core/services/screenshot_capture_service.dart';
import 'package:chengtuan_ledger/core/theme/theme_controller.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_storage.dart' show aiDraftsFolder;
import 'package:chengtuan_ledger/data/media/media_store.dart';
import 'package:chengtuan_ledger/data/providers.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
import 'package:chengtuan_ledger/features/ai_import/ai_import_page.dart';
import 'package:chengtuan_ledger/features/ai_import/background_capture.dart';
import 'package:chengtuan_ledger/sync/sync_providers.dart';
import 'package:chengtuan_ledger/ai/ai_trial.dart';
import 'package:drift/native.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show AppLifecycleState, Size, SizedBox, ValueKey;
import 'package:shared_preferences/shared_preferences.dart';

import 'test_fonts.dart';

class _Api implements AiImportApi {
  Completer<AiRecognizeResponse> answer = Completer()..future.ignore();

  int calls = 0;

  @override
  Future<AiRecognizeResponse> recognize({
    required Map<String, dynamic> context,
    required List<AiUploadImage> images,
    void Function(int uploadedImages, int totalImages)? onProgress,
    bool Function()? isCancelled,
  }) {
    calls++;
    return answer.future;
  }

  @override
  void close() {}
}

class _Factory implements AiImportApiFactory {
  _Factory(this.api);
  final _Api api;
  @override
  AiImportApi create({required String baseUrl, required String token}) => api;
}

AiRecognizeResponse _response(List<Map<String, dynamic>> drafts) =>
    AiRecognizeResponse.fromJson({'drafts': drafts, 'unassigned_image_indexes': <int>[]});

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel(ScreenshotCaptureService.channelName);
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  late Directory tmp;
  late AppDatabase db;
  late _Api api;
  late ProviderContainer container;
  late ProviderContainer Function() makeContainer;
  List<List<String>>? groups;
  late List<String> pending;
  late bool submitted;
  String? opened;
  final reports = <Map<Object?, Object?>>[];
  final returned = <Object?>[];

  Future<void> boot({bool consent = true}) async {
    SharedPreferences.setMockInitialValues({if (consent) AiServer.trialAllowedKey: true});
    final prefs = await SharedPreferences.getInstance();
    tmp = await Directory.systemTemp.createTemp('bg_capture');
    final store = MediaStore(Directory('${tmp.path}/support'));
    await store.ensureDirectories();
    db = AppDatabase(NativeDatabase.memory(), deviceId: 'bg-capture');
    await seedIfNeeded(db, now: DateTime(2026, 12, 1));
    final shot = File('assets/demo/demo_1.png').copySync('${tmp.path}/cap_1.png');
    pending = [shot.path];
    groups = null;
    submitted = true;
    opened = null;
    api = _Api();
    reports.clear();
    returned.clear();
    messenger.setMockMethodCallHandler(channel, (call) async {
      switch (call.method) {
        case 'isCaptureSubmitted':
          return submitted;
        case 'consumePendingCapture':
          submitted = false;
          if (groups case final taken?) {
            groups = null;
            return taken;
          }
          return [...pending, ...(pending = const [])];
        case 'reportCapture':
          reports.add(call.arguments as Map<Object?, Object?>);
        case 'takeOpenCapture':
          final ticket = opened;
          opened = null;
          return ticket;
        case 'returnToPreviousApp':
          returned.add(call.arguments);
          return true;
      }
      return null;
    });
    makeContainer = () => ProviderContainer(
      overrides: [
        sharedPreferencesProvider.overrideWithValue(prefs),
        appDatabaseProvider.overrideWithValue(db),
        mediaStoreProvider.overrideWithValue(store),
        aiImportApiFactoryProvider.overrideWithValue(_Factory(api)),
        builtInServerUrlProvider.overrideWithValue('https://ledger.test'),
        trialDeviceProvider.overrideWithValue(() async => 'a' * 64),
      ],
    );
    container = makeContainer();
  }

  Future<void> shutdown() async {
    messenger.setMockMethodCallHandler(channel, null);
    container.dispose();
    await db.close();
    // 后台可能还在往里写草稿，删不干净就再删一次。
    for (var i = 0; tmp.existsSync(); i++) {
      try {
        await tmp.delete(recursive: true);
      } on FileSystemException {
        if (i == 20) rethrow;
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    }
  }

  Future<void> until(bool Function() done) async {
    for (var i = 0; i < 200 && !done(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(done(), isTrue, reason: '等超时了：$reports');
  }

  Future<void> signal(String method) => messenger.handlePlatformMessage(
    ScreenshotCaptureService.channelName,
    const StandardMethodCodec().encodeMethodCall(MethodCall(method)),
    (_) {},
  );

  test('团子上的字：一笔写金额和店名，几笔写笔数', () {
    AiDraftState d(int cents, {String merchant = '', String title = '', String type = 'expense'}) =>
        AiDraftState(type: type, amountCents: cents, merchant: merchant, title: title);
    expect(captureTitle([d(2350, merchant: '瑞幸咖啡', title: '拿铁')]), '¥23.50 瑞幸咖啡');
    expect(captureTitle([d(100, title: '停车')]), '¥1.00 停车');
    expect(captureTitle([d(100)]), '¥1.00');
    expect(captureTitle([d(100), d(200)]), '记好了 2 笔');
    expect(captureTitle(const []), isNull);
    expect(captureTitle([d(0, merchant: '团子面馆')]), isNull, reason: '没金额要点开填');
    expect(parseCaptureTicket(captureTicket('a#b', 12)), (ledgerId: 'a#b', jobId: 12));
    expect(parseCaptureTicket(''), isNull);
  });

  group('没有界面时', () {
    late BackgroundCapture capture;

    Future<void> run({bool consent = true}) async {
      await boot(consent: consent);
      capture = BackgroundCapture(ledger: () => (id: 'one', container: container));
      addTearDown(() async {
        capture.dispose();
        await shutdown();
      });
    }

    test('刚被拉起来也会自己去取截图，识别好了报金额和店名', () async {
      await run();
      capture.start();
      await until(() => reports.isNotEmpty);
      expect(reports.single['state'], 'working');
      api.answer.complete(_response([
        {'type': 'expense', 'amount_cents': 2350, 'merchant': '瑞幸咖啡', 'title': '拿铁', 'image_indexes': [0]},
      ]));
      await until(() => reports.length == 2);
      expect(reports.last, {'state': 'ready', 'title': '¥23.50 瑞幸咖啡', 'ticket': 'one#1'});
      expect(container.read(aiJobsProvider).single.status, AiJobStatus.ready);
    });

    test('已经在运行时，收到通知再取', () async {
      await run();
      submitted = false;
      capture.start();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(reports, isEmpty);
      submitted = true;
      await signal('onCaptureSubmitted');
      await until(() => reports.isNotEmpty);
      expect(reports.single['state'], 'working');
    });

    test('没认出来、没找到账单都让用户点开看', () async {
      await run();
      capture.start();
      await until(() => reports.isNotEmpty);
      api.answer.completeError(const AiImportException('坏了', code: 'server_error'));
      await until(() => reports.length == 2);
      expect((reports.last['state'], reports.last['title']), ('attention', '这次没认出来'));
      expect(reports.last['ticket'], 'one#1');
    });

    test('认出来了但没有金额：说清楚要点开填', () async {
      await run();
      capture.start();
      await until(() => reports.isNotEmpty);
      api.answer.complete(_response([
        {'type': 'expense', 'amount_cents': 0, 'merchant': '团子面馆', 'image_indexes': [0]},
      ]));
      await until(() => reports.length == 2);
      expect((reports.last['state'], reports.last['title']), ('attention', '没认出金额，点我填'));
    });

    test('识别到一半在 App 里丢弃了，团子收起来', () async {
      await run();
      capture.start();
      await until(() => reports.isNotEmpty);
      container.read(aiJobsProvider.notifier).remove(1);
      await until(() => reports.length == 2);
      expect(reports.last['state'], 'none');
    });

    for (final cancel in [true, false]) {
      test('团子归最后一次截图：旧任务${cancel ? '取消' : '做完'}不能改它', () async {
        await run();
        capture.start();
        await until(() => api.calls == 1);
        pending = [File('assets/demo/demo_2.png').copySync('${tmp.path}/cap_2.png').path];
        submitted = true;
        await capture.check();
        await until(() => reports.isNotEmpty && reports.last['ticket'] == 'one#2' && api.calls == 2);
        final before = reports.length;
        final jobs = container.read(aiJobsProvider.notifier);
        if (cancel) {
          jobs.remove(1);
          await Future<void>.delayed(const Duration(milliseconds: 100));
          expect(reports.sublist(before), isEmpty);
          expect(jobs.byId(2)?.active, isTrue);
        }
        api.answer.complete(_response([
          {'type': 'expense', 'amount_cents': 2350, 'merchant': '橙子水果店', 'image_indexes': [0]},
        ]));
        await until(() => reports.last['state'] == 'ready');
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect([for (final r in reports.sublist(before)) (r['state'], r['ticket'])], [('ready', 'one#2')]);
      });
    }

    test('还没同意用 AI：不发送，截图留着等用户点开', () async {
      await run(consent: false);
      capture.start();
      await until(() => reports.isNotEmpty);
      expect(reports.single['state'], 'attention');
      expect(reports.single['title'], contains('同意'));
      expect(pending, hasLength(1));
      expect(container.read(aiJobsProvider), isEmpty);
    });

    Future<List<AiJob>> reopen() async {
      container.dispose();
      container = makeContainer();
      container.read(aiJobsProvider);
      await container.read(aiJobsProvider.notifier).restored;
      return container.read(aiJobsProvider);
    }

    test('识别失败后关掉 App：截图还在，能接着重试', () async {
      await run();
      capture.start();
      await until(() => reports.isNotEmpty);
      api.answer.completeError(const AiImportException('断网', code: 'timeout'));
      await until(() => reports.length == 2);
      // 原生那边的缓存文件会被系统清掉。
      File('${tmp.path}/cap_1.png').deleteSync();

      final job = (await reopen()).single;
      expect(job.status, AiJobStatus.failed);
      expect(File(job.imagePaths.single).existsSync(), isTrue);

      api.answer = Completer()..future.ignore();
      container.read(aiJobsProvider.notifier).retry(job.id);
      api.answer.complete(_response([
        {'type': 'expense', 'amount_cents': 2350, 'image_indexes': [0]},
      ]));
      await until(() => container.read(aiJobsProvider).single.status == AiJobStatus.ready);
    });

    test('识别到一半进程被杀：下次打开还在', () async {
      await run();
      capture.start();
      await until(() => api.calls == 1);

      final job = (await reopen()).single;
      expect(job.status, AiJobStatus.failed);
      expect(File(job.imagePaths.single).existsSync(), isTrue);
    });

    test('说明没写成：不说截图留着了，腾出空间后重试能存好', () async {
      await run();
      final jobs = container.read(aiJobsProvider.notifier);
      // 读回旧草稿时会清掉没存完的目录，等它做完再设障碍。
      await jobs.restored;
      final id = jobs.start(List.of(pending), hold: true);
      final job = jobs.byId(id)!;
      // 图能复制进去，写说明这一步失败。
      final block = Directory(
        '${tmp.path}/support/$aiDraftsFolder/${job.createdAt.microsecondsSinceEpoch}/draft.json.tmp',
      )..createSync(recursive: true);
      await until(() => job.errorMessage.contains('没能保存'));
      expect(job.stored, isFalse);
      expect(job.errorMessage, isNot(contains('留着了')));

      // 还是存不下时识别失败，提示里也要说。
      jobs.retry(id);
      await until(() => api.calls == 1);
      api.answer.completeError(const AiImportException('断网', code: 'timeout'));
      await until(() => job.status == AiJobStatus.failed);
      expect(job.errorMessage, contains('没能保存'));

      block.deleteSync();
      api.answer = Completer()..future.ignore();
      jobs.retry(id);
      await until(() => job.stored);
      expect((await reopen()), hasLength(1));
    });

    test('丢弃的识别不会在下次打开时回来', () async {
      await run();
      capture.start();
      await until(() => api.calls == 1);
      container.read(aiJobsProvider.notifier).remove(1);
      expect(await reopen(), isEmpty);
    });

    test('积压的两次截屏分开记，不并成一笔', () async {
      await run();
      final second = File('assets/demo/demo_2.png').copySync('${tmp.path}/cap_2.png');
      groups = [pending, [second.path]];
      capture.start();
      await until(() => api.calls == 2);
      expect([for (final j in container.read(aiJobsProvider)) j.imagePaths.length], [1, 1]);
    });

    test('认字出错时直接报错，不把原图传出去', () async {
      LocalOcrService.debugAvailable = true;
      const ocr = MethodChannel('cn.rexding.chengtuan/ocr');
      messenger.setMockMethodCallHandler(ocr, (_) async => throw PlatformException(code: 'ocr_failed'));
      addTearDown(() {
        LocalOcrService.debugAvailable = false;
        messenger.setMockMethodCallHandler(ocr, null);
      });
      await run();
      capture.start();
      await until(() => reports.length == 2);
      final job = container.read(aiJobsProvider).single;
      expect((job.status, job.errorCode), (AiJobStatus.failed, 'ocr_failed'));
      expect(api.calls, 0);
    });
  });

  Future<void> Function() pumper(WidgetTester tester) => () async {
    for (var i = 0; i < 12; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump(const Duration(milliseconds: 100));
    }
  };

  testWidgets('第一次分享截图时没同意用 AI：图留在首页，随时能重试', (tester) async {
    await loadTestFonts();
    tester.view.physicalSize = const Size(780, 1688);
    tester.view.devicePixelRatio = 2.0;
    addTearDown(tester.view.reset);
    await tester.runAsync(() => boot(consent: false));
    submitted = false;
    final settle = pumper(tester);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);

    await tester.pumpWidget(UncontrolledProviderScope(container: container, child: const ChengtuanApp()));
    await settle();
    await tester.tap(find.text('取消'));
    await settle();

    expect(api.calls, 0);
    final job = container.read(aiJobsProvider).single;
    expect(File(job.imagePaths.single).existsSync(), isTrue);
    expect(find.byKey(ValueKey('ai-job-status-${job.id}')), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
    await tester.runAsync(shutdown);
  });

  testWidgets('无障碍被系统关掉：首页提示，点了去系统设置', (tester) async {
    await loadTestFonts();
    tester.view.physicalSize = const Size(780, 1688);
    tester.view.devicePixelRatio = 2.0;
    addTearDown(tester.view.reset);
    await tester.runAsync(boot);
    submitted = false;
    pending = [];
    final calls = <String>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      return switch (call.method) {
        'isCaptureEnabled' => true,
        'isAccessibilityEnabled' => false,
        'consumePendingCapture' => <Object?>[],
        _ => null,
      };
    });
    final settle = pumper(tester);

    await tester.pumpWidget(UncontrolledProviderScope(container: container, child: const ChengtuanApp()));
    await settle();
    await tester.tap(find.byKey(const ValueKey('home-capture-stopped')));
    await settle();
    expect(calls, contains('openAccessibilitySettings'));

    await tester.pumpWidget(const SizedBox());
    await tester.runAsync(shutdown);
  });

  testWidgets('点开那一笔直接到确认页，关掉就回到刚才的应用', (tester) async {
    await loadTestFonts();
    tester.view.physicalSize = const Size(780, 1688);
    tester.view.devicePixelRatio = 2.0;
    addTearDown(tester.view.reset);
    await tester.runAsync(boot);
    submitted = false;
    pending = [];
    Future<void> settle() async {
      for (var i = 0; i < 12; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump(const Duration(milliseconds: 100));
      }
    }

    // 后台拉起来的引擎：首页建好了，但没人在看，不去抢后台正要识别的截图。
    submitted = true;
    pending = ['${tmp.path}/cap_1.png'];
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pumpWidget(UncontrolledProviderScope(container: container, child: const ChengtuanApp()));
    await settle();
    expect(pending, hasLength(1));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await settle();
    expect(pending, hasLength(1));
    submitted = false;
    pending = [];
    final id = container.read(aiJobsProvider.notifier).start(['${tmp.path}/cap_1.png']);
    api.answer.complete(_response([
      {'type': 'expense', 'amount_cents': 100, 'title': '甲', 'image_indexes': [0]},
      {'type': 'expense', 'amount_cents': 200, 'title': '乙', 'image_indexes': <int>[]},
    ]));
    await settle();
    expect(find.byType(AiImportPage), findsNothing);

    opened = captureTicket(container.read(appDatabaseProvider).localId, id);
    await signal('onCaptureReady');
    await settle();
    expect(find.byType(AiImportPage), findsOneWidget);
    expect(returned, isEmpty);
    await tester.tap(find.byKey(const ValueKey('ai-close-button')));
    await settle();
    expect(returned, [null]);
    expect(find.byType(AiImportPage), findsNothing);

    await tester.pumpWidget(const SizedBox());
    await tester.runAsync(shutdown);
  });
}
