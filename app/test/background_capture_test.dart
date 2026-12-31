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
import 'package:chengtuan_ledger/core/services/gallery_service.dart';
import 'package:chengtuan_ledger/core/services/screenshot_capture_service.dart';
import 'package:chengtuan_ledger/core/theme/theme_controller.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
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
import 'package:material_ui/material_ui.dart' show AppLifecycleState, GlobalKey, MaterialApp, NavigatorState, Size, SizedBox, ValueKey;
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

/// 收本机认好的文字，不收图。
class _TextApi extends _Api implements AiTextRecognitionApi {
  final texts = <List<String>>[];

  @override
  bool get supportsTextRecognition => true;

  @override
  Future<AiRecognizeResponse> recognizeText({
    required Map<String, dynamic> context,
    required List<String> texts,
    bool Function()? isCancelled,
  }) {
    this.texts.add(texts);
    return answer.future;
  }
}

class _Factory implements AiImportApiFactory {
  _Factory(this.api);
  final _Api api;
  @override
  AiImportApi create({required String baseUrl, required String token}) => api;
}

class _Gallery extends GalleryService {
  final trashed = <List<int>>[];

  @override
  Future<bool> trash(List<int> ids) async {
    trashed.add(ids);
    return false;
  }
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
  String? confirming;
  final answers = <Map<Object?, Object?>>[];

  Future<void> boot({bool consent = true, _Api? using}) async {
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
    api = using ?? _Api();
    reports.clear();
    returned.clear();
    confirming = null;
    answers.clear();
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
        case 'takeConfirmCapture':
          final ticket = confirming;
          confirming = null;
          return ticket;
        case 'answerConfirm':
          answers.add(call.arguments as Map<Object?, Object?>);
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
    expect(captureTitle([d(100), d(200)]), '认出 2 笔');
    expect(captureTitle(const []), isNull);
    expect(captureTitle([d(0, merchant: '团子面馆')]), isNull, reason: '没金额要点开填');
    expect(parseCaptureTicket(captureTicket('a#b', 12)), (ledgerId: 'a#b', jobId: 12));
    expect(parseCaptureTicket(''), isNull);
  });

  group('没有界面时', () {
    late BackgroundCapture capture;

    Future<void> run({bool consent = true, _Api? using}) async {
      await boot(consent: consent, using: using);
      capture = BackgroundCapture(ledger: () => (id: 'one', container: container));
      addTearDown(() async {
        capture.dispose();
        await shutdown();
      });
    }

    Future<List<AiJob>> reopen() async {
      container.dispose();
      container = makeContainer();
      container.read(aiJobsProvider);
      await container.read(aiJobsProvider.notifier).restored;
      return container.read(aiJobsProvider);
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
      expect(reports.last, {
        'state': 'ready', 'title': '¥23.50 瑞幸咖啡', 'ticket': 'one#1',
        'lines': ['拿铁 · 微信支付 · 没认出时间，按现在记'], 'hint': '没认出分类，点开选', 'confirm': false,
      });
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

    Map<String, dynamic> latte({int cents = 2350, String at = '2026-12-20T12:30:00', String? category = '餐饮/咖啡'}) => {
      'type': 'expense', 'amount_cents': cents, 'merchant': '橙子咖啡', 'title': '拿铁', 'occurred_at': at,
      'category': ?category, 'image_indexes': [0],
    };
    Future<void> recognized(List<Map<String, dynamic>> drafts) async {
      await run();
      capture.start();
      await until(() => reports.isNotEmpty);
      api.answer.complete(_response(drafts));
      await until(() => reports.length == 2);
    }

    Future<void> tapSave([String ticket = 'one#1']) async {
      final before = answers.length;
      confirming = ticket;
      await signal('onCaptureConfirmed');
      await until(() => answers.length > before);
    }

    Future<List<Bill>> bills() => (db.select(db.bills)..where((b) => b.deletedAt.isNull())).get();

    test('卡片上直接点记下：入账、任务收掉，再点一次不会记两遍', () async {
      await recognized([latte()]);
      expect(reports.last['confirm'], isTrue, reason: '${reports.last}');
      expect(reports.last['hint'], '');
      expect((reports.last['lines'] as List).single, allOf(contains('拿铁'), contains('餐饮/咖啡'), contains('微信支付'), contains('12月20日 12:30')));
      expect(await bills(), isEmpty, reason: '没点之前不能入账');

      await tapSave();
      expect(answers.single, {'ticket': 'one#1', 'saved': true, 'title': '已记下 ¥23.50 橙子咖啡'});
      final bill = (await bills()).single;
      expect((bill.amount, bill.merchant, bill.occurredAt), (2350, '橙子咖啡', DateTime(2026, 12, 20, 12, 30)));
      expect(bill.account, '微信支付', reason: '和点开保存一样带默认账户');
      expect(container.read(aiJobsProvider), isEmpty);
      expect((await db.select(db.attachments).get()), hasLength(1), reason: '截图跟着存进去');

      await tapSave();
      expect(answers.last['saved'], isFalse);
      expect(await bills(), hasLength(1));
      expect(await reopen(), isEmpty, reason: '重开 App 不会再让人核对一遍');
    });

    test('没点的留在待核对，重开还在', () async {
      await recognized([latte()]);
      expect(container.read(aiJobsProvider).single.reviewable, isTrue);
      expect((await reopen()).single.drafts!.single.amountCents, 2350);
      expect(await bills(), isEmpty);
      // 同步服务在后台读完启动信息再关库。
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });

    test('几笔一起：都看得全、都没问题才能直接记', () async {
      await recognized([latte(), latte(cents: 1800, at: '2026-12-21T09:00:00')]);
      expect(reports.last['title'], '认出 2 笔');
      expect(reports.last['lines'], ['¥23.50 · 拿铁 · 餐饮/咖啡', '¥18.00 · 拿铁 · 餐饮/咖啡']);
      expect(reports.last['confirm'], isTrue);
      await tapSave();
      expect(answers.single['saved'], isTrue);
      expect(await bills(), hasLength(2));
    });

    for (final (hint, drafts) in [
      ('笔数', () => [for (var i = 1; i <= 4; i++) latte(cents: i * 100)]),
      ('分类', () => [latte(category: null)]),
      ('退款', () => [latte(), {...latte(cents: 100), 'type': 'refund', 'title': '退杯费', 'merchant': '团子超市'}]),
      ('金额', () => [latte(), latte(cents: 0)]),
    ]) {
      test('卡片上不给直接记、发来了也不记：$hint', () async {
        await recognized(drafts());
        expect(reports.last['confirm'], isFalse);
        expect(reports.last['hint'], contains(hint));
        await tapSave();
        expect(answers.single['saved'], isFalse);
        expect(await bills(), isEmpty);
      });
    }

    test('像是记过的不给直接记；弹出卡片以后才记过的，点了也拦住', () async {
      await recognized([latte()]);
      expect(reports.last['confirm'], isTrue);
      final ledger = await db.select(db.ledgers).getSingle();
      await container.read(billRepositoryProvider).createBill(
        ledgerId: ledger.id, type: BillType.expense, amountCents: 2350,
        occurredAt: DateTime(2026, 12, 20, 12, 30), merchant: '橙子咖啡',
      );
      await tapSave();
      expect(answers.single['saved'], isFalse);
      expect(answers.single['hint'], contains('记过'));
      expect(answers.single['confirm'], isFalse);
      expect(await bills(), hasLength(1));
      expect(container.read(aiJobsProvider).single.reviewable, isTrue);
    });

    test('内容改过、换了账本：不照旧的记', () async {
      await recognized([latte()]);
      final jobs = container.read(aiJobsProvider.notifier);
      jobs.byId(1)!.drafts!.single.setAmount(9900);
      await tapSave();
      expect((answers.last['saved'], answers.last['title']), (false, '¥99.00 橙子咖啡'));
      expect(await bills(), isEmpty);
      // 重新摆出来的是新内容，再点就按新的记。
      await tapSave('other#1');
      expect(answers.last['saved'], isFalse);
      expect(answers.last['title'], contains('账本'));
      await tapSave();
      expect(answers.last['saved'], isTrue);
      expect((await bills()).single.amount, 9900);
    });

    test('存不进去时说没记成，草稿还在，再点能记上', () async {
      await recognized([latte()]);
      await db.customStatement(
        "CREATE TRIGGER stop_bill BEFORE INSERT ON bills BEGIN SELECT RAISE(ABORT, 'disk'); END",
      );
      await tapSave();
      expect(answers.last['saved'], isFalse);
      expect(answers.last['title'], contains('没记成'));
      expect(await bills(), isEmpty);
      expect(container.read(aiJobsProvider).single.reviewable, isTrue);
      await db.customStatement('DROP TRIGGER stop_bill');
      await tapSave();
      expect(answers.last['saved'], isTrue);
      expect(await bills(), hasLength(1));
    });

    test('系统截图来的：记下后先记着，等打开 App 再移到回收站', () async {
      await run();
      pending = [File('assets/demo/demo_1.png').copySync('${tmp.path}/cap_1_s43.png').path];
      capture.start();
      await until(() => reports.isNotEmpty);
      api.answer.complete(_response([latte()]));
      await until(() => reports.length == 2);
      await tapSave();
      expect(answers.last['saved'], isTrue);
      expect(container.read(sharedPreferencesProvider).getStringList('trash_later'), ['43']);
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

    group('几张里有一张认不了', () {
      /// 每张图认几次、结果是什么：文字，或出错原因。
      late Map<String, List<String>> script;
      late List<String> read;
      late _TextApi texts;

      Future<int> begin(Map<String, List<String>> answers) async {
        script = answers;
        read = [];
        LocalOcrService.debugAvailable = true;
        const ocr = MethodChannel('cn.rexding.chengtuan/ocr');
        messenger.setMockMethodCallHandler(ocr, (call) async {
          final name = '${call.arguments}'.split('/').last;
          final at = int.parse(RegExp(r'\d+').firstMatch(name)![0]!);
          final key = script.keys.elementAt(at);
          read.add(key);
          final left = script[key]!;
          final now = left.length > 1 ? left.removeAt(0) : left.single;
          if (now.startsWith('ocr_')) throw PlatformException(code: now);
          return [
            if (now.isNotEmpty) {'text': now, 'box': [0, 0, 10, 10]},
          ];
        });
        addTearDown(() {
          LocalOcrService.debugAvailable = false;
          messenger.setMockMethodCallHandler(ocr, null);
        });
        await run(using: texts = _TextApi());
        return container.read(aiJobsProvider.notifier).start([
          for (final (i, _) in answers.keys.indexed)
            File('assets/demo/demo_1.png').copySync('${tmp.path}/$i.png').path,
        ]);
      }

      AiJob job() => container.read(aiJobsProvider).single;

      test('跳过它，其他照常识别；说清哪张、为什么，不并进别的账单，重启还在', () async {
        await begin({'a': ['实付 9.90'], 'b': ['ocr_unreadable'], 'c': ['ocr_memory']});
        await until(() => texts.texts.isNotEmpty);
        expect(texts.texts.single, ['实付 9.90', '', '']);
        expect(read, ['a', 'b', 'c', 'c'], reason: '打不开的不再试，内存不够的再试一次');
        api.answer.complete(_response([
          {'type': 'expense', 'amount_cents': 990, 'merchant': '橙子水果店', 'image_indexes': [0]},
        ]));
        await until(() => job().status == AiJobStatus.ready && job().stored);
        expect(job().unreadNotice, '第 2 张打不开；第 3 张图太大，手机内存不够，没有识别');
        expect(job().drafts!.single.imageIndexes, [0]);
        expect(job().unassigned, [1, 2]);
        expect(api.calls, 0, reason: '原图不能传出去');
        expect((await reopen()).single.unreadNotice, '第 2 张打不开；第 3 张图太大，手机内存不够，没有识别');
        await container.read(syncServiceProvider).init(); // 等它连好再收尾。
      });

      test('再试一次过了，就当没出过错', () async {
        await begin({'a': ['实付 9.90'], 'b': ['ocr_memory', '实付 5.00']});
        await until(() => texts.texts.isNotEmpty);
        expect(texts.texts.single, ['实付 9.90', '实付 5.00']);
        expect(job().unreadNotice, isEmpty);
      });

      test('剩下的图里又都没有字：停下来，不改传原图', () async {
        await begin({'a': [''], 'b': ['ocr_memory']});
        await until(() => job().status == AiJobStatus.failed);
        expect(job().errorMessage, startsWith('第 2 张图太大，手机内存不够，图片没有发出去'));
        expect((api.calls, texts.texts.length), (0, 0));
      });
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

  testWidgets('无障碍开着但服务没在运行：首页也提示，点了去看怎么恢复', (tester) async {
    await loadTestFonts();
    tester.view.physicalSize = const Size(780, 1688);
    tester.view.devicePixelRatio = 2.0;
    addTearDown(tester.view.reset);
    await tester.runAsync(boot);
    submitted = false;
    pending = [];
    var connected = false;
    var other = false;
    final calls = <String>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      return switch (call.method) {
        'isCaptureEnabled' => true,
        'isAccessibilityEnabled' => true,
        'getAccessibilityState' => <String, Object?>{'enabled': true, 'connected': connected, 'other': other, 'maker': 'google'},
        'consumePendingCapture' => <Object?>[],
        _ => null,
      };
    });
    final settle = pumper(tester);

    await tester.pumpWidget(UncontrolledProviderScope(container: container, child: const ChengtuanApp()));
    await settle();
    // App 刚起来时服务可能还在连，先不提示；过两秒还没连上才算。
    expect(find.byKey(const ValueKey('home-capture-stopped')), findsNothing);
    await tester.pump(const Duration(seconds: 2));
    await settle();
    expect(find.textContaining('截屏记账没在运行'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('home-capture-stopped')));
    await settle();
    expect(calls, isNot(contains('openAccessibilitySettings')));
    // 到了截屏记账的设置页（测试机不是安卓，页面只有一句说明）；该怎么恢复写在那一页上。
    expect(find.textContaining('截屏记账目前只支持 Android 手机'), findsOneWidget);

    // 照着做完服务连上了；回到首页提示就没了。
    connected = true;
    await tester.binding.handlePopRoute();
    await settle();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await settle();
    expect(find.byKey(const ValueKey('home-capture-stopped')), findsNothing);

    // 旧版的无障碍还开着：新版一切正常也要提醒，点了去系统设置关旧版的。
    other = true;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await settle();
    expect(find.textContaining('旧版橙团的截屏记账还开着'), findsOneWidget);
    expect(find.byKey(const ValueKey('home-capture-stopped-off')), findsNothing, reason: '新版的截屏记账没问题，不用问要不要关');
    await tester.tap(find.byKey(const ValueKey('home-capture-stopped')));
    await settle();
    expect(calls, contains('openAccessibilitySettings'));

    await tester.pumpWidget(const SizedBox());
    await tester.runAsync(shutdown);
  });

  testWidgets('换安装包后只在系统里开了无障碍：首页说还差一步，去设置页打开开关后提示消失', (tester) async {
    await loadTestFonts();
    tester.view.physicalSize = const Size(780, 1688);
    tester.view.devicePixelRatio = 2.0;
    addTearDown(tester.view.reset);
    await tester.runAsync(boot);
    submitted = false;
    pending = [];
    var enabled = false;
    var chosen = false;
    messenger.setMockMethodCallHandler(channel, (call) async {
      return switch (call.method) {
        'isCaptureEnabled' => enabled,
        'isAccessibilityEnabled' => true,
        'getAccessibilityState' => <String, Object?>{'enabled': true, 'connected': true, 'other': false, 'chosen': chosen, 'maker': 'google'},
        'consumePendingCapture' => <Object?>[],
        _ => null,
      };
    });
    final settle = pumper(tester);

    await tester.pumpWidget(UncontrolledProviderScope(container: container, child: const ChengtuanApp()));
    await settle();
    expect(find.textContaining('截屏记账还差一步'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('home-capture-stopped')));
    await settle();
    expect(find.textContaining('截屏记账目前只支持 Android 手机'), findsOneWidget, reason: '到了截屏记账的设置页（测试机不是安卓）');

    // 在设置页打开了开关，回到首页不用等下次打开 App，提示就没了。
    enabled = true;
    chosen = true;
    await tester.binding.handlePopRoute();
    await settle();
    expect(find.byKey(const ValueKey('home-capture-stopped')), findsNothing);

    // 用户自己关掉的不算「还差一步」，不催。
    enabled = false;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await settle();
    expect(find.byKey(const ValueKey('home-capture-stopped')), findsNothing);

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

  for (final shared in [true, false]) {
    testWidgets(shared ? '从别的应用分享进来的图：核对完回到分享过来的那个应用' : '自己打开 App 时接着认上次留下的图：核对完留在 App 里', (tester) async {
      await loadTestFonts();
      tester.view.physicalSize = const Size(780, 1688);
      tester.view.devicePixelRatio = 2.0;
      addTearDown(tester.view.reset);
      await tester.runAsync(boot);
      // 前面的测试可能留下一次没等完的「正在移」，这里等不到它。
      TrashOriginals.running = Future.value();
      submitted = false;
      // 分享进来的没有识别任务，原生那边给的是空编号；自己打开的什么都没有。
      opened = shared ? '' : null;
      final settle = pumper(tester);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);

      await tester.pumpWidget(UncontrolledProviderScope(container: container, child: const ChengtuanApp()));
      await settle();
      api.answer.complete(_response([
        {'type': 'expense', 'amount_cents': 100, 'title': '甲', 'image_indexes': [0]},
        {'type': 'expense', 'amount_cents': 200, 'title': '乙', 'image_indexes': <int>[]},
      ]));
      await settle();
      expect(find.byType(AiImportPage), findsOneWidget);
      expect(returned, isEmpty);
      await tester.tap(find.byKey(const ValueKey('ai-close-button')));
      await settle();
      expect(find.byType(AiImportPage), findsNothing);
      expect(returned, shared ? [null] : isEmpty);

      await tester.pumpWidget(const SizedBox());
      await tester.runAsync(shutdown);
    });
  }

  // 放在最后：它会留下上一个测试里的「正在移」，别的测试等不到。
  testWidgets('卡片上记下的截图，打开 App 时一起移走，只问一次', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = (await tester.runAsync(SharedPreferences.getInstance))!;
    final gallery = _Gallery();
    final key = GlobalKey<NavigatorState>();
    await tester.pumpWidget(MaterialApp(navigatorKey: key, home: const SizedBox()));
    await TrashOriginals.later(prefs, {43, 42});
    await TrashOriginals.later(prefs, {43, 44});
    await TrashOriginals.flushLater(gallery, key.currentState!, prefs);
    await TrashOriginals.flushLater(gallery, key.currentState!, prefs);
    expect(gallery.trashed, [
      [43, 42, 44],
    ]);
  });
}
