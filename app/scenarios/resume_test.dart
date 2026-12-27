import 'dart:io';

import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_manager.dart';
import 'package:chengtuan_ledger/data/repositories/recurring_repository.dart';
import 'package:chengtuan_ledger/ledger_scope.dart';
import 'package:chengtuan_ledger/p2p/p2p_node.dart';
import 'package:flutter/services.dart' show EventChannel;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../test/ledger_test_storage.dart';
import '../test/p2p/p2p_test_helpers.dart' show MemorySecretStore;

void main() {
  testWidgets('R03 启动补账失败后当日回前台应重试', (tester) async {
    const events = EventChannel('cn.rexding.chengtuan/p2p_events');
    tester.binding.defaultBinaryMessenger.setMockStreamHandler(
      events,
      MockStreamHandler.inline(onListen: (_, _) {}),
    );
    // ignore: invalid_use_of_visible_for_testing_member
    SharedPreferences.setMockInitialValues({});
    late DriftLedgerManager m;
    late P2pNode node;
    late Directory tmp;
    await tester.runAsync(() async {
      tmp = await Directory.systemTemp.createTemp('retry_due');
      final prefs = await SharedPreferences.getInstance();
      node = P2pNode(prefs: prefs, secrets: MemorySecretStore());
      Future<DriftLedgerManager> boot() => bootstrapLedgers(
        prefs: prefs,
        storage: TestStorage(tmp),
        onCreated: (m) => node.manager = m,
        backendFactory: (r, mode) =>
            createLedgerBackend(r, mode, prefs: prefs, node: node),
      );
      final first = await boot();
      final db = first.active.db;
      try {
        await RecurringRepository(db).createRule(
          ledgerId: (await db.select(db.ledgers).get()).single.id,
          frequency: RecurringFrequency.daily,
          startDate: DateTime(2024, 2, 29),
          endDate: DateTime(2024, 2, 29),
          type: BillType.expense,
          amountCents: 100,
        );
        await db.customStatement(
          """CREATE TRIGGER block_due BEFORE INSERT ON bills BEGIN SELECT RAISE(ABORT,'stop'); END""",
        );
      } finally {
        await first.close();
      }
      m = await boot();
      final active = m.active.db;
      expect(await active.select(active.bills).get(), isEmpty);
      await active.customStatement('DROP TRIGGER block_due');
    });
    try {
      await tester.pumpWidget(
        LedgerScope(manager: m, node: node, child: const SizedBox()),
      );
      for (final state in [
        AppLifecycleState.inactive,
        AppLifecycleState.paused,
        AppLifecycleState.resumed,
      ]) {
        tester.binding.handleAppLifecycleStateChanged(state);
        await tester.pump();
      }
      // 回前台触发的补账跑在测试的假时钟里，要多推几次才走得完，不然事务停在半路，下面查库会一直等。
      for (var i = 0; i < 30; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
        await tester.pump();
      }
      final count = await tester.runAsync(() async {
        final db = m.active.db;
        for (int i = 0; i < 25; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
          if ((await db.select(db.bills).get()).isNotEmpty) break;
        }
        final n = (await db.select(db.bills).get()).length;
        await m.generateDue();
        expect(await db.select(db.bills).get(), hasLength(1));
        return n;
      });
      expect(count, 1);
    } finally {
      await tester.pumpWidget(const SizedBox());
      await tester.runAsync(() async {
        await m.close();
        node.dispose();
        await pumpEventQueue();
        await tmp.delete(recursive: true);
      });
    }
  });
}
