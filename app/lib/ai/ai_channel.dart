import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/theme/theme_controller.dart';
import 'ai_import_models.dart';
import 'brain/ai_model.dart';

/// AI 渠道设置：
/// - server：走账号所在的服务器，手机把脱敏后的文字发给服务器，服务器带上 AI 密钥转发（/v1/ai/complete）。
/// - custom：走用户自己的 OpenAI 兼容渠道（baseUrl / apiKey / model），手机本地 OCR 后直接请求。
/// 设置只存本机 SharedPreferences，不同步、不上传。
class AiChannelSettings {
  const AiChannelSettings({
    this.mode = 'server',
    this.baseUrl = 'https://api.deepseek.com',
    this.apiKey = '',
    this.model = 'deepseek-chat',
  });

  static const storageKey = 'ai_channel_v1';

  final String mode;
  final String baseUrl;
  final String apiKey;
  final String model;

  bool get isCustom => mode == 'custom';
  bool get isServer => !isCustom;
  bool get customConfigured =>
      isCustom && baseUrl.trim().isNotEmpty && apiKey.trim().isNotEmpty && model.trim().isNotEmpty;

  String get effectiveBaseUrl =>
      baseUrl.trim().isEmpty ? 'https://api.deepseek.com' : baseUrl.trim();
  String get effectiveModel => model.trim().isEmpty ? 'deepseek-chat' : model.trim();

  AiChannelSettings copyWith({
    String? mode,
    String? baseUrl,
    String? apiKey,
    String? model,
  }) =>
      AiChannelSettings(
        mode: mode ?? this.mode,
        baseUrl: baseUrl ?? this.baseUrl,
        apiKey: apiKey ?? this.apiKey,
        model: model ?? this.model,
      );

  Map<String, dynamic> toJson() => {
        'mode': mode,
        'base_url': baseUrl,
        'api_key': apiKey,
        'model': model,
      };

  factory AiChannelSettings.fromJson(Map<String, dynamic> json) =>
      AiChannelSettings(
        mode: json['mode'] == 'custom' ? 'custom' : 'server',
        baseUrl: (json['base_url'] ?? '').toString(),
        apiKey: (json['api_key'] ?? '').toString(),
        model: (json['model'] ?? '').toString(),
      ).normalized();

  AiChannelSettings normalized() {
    final custom = mode == 'custom';
    return AiChannelSettings(
      mode: custom ? 'custom' : 'server',
      baseUrl: baseUrl.trim().isEmpty
          ? 'https://api.deepseek.com'
          : baseUrl.trim().replaceAll(RegExp(r'/+$'), ''),
      apiKey: apiKey.trim(),
      model: model.trim().isEmpty ? 'deepseek-chat' : model.trim(),
    );
  }

  static AiChannelSettings load(SharedPreferences prefs) {
    final raw = prefs.getString(storageKey);
    if (raw == null || raw.trim().isEmpty) return const AiChannelSettings();
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        return AiChannelSettings.fromJson(Map<String, dynamic>.from(decoded));
      }
    } catch (_) {}
    return const AiChannelSettings();
  }

  Future<void> save(SharedPreferences prefs) =>
      prefs.setString(storageKey, jsonEncode(normalized().toJson()));
}

/// 当前 AI 渠道设置；在设置页保存后 invalidate 使依赖方更新。
final aiChannelSettingsProvider = Provider<AiChannelSettings>(
  (ref) => AiChannelSettings.load(ref.watch(sharedPreferencesProvider)),
);

/// 直接请求用户自己的 OpenAI 兼容 `/chat/completions`。
class DirectAiClient implements AiModel {
  DirectAiClient(this.settings);

  final AiChannelSettings settings;
  final HttpClient _client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 10)
    ..idleTimeout = const Duration(seconds: 30);

  @override
  String get name => settings.effectiveModel;

  @override
  void close() => _client.close(force: true);

  @override
  Future<String> complete(
    String systemPrompt,
    String userPrompt, {
    bool jsonMode = true,
  }) async {
    if (!settings.isCustom) {
      throw const AiImportException('未选择自己的 AI 渠道', code: 'ai_not_configured');
    }
    if (settings.apiKey.trim().isEmpty) {
      throw const AiImportException('请先到「我的 › AI 渠道」填写 API Key', code: 'ai_not_configured');
    }
    final uri = Uri.parse('${settings.effectiveBaseUrl}/chat/completions');
    Future<HttpClientResponse> send(bool withJsonFormat) async {
      final body = <String, dynamic>{
        'model': settings.effectiveModel,
        'messages': [
          {'role': 'system', 'content': systemPrompt},
          {'role': 'user', 'content': userPrompt},
        ],
        'temperature': 0.2,
        'stream': false,
        if (withJsonFormat) 'response_format': {'type': 'json_object'},
      };
      final req = await _client
          .postUrl(uri)
          .timeout(const Duration(seconds: 10));
      req.headers.set(HttpHeaders.acceptHeader, 'application/json');
      req.headers.set(HttpHeaders.authorizationHeader, 'Bearer ${settings.apiKey}');
      req.headers.contentType = ContentType.json;
      req.add(utf8.encode(jsonEncode(body)));
      return req.close().timeout(const Duration(seconds: 100));
    }

    HttpClientResponse response;
    try {
      response = await send(jsonMode);
      if (jsonMode && response.statusCode == 400) {
        // 部分 OpenAI 兼容渠道不支持 response_format，去掉再试一次。
        await response.drain<void>();
        response = await send(false);
      }
    } on TimeoutException {
      throw const AiImportException('AI 回复超时，请稍后重试', code: 'timeout');
    } on SocketException {
      throw const AiImportException('无法连接 AI 渠道，请检查网络和接口地址', code: 'network');
    } on HandshakeException {
      throw const AiImportException('AI 渠道安全连接失败，请检查网络', code: 'network');
    } on HttpException {
      throw const AiImportException('网络异常，请稍后重试', code: 'network');
    } on FormatException {
      throw const AiImportException('AI 接口地址格式不正确，请检查设置', code: 'bad_url');
    }

    String text;
    try {
      text = await utf8
          .decodeStream(response)
          .timeout(const Duration(seconds: 20));
    } catch (_) {
      text = '';
    }
    Map<String, dynamic>? json;
    try {
      final decoded = jsonDecode(text);
      if (decoded is Map) json = Map<String, dynamic>.from(decoded);
    } catch (_) {}

    final status = response.statusCode;
    if (status < 200 || status >= 300) {
      if (status == 401 || status == 403) {
        throw AiImportException(
          '自己的 AI 渠道鉴权失败，请检查 API Key',
          code: 'unauthorized',
          statusCode: status,
        );
      }
      if (status == 404) {
        throw AiImportException(
          '自己的 AI 渠道接口不存在，请检查 Base URL（应类似 https://api.deepseek.com）',
          code: 'not_found',
          statusCode: status,
        );
      }
      if (status == 429) {
        throw const AiImportException('自己的 AI 渠道额度或频率受限，请稍后重试', code: 'rate_limited');
      }
      final err = json?['error'];
      final msg = err is Map ? (err['message'] ?? '').toString() : '';
      throw AiImportException(
        msg.isNotEmpty ? '自己的 AI 渠道报错：$msg' : '自己的 AI 渠道返回 $status',
        code: 'http_$status',
        statusCode: status,
      );
    }
    final choices = json?['choices'];
    String content = '';
    if (choices is List && choices.isNotEmpty) {
      final first = choices.first;
      if (first is Map) {
        final message = first['message'];
        if (message is Map) content = (message['content'] ?? '').toString();
      }
    }
    if (content.trim().isEmpty) {
      throw const AiImportException('自己的 AI 渠道没有返回内容，请检查模型名称', code: 'llm_failed');
    }
    return content;
  }
}

/// 按设置选模型。用家里的服务器要先登录；[baseUrl] / [token] 只在这时有用。
AiModel openAiModel(AiChannelSettings channel, {required String baseUrl, required String token}) {
  if (channel.isCustom) {
    if (!channel.customConfigured) {
      throw const AiImportException(
        '请先到「我的 › AI 渠道」填好自己的 AI（Base URL / API Key / 模型）',
        code: 'ai_not_configured',
      );
    }
    return DirectAiClient(channel);
  }
  if (token.trim().isEmpty) {
    throw const AiImportException(
      '请先登录账号，或切换为自己的 AI 渠道',
      code: 'not_logged_in',
    );
  }
  return ServerAiModel(baseUrl: baseUrl, token: token);
}
