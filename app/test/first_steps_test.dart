// 一笔都没记过时首页的引导，和没登录时的免费试用界面。
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:chengtuan_ledger/ai/ai_import_api.dart';
import 'package:chengtuan_ledger/ai/ai_providers.dart';
import 'package:chengtuan_ledger/ai/ai_import_models.dart';
import 'package:chengtuan_ledger/ai/ai_trial.dart';
import 'package:chengtuan_ledger/app.dart';
import 'package:chengtuan_ledger/core/router/app_router.dart';
import 'package:chengtuan_ledger/core/services/image_picker_service.dart';
import 'package:chengtuan_ledger/core/theme/theme_controller.dart';
import 'package:chengtuan_ledger/core/widgets/svg_asset_cache.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_contracts.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_providers.dart';
import 'package:chengtuan_ledger/data/media/media_store.dart';
import 'package:chengtuan_ledger/data/providers.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
import 'package:chengtuan_ledger/sync/sync_providers.dart';
import 'package:drift/native.dart';
import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image_picker/image_picker.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'ledger_ui_fakes.dart';
import 'test_fonts.dart';

class _Picker implements ImagePickerService {
  _Picker(this.path);
  final String path;
  int calls = 0;
  @override
  Future<List<XFile>> pickMultiple({int? limit}) async {
    calls++;
    return [XFile(path)];
  }

  @override
  Future<XFile?> pickFromCamera() async => null;
}

/// 识别接口：记下拿到的凭证，按 [error] 失败。
class _Api implements AiImportApi, AiTextRecognitionApi, AiImportApiFactory {
  AiImportException? error;
  final tokens = <String>[];
  @override
  AiImportApi create({required String baseUrl, required String token}) {
    tokens.add(token);
    return this;
  }

  @override
  bool get supportsTextRecognition => true;
  @override
  void close() {}
  @override
  Future<AiRecognizeResponse> recognize({
    required Map<String, dynamic> context,
    required List<AiUploadImage> images,
    void Function(int, int)? onProgress,
    bool Function()? isCancelled,
  }) => recognizeText(context: context, texts: const ['实付 9.90']); // 电脑上没有本机认字，走的是这条。
  @override
  Future<AiRecognizeResponse> recognizeText({
    required Map<String, dynamic> context,
    required List<String> texts,
    bool Function()? isCancelled,
  }) async {
    if (error case final e?) throw e;
    AiTrial.lastLeft = 7;
    return AiRecognizeResponse.fromJson({
      'images': [
        {'index': 0, 'kind': 'payment'},
      ],
      'drafts': [
        {'type': 'expense', 'amount_cents': 990, 'title': '生椰拿铁', 'image_indexes': [0]},
      ],
      'model': 'm',
      'sent': texts,
    });
  }
}

class _Env {
  late ProviderContainer container;
  late AppDatabase db;
  late _Picker picker;
  final api = _Api();
  final boundary = GlobalKey();
}

Future<_Env> _open(
  WidgetTester tester, {
  double width = 390,
  double height = 844,
  double scale = 1,
  bool trial = true,
  bool oldBill = false,
  int left = 7,
  LedgerManager? manager,
}) async {
  tester.view.physicalSize = Size(width * 2, height * 2);
  tester.view.devicePixelRatio = 2;
  tester.platformDispatcher.textScaleFactorTestValue = scale;
  addTearDown(tester.view.reset);
  addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
  final env = _Env();
  await tester.runAsync(() async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final tmp = await Directory.systemTemp.createTemp('first_steps_');
    final media = MediaStore(Directory('${tmp.path}/support'));
    await media.ensureDirectories();
    env.db = AppDatabase(NativeDatabase.memory(), deviceId: 'first');
    await seedIfNeeded(env.db, now: DateTime(2026, 12, 1));
    if (oldBill) {
      await BillRepository(env.db).createBill(
        ledgerId: (await env.db.select(env.db.ledgers).get()).first.id,
        type: BillType.expense,
        amountCents: 100,
        title: '很久以前',
        occurredAt: DateTime(2020, 1, 1),
      );
    }
    final image = File('${tmp.path}/a.png')
      ..writeAsBytesSync(
        base64Decode(
          'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==',
        ),
      );
    env.picker = _Picker(image.path);
    env.container = ProviderContainer(
      overrides: [
        sharedPreferencesProvider.overrideWithValue(prefs),
        appDatabaseProvider.overrideWithValue(env.db),
        mediaStoreProvider.overrideWithValue(media),
        imagePickerServiceProvider.overrideWithValue(env.picker),
        aiImportApiFactoryProvider.overrideWithValue(env.api),
        if (trial) builtInServerUrlProvider.overrideWithValue('https://trial.test'),
        trialDeviceProvider.overrideWithValue(() async => 'ab' * 32),
        fetchTrialProvider.overrideWithValue(() async => (limit: 200, left: left)),
        if (manager != null) ledgerManagerProvider.overrideWithValue(manager),
      ],
    );
    addTearDown(() async {
      env.container.dispose();
      await env.db.close();
      tmp.deleteSync(recursive: true);
    });
  });
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: env.container,
      child: RepaintBoundary(key: env.boundary, child: const ChengtuanApp()),
    ),
  );
  await _settle(tester);
  return env;
}

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 6; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 40)));
    await tester.pump(const Duration(milliseconds: 100));
  }
}

Future<void> _close(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox());
  await tester.pump(const Duration(seconds: 1));
}

Future<void> _shot(WidgetTester tester, _Env env, String name) => tester.runAsync(() async {
  final image = await (env.boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary).toImage(pixelRatio: 2);
  final data = await image.toByteData(format: ui.ImageByteFormat.png);
  File('build/screenshots/$name')
    ..createSync(recursive: true)
    ..writeAsBytesSync(data!.buffer.asUint8List());
  image.dispose();
});

Finder _key(String k) => find.byKey(ValueKey(k));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    await loadTestFonts();
    await SvgAssetCache.preload();
  });

  testWidgets('空账本：首页是三件能做的事；第一次用试用要先同意，再选图识别', (tester) async {
    final env = await _open(tester);
    expect(find.text('用付款截图记第一笔'), findsOneWidget);
    expect(find.textContaining('免费体验'), findsOneWidget);
    expect(_key('first-share'), findsOneWidget);
    expect(_key('first-join'), findsOneWidget);
    await _shot(tester, env, 'first_steps.png');

    await tester.tap(_key('first-pick'));
    await _settle(tester);
    expect(find.text('免费试用 AI？'), findsOneWidget);
    expect(env.picker.calls, 0, reason: '没同意之前不往下走');
    await _shot(tester, env, 'trial_consent.png');
    await tester.tap(find.text('同意并继续'));
    await _settle(tester);
    expect(env.picker.calls, 1);
    await _settle(tester);
    // 截图另存、识别都要读写文件，机器忙时不止几帧，等到请求发出、分类出现再往下走。
    for (var i = 0; i < 40 && env.api.tokens.isEmpty; i++) {
      await _settle(tester);
    }
    expect(env.api.tokens, ['trial:${'ab' * 32}']);
    // 识别出一笔，直接进「记一笔」；选好分类存下，提示里说还剩几次。
    for (var i = 0; i < 40 && find.text('交通').evaluate().isEmpty; i++) {
      await _settle(tester);
    }
    await tester.tap(find.text('交通'));
    await _settle(tester);
    await tester.tap(find.text('记下这笔'));
    for (var i = 0; i < 40 && find.textContaining('记好了').evaluate().isEmpty; i++) {
      await _settle(tester);
    }
    // 切页动画没走完时，两个页面上会各有一条提示。
    for (var i = 0; i < 40 && find.textContaining('记好了').evaluate().length > 1; i++) {
      await _settle(tester);
    }
    await _shot(tester, env, 'trial_saved.png');
    expect(find.textContaining('免费试用还剩 7 次'), findsOneWidget);
    expect(find.text('用付款截图记第一笔'), findsNothing);
    await _shot(tester, env, 'trial_saved.png');
    await _close(tester);
  });

  testWidgets('试用用完：识别页给两条出路，不再叫人重试', (tester) async {
    final env = await _open(tester, left: 0);
    env.api.error = const AiImportException('免费试用用完了。', code: 'trial_used_up', statusCode: 429);
    await tester.tap(_key('first-pick'));
    await _settle(tester);
    await tester.tap(find.text('同意并继续'));
    await _settle(tester);
    for (var i = 0; i < 40 && _key('ai-trial-login').evaluate().isEmpty; i++) {
      await _settle(tester);
    }
    expect(_key('ai-trial-login'), findsOneWidget);
    expect(_key('ai-trial-own'), findsOneWidget);
    expect(_key('ai-retry-button'), findsNothing);
    await _shot(tester, env, 'trial_used_up.png');
    await tester.tap(_key('ai-trial-own'));
    await _settle(tester);
    expect(find.text('还没登录，正在用免费试用。200 次都用完了'), findsOneWidget);
    await _shot(tester, env, 'trial_channel.png');
    await _close(tester);
  });

  testWidgets('以前记过账：这个月没有也不出引导', (tester) async {
    await _open(tester, oldBill: true);
    expect(find.text('用付款截图记第一笔'), findsNothing);
    expect(find.text('还没有账单'), findsOneWidget);
    await _close(tester);
  });

  testWidgets('安装包没带服务器：不提免费试用', (tester) async {
    await _open(tester, trial: false);
    expect(find.text('用付款截图记第一笔'), findsOneWidget);
    expect(find.textContaining('免费试用'), findsNothing);
    await _close(tester);
  });

  testWidgets('已经是设备直连的账本：直接请家人加进来', (tester) async {
    final p2p = LocalLedger(
      localId: 'a',
      name: '我们家',
      mode: LedgerMode.p2p,
      state: LedgerState.ready,
      createdAt: DateTime(2026, 12, 1),
    );
    await _open(tester, manager: FakeLedgerManager([p2p]));
    expect(find.text('添加家人的手机'), findsOneWidget);
    expect(_key('first-share'), findsNothing);
    await _close(tester);
  });

  testWidgets('窄屏大字号不溢出', (tester) async {
    await _open(tester, width: 320, scale: 2);
    expect(tester.takeException(), isNull);
    await tester.drag(find.byType(CustomScrollView), const Offset(0, -3000));
    await _settle(tester);
    expect(tester.takeException(), isNull);
    expect(_key('first-assistant'), findsOneWidget);
    await _close(tester);
  });

  testWidgets('记下第一笔后引导收起', (tester) async {
    final env = await _open(tester);
    await tester.runAsync(
      () async => BillRepository(env.db).createBill(
        ledgerId: (await env.db.select(env.db.ledgers).get()).first.id,
        type: BillType.expense,
        amountCents: 100,
        title: '第一笔',
        occurredAt: DateTime.now(),
      ),
    );
    await _settle(tester);
    expect(find.text('用付款截图记第一笔'), findsNothing);
    expect(find.text('第一笔'), findsOneWidget);
    expect(env.container.read(appRouterProvider), isNotNull);
    await _close(tester);
  });
}
