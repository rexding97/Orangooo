import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_contracts.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/sync/convert/convert_contracts.dart';
import 'package:chengtuan_ledger/sync/convert/ledger_converter.dart';
import 'package:chengtuan_ledger/sync/convert/moved_ledger.dart';
import 'package:chengtuan_ledger/sync/server_ledgers.dart';
import 'package:chengtuan_ledger/sync/sync_models.dart';
import 'package:chengtuan_ledger/sync/sync_service.dart';
import 'package:flutter_test/flutter_test.dart';

import 'convert_test_helpers.dart';

const _url = 'http://127.0.0.1:1';

void main() {
  late ConvertServer server;
  late Phone a, b;
  late ServerBook book;
  late String newId, other, otherName;

  /// 甲、乙各有一份直连账本，乙在最后一次同步之后又改过；甲转到服务器，乙用邀请码加入。
  setUp(() async {
    server = ConvertServer()
      ..account('demo')
      ..account('guest', book: '客人家');
    a = await Phone.boot(server);
    await fillLedger(a);
    final converter = DriftLedgerConverter(manager: a.manager, p2p: FakeP2pPort(), apiFactory: server);
    await converter.convert('main', LedgerMode.p2p).drain<void>();
    final second = (await a.db.select(a.db.members).get()).firstWhere((m) => !m.isDefault);
    other = second.uuid;
    otherName = second.name;
    // 乙这份和甲一样，只是「我」是另一位。
    b = await Phone.boot(server, root: a.freeze());
    await b.db.customStatement("UPDATE members SET is_default = (uuid = '$other')");
    await b.db.customStatement("UPDATE sync_meta SET value = '$other' WHERE key = 'p2p_member_uuid'");
    await b.db.customStatement("UPDATE p2p_clock SET replica_id = 'replica-b'");

    await converter
        .convert(
          'main',
          LedgerMode.server,
          server: server.target('demo', url: _url),
        )
        .drain<void>();
    await a.ready();
    book = server.books.values.last;
  });

  tearDown(() async {
    await a.dispose();
    await b.dispose();
  });

  Future<List<String>> query(AppDatabase db, String sql) async => [
    for (final r in await db.customSelect(sql).get()) r.data.values.join('|'),
  ];

  Future<void> later(String sql) => b.db.customStatement(
    sql.replaceAll('NOW', '${DateTime.now().millisecondsSinceEpoch ~/ 1000 + 100}'),
  );

  Future<void> join() async {
    final first = await b.manager.create(name: '客人家', mode: LedgerMode.local);
    await b.manager.activate(first.localId);
    await b.ready();
    await b.service.login(serverUrl: _url, username: 'guest', password: 'pass');
    newId = (await ServerLedgers(manager: b.manager, remote: () => b.service.remoteForTest).join('CODE-${book.ledgerUuid}')).localId;
    await b.manager.activate(newId);
    await b.ready();
    expect(b.ledger.mode, LedgerMode.server);
  }

  MovedLedger moved() => MovedLedger(manager: b.manager, apiFactory: server);

  test('选好自己是谁：历史账单挂到新编号，没同步的改动、新增、删除都补传；再做一次没有变化', () async {
    await later("UPDATE bills SET merchant = '乙后来改的', updated_at = NOW, rev = rev + 1 WHERE merchant = '店1'");
    await later("UPDATE bills SET deleted_at = NOW, updated_at = NOW, rev = rev + 1 WHERE merchant = '店2'");
    final added = await BillRepository(b.db).createBill(
      ledgerId: 1,
      type: (await b.db.select(b.db.bills).get()).first.type,
      amountCents: 77,
      occurredAt: DateTime(2026, 12, 9),
      merchant: '乙新记的',
      memberId: (await b.db.select(b.db.members).get()).firstWhere((m) => m.uuid == other).id,
    );
    expect(added, isPositive);
    await join();
    final old = await dumpLedger((await b.manager.open('main')).db);

    final plan = await moved().plan(oldId: 'main', newId: newId);
    expect(plan.members, {other: otherName});
    expect(plan.suggested, other);
    await moved().claim(oldId: 'main', newId: newId, memberUuid: plan.suggested);
    expect(b.service.pendingCount, 0);

    final mine = book.members['guest']!;
    final bills = {for (final r in book.recordsForTable('bills')) r.data['merchant']: r};
    expect(bills['乙后来改的']!.data['member_uuid'], mine);
    expect(bills['乙新记的']!.data['member_uuid'], mine);
    expect(bills['店2']!.isDeleted, isTrue);
    expect(book.recordsForTable('bills').where((r) => !r.isDeleted && r.data['member_uuid'] == other), isEmpty);
    final gone = book.records[other]!.record;
    expect((gone.isDeleted, gone.data['replaced_by']), (true, mine));
    expect(book.records[mine]!.record.data['name'], otherName);
    expect(await dumpLedger((await b.manager.open('main')).db), old);

    // 甲同步后看到的一样。
    await a.service.syncNow();
    expect(a.service.state, SyncState.idle, reason: a.service.lastError);
    const shape =
        'SELECT b.uuid, b.merchant, m.uuid FROM bills b LEFT JOIN members m ON m.id = b.member_id '
        'WHERE b.deleted_at IS NULL ORDER BY b.uuid';
    expect(await query(a.db, shape), await query(b.db, shape));
    expect(
      await query(a.db, 'SELECT uuid FROM members WHERE deleted_at IS NULL ORDER BY uuid'),
      ([mine, book.members['demo']!]..sort()),
    );

    final seq = book.seq;
    final again = await moved().plan(oldId: 'main', newId: newId);
    expect(again.members.keys, [other]);
    await moved().claim(oldId: 'main', newId: newId, memberUuid: other);
    expect(book.seq, seq);
  });

  test('服务器上更新的不被旧改动盖掉；都不是我也能补传', () async {
    await b.db.customStatement(
      "UPDATE bills SET merchant = '乙早先改的', updated_at = updated_at + 1, rev = rev + 1 WHERE merchant = '店0'",
    );
    final id = (await a.db.select(a.db.bills).get()).firstWhere((x) => x.merchant == '店0').id;
    await a.db.customStatement(
      "UPDATE bills SET merchant = '甲最后改的', updated_at = updated_at + 500, rev = rev + 1 WHERE id = $id",
    );
    await a.service.syncNow();
    await join();
    await moved().claim(oldId: 'main', newId: newId, memberUuid: null);
    final names = book.recordsForTable('bills').map((r) => r.data['merchant']);
    expect(names, contains('甲最后改的'));
    expect(names, isNot(contains('乙早先改的')));
    expect(book.records[other]!.record.isDeleted, isFalse);
  });

  test('中途断网：再做一次就能接上；别人选过的不能再选；不相干的账本不能接', () async {
    await join();
    server.onCall = (c) async {
      if (c == 'push') throw const SyncOfflineException();
    };
    await expectLater(
      moved().claim(oldId: 'main', newId: newId, memberUuid: other),
      throwsA(isA<ConvertException>()),
    );
    expect(book.records[other]!.record.isDeleted, isFalse);
    server.onCall = null;
    await moved().claim(oldId: 'main', newId: newId, memberUuid: other);
    expect(book.recordsForTable('bills').where((r) => !r.isDeleted && r.data['member_uuid'] == other), isEmpty);

    final me = (await query((await b.manager.open('main')).db, 'SELECT uuid FROM members WHERE is_default = 0')).first;
    await expectLater(
      moved().claim(oldId: 'main', newId: newId, memberUuid: me),
      throwsA(isA<ConvertException>().having((e) => e.message, 'm', contains('别人'))),
    );
    final unrelated = await b.manager.create(name: '别的', mode: LedgerMode.local);
    await expectLater(
      moved().plan(oldId: unrelated.localId, newId: newId),
      throwsA(isA<ConvertException>().having((e) => e.message, 'm', contains('不是同一本'))),
    );
  });
}
