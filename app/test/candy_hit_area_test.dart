import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:chengtuan_ledger/core/theme/app_themes.dart';
import 'package:chengtuan_ledger/core/widgets/candy_widgets.dart';

void main() {
  testWidgets('CandyIconButton：视觉 32dp，触控区域扩大到 44dp', (tester) async {
    var taps = 0;
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          theme: buildAppTheme(appThemes.first),
          home: Scaffold(
            body: Center(
              child: CandyIconButton(
                key: const ValueKey('btn'),
                icon: Icons.search,
                size: 32,
                onTap: () => taps++,
              ),
            ),
          ),
        ),
      ),
    );
    final rect = tester.getRect(find.byKey(const ValueKey('btn')));
    expect(rect.width, 32, reason: '布局大小不变');
    await tester.tapAt(rect.centerRight + const Offset(5, 0));
    await tester.pumpAndSettle();
    expect(taps, 1, reason: '按钮外 5dp 仍能点中');
    await tester.tapAt(rect.topCenter - const Offset(0, 5));
    await tester.pumpAndSettle();
    expect(taps, 2);
    await tester.tapAt(rect.centerRight + const Offset(10, 0));
    await tester.pumpAndSettle();
    expect(taps, 2, reason: '超过 6dp 不算');
  });
}
