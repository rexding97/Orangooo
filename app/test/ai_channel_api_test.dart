import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:chengtuan_ledger/ai/ai_channel.dart';
import 'package:chengtuan_ledger/ai/ai_import_api.dart';
import 'package:chengtuan_ledger/ai/ai_import_models.dart';
import 'package:chengtuan_ledger/ai/brain/ai_brain.dart';
import 'package:chengtuan_ledger/ai/brain/ai_model.dart';

void main() {
  /// 假服务器：按路径回答，并记下请求。
  Future<({String url, List<HttpRequest> requests, List<String> bodies})> serve(
    Map<String, dynamic> Function(String path) answer, {
    int status = 200,
  }) async {
    final requests = <HttpRequest>[];
    final bodies = <String>[];
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((req) async {
      requests.add(req);
      bodies.add(latin1.decode(await req.fold<List<int>>([], (a, b) => a..addAll(b))));
      req.response
        ..statusCode = status
        ..headers.contentType = ContentType.json
        ..write(jsonEncode(answer(req.uri.path)));
      await req.response.close();
    });
    return (url: 'http://127.0.0.1:${server.port}/', requests: requests, bodies: bodies);
  }

  const draft = {
    'type': 'expense',
    'amount_cents': 990,
    'merchant': '示例咖啡',
    'title': '示例咖啡',
    'note': '生椰拿铁',
    'category': '编的/分类',
    'image_indexes': [0],
  };

  test('家庭服务器识别：手机拼好提示词交给 /v1/ai/complete 转发，结果在手机上检查', () async {
    final s = await serve(
      (_) => {
        'content': jsonEncode({'drafts': [draft]}),
        'model': 'deepseek-chat',
      },
    );
    final api = HttpAiImportApi(baseUrl: s.url, token: 'tok');
    addTearDown(api.close);
    final resp = await api.recognizeText(
      context: {'today': '2026-12-19'},
      texts: ['生椰拿铁 实付 9.9 电话 13812345678'],
    );
    expect(s.requests.single.uri.path, '/v1/ai/complete');
    expect(s.requests.single.headers.value(HttpHeaders.authorizationHeader), 'Bearer tok');
    final body = jsonDecode(utf8.decode(latin1.encode(s.bodies.single))) as Map;
    expect(body['system'], contains('账单整理助手'));
    expect(body['user'], allOf(contains('实付 9.9'), contains('〔手机号 尾号5678〕'), isNot(contains('13812345678'))));
    expect(resp.model, 'deepseek-chat');
    expect(resp.drafts.single.title, '生椰拿铁', reason: '标题不能是店名');
    expect(resp.drafts.single.category, isNull, reason: '名单里没有的分类不要');
  });

  test('手机认不出文字：图片先传给 /v1/ai/ocr 认字，再走同一套识别', () async {
    final s = await serve(
      (path) => path == '/v1/ai/ocr'
          ? {'texts': ['实付 9.9', '']}
          : {'content': jsonEncode({'drafts': [draft]}), 'model': 'm'},
    );
    final api = HttpAiImportApi(baseUrl: s.url, token: 'tok');
    addTearDown(api.close);
    final progress = <int>[];
    final resp = await api.recognize(
      context: const {},
      images: [
        for (final n in ['a"\n.jpg', 'b.png'])
          AiUploadImage(filename: n, bytes: Uint8List.fromList([1, 2, 3]), contentType: 'image/jpeg'),
      ],
      onProgress: (sent, _) => progress.add(sent),
    );
    expect(s.requests.map((r) => r.uri.path), ['/v1/ai/ocr', '/v1/ai/complete']);
    expect(s.bodies.first, contains('filename="a__.jpg"'));
    expect('name="images"'.allMatches(s.bodies.first), hasLength(2));
    expect(progress, [1, 2]);
    expect(resp.unassignedImageIndexes, [1]);
  });

  test('家庭服务器的错误说人话；关闭后按取消处理', () async {
    Future<AiImportException> fail(int status, [String code = '']) async {
      final s = await serve((_) => {'error': code}, status: status);
      final model = ServerAiModel(baseUrl: s.url, token: 't');
      try {
        await model.complete('s', 'u');
      } on AiImportException catch (e) {
        return e;
      } finally {
        model.close();
      }
      throw StateError('应当报错');
    }

    expect((await fail(401)).code, 'unauthorized');
    expect((await fail(404)).message, contains('服务器版本太旧'));
    expect((await fail(502, 'llm_failed')).code, 'llm_failed');
    expect((await fail(503, 'ai_not_configured')).message, contains('还没配置 AI'));
    final closed = ServerAiModel(baseUrl: 'http://127.0.0.1:1', token: 't')..close();
    await expectLater(
      closed.complete('s', 'u'),
      throwsA(isA<AiImportException>().having((e) => e.isCancelled, 'cancelled', isTrue)),
    );
  });

  test('DirectAiClient 走自己的 OpenAI 兼容渠道并支持 400 去掉 response_format 重试', () async {
    var calls = 0;
    String? auth;
    String? path;
    final bodies = <Map<String, dynamic>>[];
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((req) async {
      calls++;
      path = req.uri.path;
      auth = req.headers.value(HttpHeaders.authorizationHeader);
      final body = jsonDecode(await utf8.decoder.bind(req).join()) as Map<String, dynamic>;
      bodies.add(body);
      if (calls == 1) {
        req.response.statusCode = 400;
        req.response.write(jsonEncode({'error': {'message': 'response_format unsupported'}}));
      } else if (calls == 2) {
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode({
          'choices': [
            {'message': {'content': '{"reply":"你好","actions":[],"final":true}'}}
          ]
        }));
      } else {
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode({
          'choices': [
            {
              'message': {
                'content': jsonEncode({
                  'reply': '查询一下',
                  'actions': [
                    {
                      'id': 'a1',
                      'name': 'bill.find',
                      'arguments': {'keyword': '奶茶'},
                      'summary': '查奶茶账单'
                    },
                    {
                      'id': 'a2',
                      'name': 'ledger.delete',
                      'arguments': {},
                      'summary': '非法动作'
                    }
                  ],
                  'final': false,
                })
              }
            }
          ]
        }));
      }
      await req.response.close();
    });
    final client = DirectAiClient(AiChannelSettings(
      mode: 'custom',
      baseUrl: 'http://127.0.0.1:${server.port}',
      apiKey: 'sk-own',
      model: 'my-model',
    ));
    addTearDown(client.close);
    final content = await client.complete('system', 'user');
    expect(calls, 2);
    expect(path, '/chat/completions');
    expect(auth, 'Bearer sk-own');
    expect(bodies.first['model'], 'my-model');
    expect(bodies.first.containsKey('response_format'), isTrue);
    expect(bodies.last.containsKey('response_format'), isFalse);
    final decoded = jsonDecode(content) as Map<String, dynamic>;
    expect(decoded['reply'], '你好');

    final turn = await assistantTurn(
      client,
      context: const {},
      messages: const [
        {'role': 'user', 'content': '查一下奶茶'}
      ],
      observations: const [],
    );
    expect(turn.actions.length, 1);
    expect(turn.actions.single.name, 'bill.find');
    expect(turn.actions.single.risk, 'L0');
    expect(turn.finalTurn, isFalse);
  });
}
