import 'dart:async';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:chengtuan_ledger/core/theme/app_themes.dart';
import 'package:chengtuan_ledger/core/widgets/svg_asset_cache.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_contracts.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_providers.dart';
import 'package:chengtuan_ledger/data/media/media_store.dart';
import 'package:chengtuan_ledger/data/providers.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/repositories/models.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
import 'package:chengtuan_ledger/features/bills/bill_collection_view.dart';

import 'test_fonts.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    await loadTestFonts();
    await SvgAssetCache.preload();
  });

  testWidgets('换账户不留上一个账户的明细；同一账户换范围时先留着原来的', (tester) async {
    late List<BillListItem> rows;
    late int first, second;
    await tester.runAsync(() async {
      final db = AppDatabase(NativeDatabase.memory(), deviceId: 'collection');
      await seedIfNeeded(db, now: DateTime(2026, 12, 1));
      final accounts = await db.select(db.accounts).get();
      (first, second) = (accounts.first.id, accounts.last.id);
      final repo = BillRepository(db);
      await repo.createBill(
        ledgerId: accounts.first.ledgerId,
        type: BillType.expense,
        amountCents: 1200,
        occurredAt: DateTime.now(),
        accountId: first,
        title: '团子的零食',
      );
      rows = await repo.getAllItems();
      await db.close();
    });
    // 只有第一个账户的「本月」马上有数据，其余一直在读。
    final pending = StreamController<List<BillListItem>>.broadcast();
    addTearDown(pending.close);
    final selected = ValueNotifier(first);
    addTearDown(selected.dispose);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          mediaStoreProvider.overrideWithValue(MediaStore(Directory.systemTemp)),
          ledgerIdentityProvider.overrideWithValue(LedgerIdentity.local),
          categoriesProvider.overrideWith((ref) => Stream.value([])),
          collectionBillsProvider.overrideWith(
            (ref, arg) => arg.accountId == first && arg.start.year != 2000 ? Stream.value(rows) : pending.stream,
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
    await tester.tap(find.byKey(const ValueKey('collection-range-all')));
    await tester.pump();
    expect(old, findsOneWidget);
    expect(find.text('更新中…'), findsOneWidget);
    expect(find.byKey(const ValueKey('collection-expense')), findsNothing);
    expect(old.hitTestable(), findsNothing);
    selected.value = second;
    await tester.pump();
    expect(old, findsNothing);
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
  });
}
