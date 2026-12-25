import 'package:chengtuan_ledger/ai/brain/amount_check.dart';
import 'package:chengtuan_ledger/ai/local_ocr_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('第几行和发给 AI 的行号对得上；空行、文字里的换行不会让它错位', () {
    final rows = LocalOcrService.parseRows([
      {'text': ' 示例咖啡', 'box': [0, 0, 100, 20]},
      {'text': ' ', 'box': [0, 20, 100, 40]},
      {'text': '实付款\n¥9.90', 'box': [0, 40, 100, 60]},
      {'text': '格式不对', 'box': [1]},
      '乱来的',
    ]);
    expect(rows.map((r) => r.text), ['示例咖啡', '实付款 ¥9.90']);
    expect(rows.last.box.top, 40);
    final text = rows.map((r) => r.text).join('\n');
    expect(ocrLines(text), hasLength(rows.length));
    expect(LocalOcrService.parseRows(null), isEmpty);
  });
}
