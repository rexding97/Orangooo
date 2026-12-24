import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:chengtuan_ledger/core/theme/app_themes.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/features/reimburse/reimburse_editor.dart';

void main() {
  testWidgets('报销弹窗：已退款时默认金额 = 账单金额 − 已退款，超出时提示还能报销多少', (tester) async {
    ReimburseDraft? result;
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          theme: buildAppTheme(appThemes.first),
          home: Scaffold(
            body: Builder(
              builder: (context) => Center(
                child: TextButton(
                  key: const ValueKey('open'),
                  onPressed: () async {
                    result = await showReimburseEditor(
                      context,
                      billAmountCents: 10000,
                      refundedCents: 3000,
                      initialStatus: ReimburseStatus.pending,
                    );
                  },
                  child: const Text('open'),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.byKey(const ValueKey('open')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('reimburse-status-done')));
    await tester.pumpAndSettle();

    final field = find.byKey(const ValueKey('reimburse-amount-field'));
    expect(tester.widget<TextField>(field).controller!.text, '70.00');

    await tester.enterText(field, '80');
    await tester.tap(find.byKey(const ValueKey('reimburse-save')));
    await tester.pumpAndSettle();
    expect(find.text('已退款 ¥30.00，最多还能报销 ¥70.00'), findsOneWidget);
    expect(result, isNull);

    await tester.enterText(field, '70');
    await tester.tap(find.byKey(const ValueKey('reimburse-save')));
    await tester.pumpAndSettle();
    expect(result?.status, ReimburseStatus.done);
    expect(result?.amountCents, 7000);
  });
}
