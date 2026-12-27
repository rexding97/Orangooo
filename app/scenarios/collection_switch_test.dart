import 'dart:async';
import 'dart:io';

import 'package:chengtuan_ledger/core/theme/app_themes.dart';
import 'package:chengtuan_ledger/core/widgets/svg_asset_cache.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_contracts.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_providers.dart';
import 'package:chengtuan_ledger/data/providers.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/repositories/models.dart';
import 'package:chengtuan_ledger/features/bills/bill_collection_view.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../test/test_fonts.dart';
import 'fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    await loadTestFonts();
    await SvgAssetCache.preload();
  });
  testWidgets('U02 复用集合组件切换账户时，新数据到达前不显示旧账户明细', (tester) async {
    late ScenarioPhone phone;
    late List<BillListItem> rows;
    late int first, second;
    await tester.runAsync(() async {
      final tmp = await Directory.systemTemp.createTemp('switch_');
      addTearDown(() => tmp.delete(recursive: true));
      phone = await ScenarioPhone.create(tmp, 'local');
      final db = phone.db;
      final accounts = await db.select(db.accounts).get();
      first = accounts.first.id;
      second = accounts.last.id;
      expect(first, isNot(second));
      final repo = BillRepository(db);
      await repo.createBill(
        ledgerId: accounts.first.ledgerId,
        type: BillType.expense,
        amountCents: 1200,
        occurredAt: DateTime.now(),
        accountId: first,
        title: '旧账户明细',
      );
      rows = await repo.getAllItems();
    });
    final pending = StreamController<List<BillListItem>>();
    addTearDown(pending.close);
    final selected = ValueNotifier(first);
    addTearDown(selected.dispose);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          mediaStoreProvider.overrideWithValue(phone.store),
          ledgerIdentityProvider.overrideWithValue(LedgerIdentity.local),
          categoriesProvider.overrideWith((ref) => Stream.value([])),
          collectionBillsProvider.overrideWith(
            (ref, arg) =>
                arg.accountId == first ? Stream.value(rows) : pending.stream,
          ),
        ],
        child: MaterialApp(
          theme: buildAppTheme(appThemeSpecs.values.first),
          home: Scaffold(
            body: ValueListenableBuilder<int>(
              valueListenable: selected,
              builder: (_, id, child) => BillCollectionView(accountId: id),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final old = find.byKey(ValueKey('collection-bill-${rows.single.bill.id}'));
    expect(old, findsOneWidget);
    selected.value = second;
    await tester.pump();
    expect(
      tester
          .widget<BillCollectionView>(find.byType(BillCollectionView))
          .accountId,
      second,
    );
    final stale = old.evaluate().length;
    pending.add([]);
    await tester.pumpAndSettle();
    expect(old, findsNothing);
    expect(stale, 0);
  });
}
