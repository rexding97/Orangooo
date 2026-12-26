import 'package:chengtuan_ledger/core/services/app_info_service.dart';
import 'package:chengtuan_ledger/core/theme/app_themes.dart';
import 'package:chengtuan_ledger/core/theme/theme_controller.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_providers.dart';
import 'package:chengtuan_ledger/features/settings/migration_page.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'ledger_ui_fakes.dart';

class _Info extends AppInfoService {
  final sent = <String>[];

  @override
  Future<AppInfo> load() async =>
      const AppInfo(version: '0.6.5', build: '1', packageName: 'cn.rexding.tuantuan');
  @override
  Future<bool> canReceiveMigration([String? packageName]) async => false;
  @override
  Future<bool> sendMigration({required String path, String? packageName}) async {
    sent.add(path);
    return true;
  }
}

void main() {
  testWidgets('没装新版时点「交给新版」：不打包，说清楚怎么办', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final info = _Info();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          sharedPreferencesProvider.overrideWithValue(prefs),
          appInfoServiceProvider.overrideWithValue(info),
          ledgerManagerProvider.overrideWithValue(FakeLedgerManager([testLedger('a', '家庭账')])),
        ],
        child: MaterialApp(theme: buildAppTheme(appThemes.first), home: const MigrationPage()),
      ),
    );
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const ValueKey('migration-share')));
    await tester.tap(find.byKey(const ValueKey('migration-share')));
    await tester.pumpAndSettle();
    expect(find.textContaining('还没有装能接收账本的新版'), findsOneWidget);
    expect(find.text('打包全部账本并交给新版'), findsOneWidget);
    expect(info.sent, isEmpty);
  });
}
