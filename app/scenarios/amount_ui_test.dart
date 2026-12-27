import 'dart:io';

import 'package:chengtuan_ledger/app.dart';
import 'package:chengtuan_ledger/core/router/app_router.dart';
import 'package:chengtuan_ledger/core/theme/theme_controller.dart';
import 'package:chengtuan_ledger/core/widgets/svg_asset_cache.dart';
import 'package:chengtuan_ledger/data/providers.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../test/test_fonts.dart';
import 'fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    await loadTestFonts();
    await SvgAssetCache.preload();
  });
  testWidgets('A07 预算输入超出分的整数范围时不能保存为一分钱', (tester) async {
    tester.view.physicalSize = const Size(780, 1688);
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    late ScenarioPhone phone;
    late SharedPreferences prefs;
    await tester.runAsync(() async {
      final dir = await Directory.systemTemp.createTemp('budget_limit');
      addTearDown(() => dir.delete(recursive: true));
      phone = await ScenarioPhone.create(dir, 'budget');
      // ignore: invalid_use_of_visible_for_testing_member
      SharedPreferences.setMockInitialValues({});
      prefs = await SharedPreferences.getInstance();
    });
    final container = ProviderContainer(
      overrides: [
        sharedPreferencesProvider.overrideWithValue(prefs),
        appDatabaseProvider.overrideWithValue(phone.db),
        mediaStoreProvider.overrideWithValue(phone.store),
      ],
    );
    addTearDown(container.dispose);
    Future<void> settle() async {
      for (int i = 0; i < 6; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
      }
      await tester.pumpAndSettle();
    }

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const ChengtuanApp(),
      ),
    );
    await settle();
    container.read(appRouterProvider).push(AppRoutes.settingsBudget);
    await settle();
    for (final key in ['budget-set-overall', 'budget-add-overall']) {
      await tester.tap(find.byKey(ValueKey(key)));
      await tester.pumpAndSettle();
    }
    await tester.enterText(
      find.byKey(const ValueKey('budget-amount-field')),
      '184467440737095516.17',
    );
    await tester.tap(find.byKey(const ValueKey('budget-save')));
    await settle();
    final rows = await tester.runAsync(
      () => phone.db.select(phone.db.budgets).get(),
    );
    expect(rows!.map((b) => b.amount).toList(), isEmpty);
  });
}
