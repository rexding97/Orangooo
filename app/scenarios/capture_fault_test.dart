import 'package:chengtuan_ledger/sync/sync_providers.dart';

import 'dart:async';
import 'dart:io';

import 'package:chengtuan_ledger/ai/ai_import_api.dart';
import 'package:chengtuan_ledger/ai/ai_import_job.dart';
import 'package:chengtuan_ledger/ai/ai_import_models.dart';
import 'package:chengtuan_ledger/ai/ai_providers.dart';
import 'package:chengtuan_ledger/ai/ai_server.dart';
import 'package:chengtuan_ledger/core/services/screenshot_capture_service.dart';
import 'package:chengtuan_ledger/core/theme/theme_controller.dart';
import 'package:chengtuan_ledger/data/providers.dart';
import 'package:chengtuan_ledger/features/ai_import/background_capture.dart';
import 'package:chengtuan_ledger/ai/ai_trial.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'fixture.dart';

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
  void close() {
    closed = true;
  }

  bool closed = false;
}

class _Factory implements AiImportApiFactory {
  _Factory(this.api);
  final _Api api;
  @override
  AiImportApi create({required String baseUrl, required String token}) => api;
}

AiRecognizeResponse _response(List<Map<String, dynamic>> drafts) =>
    AiRecognizeResponse.fromJson({
      'drafts': drafts,
      'unassigned_image_indexes': <int>[],
    });

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel(ScreenshotCaptureService.channelName);
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late ScenarioPhone phone;
  late ProviderContainer c;
  late ProviderContainer Function() boot;
  late _Api api;
  late Directory tmp;
  String shot(int i) =>
      File('assets/demo/demo_$i.png').copySync('${tmp.path}/cap_$i.png').path;
  Future<void> until(bool Function() done) async {
    for (int i = 0; i < 250 && !done(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(done(), isTrue);
  }

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('capture_fault');
    addTearDown(() => tmp.delete(recursive: true));
    phone = await ScenarioPhone.create(tmp, 'phone');
    // ignore: invalid_use_of_visible_for_testing_member
    SharedPreferences.setMockInitialValues({AiServer.trialAllowedKey: true});
    final prefs = await SharedPreferences.getInstance();
    api = _Api();
    boot = () => ProviderContainer(
      overrides: [
        sharedPreferencesProvider.overrideWithValue(prefs),
        appDatabaseProvider.overrideWithValue(phone.db),
        mediaStoreProvider.overrideWithValue(phone.store),
        aiImportApiFactoryProvider.overrideWithValue(_Factory(api)),
        builtInServerUrlProvider.overrideWithValue('https://ledger.test'),
        trialDeviceProvider.overrideWithValue(() async => 'a' * 64),
      ],
    );
    c = boot();
    addTearDown(() => c.dispose());
    await c.read(aiJobsProvider.notifier).restored;
  });
  for (final blocked in [false, true]) {
    test('D01 暂存后重启，阻止创建目录=$blocked', () async {
      final block = File('${phone.store.rootDir.path}/ai_drafts');
      if (blocked) {
        block.createSync();
      }
      final jobs = c.read(aiJobsProvider.notifier);
      final id = jobs.start([shot(1)], hold: true);
      if (blocked) {
        await Future<void>.delayed(const Duration(milliseconds: 200));
      } else {
        await until(() => jobs.byId(id)!.stored);
      }
      final message = jobs.byId(id)!.errorMessage;
      c.dispose();
      if (blocked) {
        block.deleteSync();
      }
      c = boot();
      await c.read(aiJobsProvider.notifier).restored;
      if (!blocked || message.contains('留着了')) {
        expect(c.read(aiJobsProvider), hasLength(1), reason: message);
      } else {
        expect(message, contains('保存'));
      }
    });
  }
  test('J01 超时后双击重试，取消后迟到的成功不能恢复任务', () async {
    final jobs = c.read(aiJobsProvider.notifier);
    final id = jobs.start([shot(1)]);
    await until(() => api.calls == 1);
    api.answer.completeError(const AiImportException('超时', code: 'timeout'));
    await until(() => jobs.byId(id)?.status == AiJobStatus.failed);
    api.answer = Completer();
    api.closed = false;
    jobs.retry(id);
    jobs.retry(id);
    await until(() => api.calls == 2);
    jobs.remove(id);
    expect(api.closed, isTrue);
    api.answer.complete(_response([]));
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(api.calls, 2);
    expect(c.read(aiJobsProvider), isEmpty);
  });
  test('J02 取消旧截图任务不能清空新任务的悬浮提示', () async {
    final reports = <Map<Object?, Object?>>[];
    int i = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      switch (call.method) {
        case 'isCaptureSubmitted':
          return true;
        case 'consumePendingCapture':
          return [shot(++i)];
        case 'reportCapture':
          reports.add(call.arguments as Map<Object?, Object?>);
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final capture = BackgroundCapture(ledger: () => (id: 'one', container: c));
    addTearDown(capture.dispose);
    await capture.check();
    await until(() => api.calls == 1);
    await capture.check();
    await until(() => reports.last['ticket'] == 'one#2');
    final jobs = c.read(aiJobsProvider.notifier);
    jobs.remove(1);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    final last = reports.last;
    expect(jobs.byId(2)?.active, isTrue);
    api.answer.complete(_response([]));
    await until(() => jobs.byId(2)?.active == false);
    expect(last['ticket'], 'one#2', reason: reports.toString());
  });
}
