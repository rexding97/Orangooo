import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../ai_import_models.dart';
import '../ai_trial.dart';

/// 能回答问题的模型：说明书和检查都在 App 里，这里只管把两段话送过去、把回答拿回来。
abstract class AiModel {
  /// 模型名，显示给用户看。
  String get name;

  /// 返回模型输出的原文（应当是一个 JSON 对象）。
  Future<String> complete(String systemPrompt, String userPrompt);

  void close();
}

/// 家里的服务器：保管 AI 密钥，原样转发（`POST /v1/ai/complete`）。
/// [token] 是试用标识时走 `POST /v1/trial/complete`，不用登录。
class ServerAiModel implements AiModel {
  ServerAiModel({required String baseUrl, required this.token})
    : baseUrl = baseUrl.replaceAll(RegExp(r'/+$'), '');

  final String baseUrl;
  final String token;
  bool get _trial => AiTrial.isToken(token);
  final HttpClient _client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 8)
    ..idleTimeout = const Duration(seconds: 30);
  bool _closed = false;
  String _name = '';

  @override
  String get name => _name;

  @override
  void close() {
    _closed = true;
    _client.close(force: true);
  }

  @override
  Future<String> complete(String systemPrompt, String userPrompt) async {
    final json = await _send(_trial ? '/v1/trial/complete' : '/v1/ai/complete', (req) {
      req.headers.contentType = ContentType.json;
      req.add(utf8.encode(jsonEncode({'system': systemPrompt, 'user': userPrompt})));
    });
    _name = '${json['model'] ?? ''}';
    if (json['trial_left'] case final int left) AiTrial.lastLeft = left;
    final content = json['content'];
    if (content is! String || content.trim().isEmpty) {
      throw const AiImportException('服务器返回的数据格式不正确', code: 'bad_response');
    }
    return content;
  }

  /// 手机认不出文字时，把图片传给家里的服务器认（`POST /v1/ai/ocr`）。
  Future<List<String>> ocr(
    List<AiUploadImage> images, {
    void Function(int uploaded, int total)? onProgress,
  }) async {
    if (_trial) {
      throw const AiImportException('没认出图片里的文字，换张清楚的截图试试。免费试用不会上传图片。', code: 'no_text');
    }
    final boundary = '----chengtuanai${DateTime.now().microsecondsSinceEpoch}';
    final json = await _send('/v1/ai/ocr', (req) async {
      req.headers.set(
        HttpHeaders.contentTypeHeader,
        'multipart/form-data; boundary=$boundary',
      );
      final heads = [
        for (final image in images)
          utf8.encode(
            '--$boundary\r\n'
            'Content-Disposition: form-data; name="images"; '
            'filename="${image.filename.replaceAll(RegExp(r'[\r\n"\\]'), '_')}"\r\n'
            'Content-Type: ${image.contentType}\r\n\r\n',
          ),
      ];
      final crlf = Uint8List.fromList(const [13, 10]);
      final tail = utf8.encode('--$boundary--\r\n');
      req.contentLength = [
        for (var i = 0; i < images.length; i++) heads[i].length + images[i].bytes.length + 2,
        tail.length,
      ].fold(0, (a, b) => a + b);
      for (var i = 0; i < images.length; i++) {
        req
          ..add(heads[i])
          ..add(images[i].bytes)
          ..add(crlf);
        onProgress?.call(i + 1, images.length);
        await req.flush();
      }
      req.add(tail);
    });
    final texts = json['texts'];
    if (texts is! List || texts.length != images.length) {
      throw const AiImportException('服务器返回的数据格式不正确', code: 'bad_response');
    }
    return [for (final t in texts) '$t'];
  }

  Future<Map<String, dynamic>> _send(
    String path,
    FutureOr<void> Function(HttpClientRequest req) write,
  ) async {
    const cancelled = AiImportException('已取消', code: 'cancelled');
    if (_closed) throw cancelled;
    final startedAt = DateTime.now();
    final int status;
    final String text;
    try {
      final req = await _client
          .postUrl(Uri.parse('$baseUrl$path'))
          .timeout(const Duration(seconds: 10));
      req.headers.set(HttpHeaders.acceptHeader, 'application/json');
      if (_trial) {
        req.headers.set(AiTrial.deviceHeader, AiTrial.deviceOf(token));
      } else {
        req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
      }
      await write(req);
      final resp = await req.close().timeout(const Duration(seconds: 100));
      status = resp.statusCode;
      text = await utf8.decodeStream(resp).timeout(const Duration(seconds: 15));
    } catch (e) {
      if (_closed) throw cancelled;
      throw switch (e) {
        TimeoutException() => const AiImportException('AI 回复超时，请稍后重试', code: 'timeout'),
        SocketException() => const AiImportException('无法连接服务器，请检查网络后重试', code: 'network'),
        HandshakeException() => const AiImportException('安全连接失败，请检查网络', code: 'network'),
        _ => const AiImportException('网络异常，请稍后重试', code: 'network'),
      };
    }
    if (_closed) throw cancelled;
    Map<String, dynamic>? json;
    try {
      final decoded = jsonDecode(text);
      if (decoded is Map) json = Map<String, dynamic>.from(decoded);
    } on FormatException catch (_) {}
    if (looksLikeRelayCutoff(status, json, DateTime.now().difference(startedAt))) {
      throw AiImportException(relayCutoffMessage, code: 'relay_timeout', statusCode: status);
    }
    if (status == 200) {
      return json ?? (throw const AiImportException('服务器返回的数据格式不正确', code: 'bad_response'));
    }
    final code = '${json?['error'] ?? ''}';
    AiImportException error(String message, String fallback) =>
        AiImportException(message, code: code.isEmpty ? fallback : code, statusCode: status);
    throw switch (status) {
      401 => AiImportException('登录已过期，请到「我的 › 账号」重新登录', code: 'unauthorized', statusCode: status),
      404 when _trial => AiImportException(
        '现在没有免费试用，请登录账号，或到「我的 › AI 渠道」填自己的 AI',
        code: 'not_logged_in',
        statusCode: status,
      ),
      403 when code == 'trial_unknown_app' => error('这个版本不能用免费试用了，请更新 App', code),
      403 when code == 'ai_unknown_app' => error('这个版本不能用这台服务器的 AI 了，请更新 App', code),
      429 when code == 'trial_used_up' => error('免费试用用完了。登录账号，或填自己的 AI 就能接着用；手动记账不受影响。', code),
      429 when code == 'trial_busy' => error('今天免费试用的人太多，明天再来。登录账号或填自己的 AI 可以马上用。', code),
      404 => AiImportException('服务器版本太旧，请先更新家里的服务器', code: 'not_supported', statusCode: status),
      413 => error('内容太多或图片太大，请减少后重试', 'too_large'),
      429 when code == 'ai_quota_exceeded' => error(
        '今天的 AI 额度用完了，明天 0 点恢复。想马上用，可以到「我的 › AI 渠道」填自己的。',
        code,
      ),
      502 => error('AI 没能给出回答，请稍后重试', 'llm_failed'),
      503 when code == 'ai_not_configured' => error('服务器还没配置 AI', code),
      503 => error('AI 服务暂时不可用', 'service_unavailable'),
      504 => error('AI 正忙，请稍后重试', 'timeout'),
      _ => error('服务器返回 $status', 'http_$status'),
    };
  }
}
