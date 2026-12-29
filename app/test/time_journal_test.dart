// 手账版式：文字绕着贴在角上的照片排。
import 'package:chengtuan_ledger/features/time/journal_text.dart';
import 'package:chengtuan_ledger/features/time/journal_widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'test_fonts.dart';

const _body = TextStyle(fontSize: 15, height: 1.6);
const _title = TextStyle(fontSize: 18, fontWeight: FontWeight.w900, height: 1.3);
const _float = Size(140, 150);

Future<List<Text>> _pump(WidgetTester tester, {required String body, String title = '', double width = 320, double scale = 1}) async {
  await tester.pumpWidget(MaterialApp(
    home: MediaQuery(
      data: MediaQueryData(textScaler: TextScaler.linear(scale)),
      child: Scaffold(
        body: Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: width,
            child: FloatAround(
              float: const SizedBox(key: ValueKey('float'), width: 140, height: 150),
              floatSize: _float, onRight: false,
              title: title, titleStyle: _title, body: body, bodyStyle: _body,
            ),
          ),
        ),
      ),
    ),
  ));
  expect(tester.takeException(), isNull);
  return tester.widgetList<Text>(find.byType(Text)).toList();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(loadTestFonts);

  test('时间照随手写的说法，分钟只说个大概', () {
    String at(int h, int m) => casualTime(DateTime(2026, 12, 30, h, m));
    expect(at(15, 3), '下午三点');
    expect(at(15, 20), '下午三点多');
    expect(at(15, 30), '下午三点半');
    expect(at(15, 50), '下午快四点');
    expect(at(23, 55), '晚上快十二点');
    expect(at(0, 10), '凌晨十二点多');
    expect(at(12, 30), '中午十二点半');
    expect(at(2, 0), '凌晨两点');
    expect(at(9, 30), '上午九点半');
  });

  test('日期用最顺口的叫法：今天、昨天、周几，再早才写几月几号，往年带年份', () {
    final today = DateTime(2026, 12, 30);
    (String, String) day(int y, int m, int d) => casualDay(DateTime(y, m, d), today);
    expect(day(2026, 12, 30), ('今天', '12.30 周三'));
    expect(day(2026, 12, 29), ('昨天', '12.29 周二'));
    expect(day(2026, 12, 28), ('前天', '12.28 周一'));
    expect(day(2026, 12, 26), ('周六', '12.26'));
    expect(day(2026, 12, 24), ('周四', '12.24'));
    // 满一周就不再叫周几，免得和这周的同一天弄混。
    expect(day(2026, 12, 23), ('12月23日', '周三'));
    expect(day(2025, 12, 30), ('2025.12.30', '周二'));
    // 补记到以后的日子不会被叫成「今天」。
    expect(day(2026, 12, 31).$1, '12月31日');
  });

  testWidgets('短文字全部排在照片旁边，不拆开', (tester) async {
    final texts = await _pump(tester, body: '风刚刚好。');
    expect([for (final t in texts) t.data], ['风刚刚好。']);
    // 文字在照片右边，同一行。
    expect(tester.getTopLeft(find.text('风刚刚好。')).dx, greaterThan(140));
  });

  testWidgets('长文字先排满照片旁边，剩下的接在照片下面铺满整行，一个字都不少', (tester) async {
    final body = '赶上了最后一片郁金香。和团子坐在树下，分完了两份三明治，风刚刚好。' * 4;
    final texts = await _pump(tester, body: body, title: '风车下的春日野餐');
    expect(texts, hasLength(3));
    final [title, beside, below] = texts;
    expect(title.data, '风车下的春日野餐');
    expect('${beside.data}${below.data}', body);
    final float = tester.getRect(find.byKey(const ValueKey('float')));
    final besideRect = tester.getRect(find.text(beside.data!));
    final belowRect = tester.getRect(find.text(below.data!));
    // 旁边那段没有伸到照片下沿以下；下面那段从照片下面开始，左边顶到头。
    expect(besideRect.bottom, lessThanOrEqualTo(float.bottom + 2));
    expect(besideRect.left, greaterThan(float.right));
    expect(belowRect.top, greaterThanOrEqualTo(float.bottom - 2));
    expect(belowRect.left, float.left);
    // 旁边不能空着一大截：差不到一行。
    expect(float.bottom - besideRect.bottom, lessThan(15 * 1.6 + 2));
  });

  testWidgets('旁边剩不下几个字时，照片在上、文字在下，不硬挤', (tester) async {
    final texts = await _pump(tester, body: '赶上了最后一片郁金香。' * 3, title: '野餐', width: 250, scale: 2);
    final float = tester.getRect(find.byKey(const ValueKey('float')));
    for (final t in texts) {
      final rect = tester.getRect(find.text(t.data!));
      expect(rect.top, greaterThanOrEqualTo(float.bottom), reason: t.data);
    }
  });
}
