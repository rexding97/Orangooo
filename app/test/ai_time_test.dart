import 'package:chengtuan_ledger/ai/ai_import_models.dart';
import 'package:chengtuan_ledger/ai/ai_time.dart';
import 'package:flutter_test/flutter_test.dart';

// 这些结果和运行测试的机器在哪个时区无关。
void main() {
  test('时区名：东八区保持 Asia/Shanghai，其他时区写偏移', () {
    expect(aiTimezoneName(const Duration(hours: 8)), 'Asia/Shanghai');
    expect(aiTimezoneName(const Duration(hours: -5)), 'UTC-05:00');
    expect(aiTimezoneName(const Duration(hours: 5, minutes: 30)), 'UTC+05:30');
    expect(aiTimezoneName(-const Duration(hours: 3, minutes: 30)), 'UTC-03:30');
    expect(aiTimezoneName(Duration.zero), 'UTC+00:00');
  });

  test('AI 给的时间：不管带哪个时区，都保留原来的钟点', () {
    for (final zone in ['+08:00', '-05:00', '-04:00', '+0530', '']) {
      expect(parseAiTime('2026-07-18T19:42:00$zone'), DateTime(2026, 7, 18, 19, 42), reason: zone);
    }
    expect(parseAiTime('2026-07-18T19:42:00.500+08:00'), DateTime(2026, 7, 18, 19, 42, 0, 500));
    expect(parseAiTime('2026-07-18'), DateTime(2026, 7, 18));
    expect(parseAiTime('2026-07-18T19:42:00Z'), DateTime.utc(2026, 7, 18, 19, 42).toLocal());
    for (final bad in [null, '', '昨天', 5]) {
      expect(parseAiTime(bad), isNull);
    }
  });

  test('识别结果里的账单时间和退款时间都按截图上的钟点', () {
    final d = AiRecognizeDraft.fromJson(const {
      'type': 'expense',
      'amount_cents': 2350,
      'occurred_at': '2026-07-18T19:42:00+08:00',
      'refunded_cents': 300,
      'refunded_at': '2026-07-19T09:05:00-05:00',
    });
    expect(d.occurredAt, DateTime(2026, 7, 18, 19, 42));
    expect(d.refundedAt, DateTime(2026, 7, 19, 9, 5));
  });
}
