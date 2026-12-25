// 免费试用：没登录、安装包自带服务器时能用几次 AI。
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:chengtuan_ledger/ai/ai_channel.dart';
import 'package:chengtuan_ledger/ai/ai_import_models.dart';
import 'package:chengtuan_ledger/ai/ai_server.dart';
import 'package:chengtuan_ledger/ai/ai_trial.dart';
import 'package:chengtuan_ledger/ai/brain/ai_model.dart';
import 'package:chengtuan_ledger/core/theme/theme_controller.dart';
import 'package:chengtuan_ledger/sync/server_account.dart';
import 'package:chengtuan_ledger/sync/sync_providers.dart';
import 'package:chengtuan_ledger/sync/sync_service.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

final _device = 'ab' * 32;

class _Account extends Fake implements ServerAccount {
  _Account({this.signedIn = false, this.expired = false});
  @override
  bool signedIn;
  @override
  bool expired;
  @override
  void addListener(void Function() listener) {}
  @override
  void removeListener(void Function() listener) {}
}

class _Ledger extends Fake implements SyncService {
  @override
  Future<void> init() async {}
  @override
  bool get loggedIn => false;
  @override
  bool get isServerLedger => false;
}

Future<AiServer> _server({
  bool signedIn = false,
  bool expired = false,
  String url = 'https://trial.test',
  String? device,
}) async {
  SharedPreferences.setMockInitialValues({});
  return AiServer(
    account: _Account(signedIn: signedIn, expired: expired),
    ledger: _Ledger(),
    prefs: await SharedPreferences.getInstance(),
    trialUrl: url,
    trialDevice: () async => device,
  );
}

Matcher _code(String code) => throwsA(isA<AiImportException>().having((e) => e.code, 'code', code));

void main() {
  Future<({String url, List<HttpRequest> requests, List<String> bodies})> serve(
    int status,
    Map<String, dynamic> answer,
  ) async {
    final requests = <HttpRequest>[];
    final bodies = <String>[];
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((req) async {
      requests.add(req);
      bodies.add(await utf8.decodeStream(req));
      req.response
        ..statusCode = status
        ..headers.contentType = ContentType.json
        ..write(jsonEncode(answer));
      await req.response.close();
    });
    return (url: 'http://127.0.0.1:${server.port}', requests: requests, bodies: bodies);
  }

  test('没登录：先问同不同意，同意后拿到试用标识', () async {
    final s = await _server(device: _device);
    expect(s.onTrial, isTrue);
    expect(s.consentText, contains('图片不会发出去'));
    await expectLater(s.open(), _code('needs_consent'));
    await s.allow();
    final access = await s.open();
    expect(access.baseUrl, 'https://trial.test');
    expect(AiTrial.isToken(access.token), isTrue);
    expect(AiTrial.deviceOf(access.token), _device);
    // 同意试用不等于同意以后登录了也发。
    final signedIn = AiServer(account: _Account(signedIn: true), ledger: _Ledger(), prefs: s.prefs, trialUrl: 'x');
    expect(signedIn.needsConsent, isTrue);
  });

  test('登录了、登录过期、安装包没带服务器、拿不到标识：都不走试用', () async {
    expect((await _server(signedIn: true)).onTrial, isFalse);
    expect((await _server(expired: true)).onTrial, isFalse);
    await expectLater((await _server(expired: true)).open(), _code('not_logged_in'));
    await expectLater((await _server(url: '')).open(), _code('not_logged_in'));
    final noDevice = await _server();
    await noDevice.allow();
    await expectLater(noDevice.open(), _code('not_logged_in'));
  });

  test('试用请求走单独的接口，只带标识，不带登录信息', () async {
    final s = await serve(200, {'content': '{"ok":1}', 'model': 'm', 'trial_left': 29});
    final model = ServerAiModel(baseUrl: s.url, token: AiTrial.tokenFor(_device));
    addTearDown(model.close);
    expect(await model.complete('系统', '内容'), '{"ok":1}');
    expect(AiTrial.lastLeft, 29);
    expect(AiTrial.lowNote, '', reason: '还多着就不提');
    AiTrial.lastLeft = 3;
    expect(AiTrial.lowNote, '，免费试用还剩 3 次');
    final req = s.requests.single;
    expect(req.uri.path, '/v1/trial/complete');
    expect(req.headers.value(AiTrial.deviceHeader), _device);
    expect(req.headers.value(HttpHeaders.authorizationHeader), isNull);
    expect(jsonDecode(s.bodies.single), {'system': '系统', 'user': '内容'});
  });

  test('试用不上传图片', () async {
    final s = await serve(200, {});
    final model = ServerAiModel(baseUrl: s.url, token: AiTrial.tokenFor(_device));
    addTearDown(model.close);
    await expectLater(
      model.ocr([AiUploadImage(filename: 'a.jpg', bytes: Uint8List(3), contentType: 'image/jpeg')]),
      _code('no_text'),
    );
    expect(s.requests, isEmpty);
  });

  test('登录的服务器不认这个版本的提示词：让人更新 App', () async {
    final s = await serve(403, {'error': 'ai_unknown_app'});
    final model = ServerAiModel(baseUrl: s.url, token: 'signed-in');
    addTearDown(model.close);
    await expectLater(
      model.complete('s', 'u'),
      throwsA(isA<AiImportException>().having((e) => e.message, 'message', contains('更新 App'))),
    );
  });

  test('用完、当天名额满、没开放：各有说法', () async {
    for (final (status, error, code, text) in [
      (429, 'trial_used_up', 'trial_used_up', '用完了'),
      (429, 'trial_busy', 'trial_busy', '明天再来'),
      (403, 'trial_unknown_app', 'trial_unknown_app', '更新 App'),
      (404, 'trial_off', 'not_logged_in', '登录账号'),
    ]) {
      final s = await serve(status, {'error': error});
      final model = ServerAiModel(baseUrl: s.url, token: AiTrial.tokenFor(_device));
      await expectLater(
        model.complete('s', 'u'),
        throwsA(
          isA<AiImportException>()
              .having((e) => e.code, 'code', code)
              .having((e) => e.message, 'message', contains(text)),
        ),
      );
      model.close();
    }
  });

  test('剩余次数：只在试用时联网去查', () async {
    final s = await serve(200, {'limit': 30, 'left': 7});
    Future<AiTrialStatus?> status({bool signedIn = false, bool custom = false, bool agreed = true}) async {
      SharedPreferences.setMockInitialValues({
        if (agreed) AiServer.trialAllowedKey: true,
        if (custom) AiChannelSettings.storageKey: jsonEncode({'mode': 'custom'}),
      });
      final c = ProviderContainer(
        overrides: [
          sharedPreferencesProvider.overrideWithValue(await SharedPreferences.getInstance()),
          serverAccountProvider.overrideWithValue(_Account(signedIn: signedIn)),
          syncServiceProvider.overrideWithValue(_Ledger()),
          builtInServerUrlProvider.overrideWithValue(s.url),
          trialDeviceProvider.overrideWithValue(() async => _device),
        ],
      );
      addTearDown(c.dispose);
      final sub = c.listen(aiTrialStatusProvider, (_, _) {});
      addTearDown(sub.close);
      return c.read(aiTrialStatusProvider.future);
    }

    expect(await status(signedIn: true), isNull);
    expect(await status(custom: true), isNull);
    expect(await status(agreed: false), isNull, reason: '没同意之前不能发手机代码');
    expect(s.requests, isEmpty);
    final trial = await status();
    expect(trial, (limit: 30, left: 7));
    expect(trialLeftText(trial!), '还剩 7 次，共 30 次');
    expect(s.requests.single.uri.path, '/v1/trial');
  });
}
