import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../sync/server_account.dart';
import '../sync/sync_providers.dart';
import 'ai_channel.dart';
import 'ai_server.dart';

/// 没登录账号时，用作者的服务器免费试用几次 AI。
///
/// 服务器靠手机标识记次数，重装 App 也不会重新送。标识在原生侧算成摘要才拿出来，
/// 只对本 App 有效，和其他 App 看到的不一样。
abstract final class AiTrial {
  static const _prefix = 'trial:';

  static bool isToken(String token) => token.startsWith(_prefix);
  static String tokenFor(String device) => '$_prefix$device';
  static String deviceOf(String token) => token.substring(_prefix.length);

  static const deviceHeader = 'X-Trial-Device';

  /// 服务器上次回答时说的剩余次数；这次打开 App 后还没用过试用时为 null。
  static int? lastLeft;

  /// 快用完了才说，免得每次都打扰。
  static String get lowNote => switch (lastLeft) {
    null || > 10 => '',
    0 => '，免费试用用完了',
    final n => '，免费试用还剩 $n 次',
  };
}

/// 这部手机的试用标识；拿不到（比如不是安卓）时为 null，就没有试用。
final trialDeviceProvider = Provider<Future<String?> Function()>((ref) => () async {
  try {
    return await const MethodChannel(
      'cn.rexding.chengtuan/app_info',
    ).invokeMethod<String>('getTrialDevice');
  } on MissingPluginException {
    return null;
  } on PlatformException {
    return null;
  }
});

typedef AiTrialStatus = ({int limit, int left});

String trialLeftText(AiTrialStatus trial) =>
    trial.left == 0 ? '${trial.limit} 次都用完了' : '还剩 ${trial.left} 次，共 ${trial.limit} 次';

/// 查还剩几次，不扣次数。没开放或连不上时为 null。
final fetchTrialProvider = Provider<Future<AiTrialStatus?> Function()>((ref) {
  final base = normalizeServerUrl(ref.watch(builtInServerUrlProvider));
  final device = ref.watch(trialDeviceProvider);
  return () async {
    final id = base.isEmpty ? null : await device();
    if (id == null) return null;
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 8);
    try {
      return await () async {
        final req = await client.getUrl(Uri.parse('$base/v1/trial'));
        req.headers.set(AiTrial.deviceHeader, id);
        final resp = await req.close();
        final body = await utf8.decodeStream(resp);
        if (resp.statusCode != 200) return null;
        final json = jsonDecode(body);
        return json is Map && json['limit'] is int && json['left'] is int
            ? (limit: json['limit'] as int, left: json['left'] as int)
            : null;
      }().timeout(const Duration(seconds: 12));
    } catch (_) {
      return null;
    } finally {
      client.close(force: true);
    }
  };
});

/// 正在用试用额度时还剩几次；登录了账号、用自己的 AI 或还没同意试用时为 null，不会联网。
final aiTrialStatusProvider = FutureProvider.autoDispose<AiTrialStatus?>((ref) async {
  final account = ref.watch(serverAccountProvider);
  void refresh() => ref.invalidateSelf();
  account.addListener(refresh);
  ref.onDispose(() => account.removeListener(refresh));
  final server = ref.watch(aiServerProvider);
  if (ref.watch(aiChannelSettingsProvider).isCustom || !server.onTrial || server.needsConsent) return null;
  return ref.watch(fetchTrialProvider)();
});
