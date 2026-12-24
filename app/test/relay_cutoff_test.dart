import 'package:flutter_test/flutter_test.dart';
import 'package:chengtuan_ledger/ai/ai_import_models.dart';

void main() {
  test('等了很久才收到非 JSON 的 404/502/504：判定为中转断开', () {
    const long = Duration(seconds: 55);
    for (final status in [404, 502, 503, 504]) {
      expect(looksLikeRelayCutoff(status, null, long), isTrue, reason: '$status');
    }
  });

  test('立刻返回的 404（真的缺接口）或服务端 JSON 错误：不算中转断开', () {
    expect(looksLikeRelayCutoff(404, null, const Duration(milliseconds: 300)), isFalse);
    expect(looksLikeRelayCutoff(502, {'error': 'llm_failed'}, const Duration(seconds: 55)), isFalse);
    expect(looksLikeRelayCutoff(401, null, const Duration(seconds: 55)), isFalse);
    expect(looksLikeRelayCutoff(200, null, const Duration(seconds: 55)), isFalse);
  });
}
