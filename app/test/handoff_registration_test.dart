import 'dart:io';

import 'package:chengtuan_ledger/data/backup/handoff.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_contracts.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_manager.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_preferences.dart';
import 'package:chengtuan_ledger/sync/sync_backend.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'ledger_test_storage.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const native = MethodChannel('orangooo/handoff');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late TestStorage target;
  late HandoffChannel channel;
  late HandoffTicket ticket;
  late DriftLedgerManager manager;
  late SharedPreferences prefs;
  late File archive;
  late String sourceUuid;
  late bool loseReply;
  late String? committed;
  late String phase;

  Future<DriftLedgerManager> open(TestStorage storage) =>
      bootstrapLedgers(storage: storage, prefs: prefs, backendFactory: (_, _) => LocalBackend());

  Future<HandoffPreview> preview() async {
    final p = await manager.previewHandoff(channel, ticket);
    addTearDown(p.dispose);
    return p;
  }

  setUp(() async {
    final root = await Directory.systemTemp.createTemp('handoff_test_');
    final source = TestStorage(Directory('${root.path}/source'));
    target = TestStorage(Directory('${root.path}/target'));
    archive = File('${root.path}/archive.zip');
    phase = 'idle';
    committed = null;
    loseReply = false;
    messenger.setMockMethodCallHandler(native, (call) async {
      final args = call.arguments as Map?;
      switch (call.method) {
        case 'publish':
          await File(args!['path']).copy(archive.path);
          ticket = HandoffTicket(args['session'], args['digest']);
          phase = 'ready';
        case 'receive':
          await archive.copy(args!['path']);
        case 'commit':
          if (phase == 'idle') throw PlatformException(code: 'cancelled');
          expect(args!['digest'], ticket.digest);
          committed ??= args['target'];
          expect(args['target'], committed);
          phase = 'committed';
          if (loseReply) throw PlatformException(code: 'lost');
        case 'status':
          return {'phase': phase, 'session': phase == 'idle' ? '' : ticket.session};
      }
      return null;
    });
    addTearDown(() async {
      messenger.setMockMethodCallHandler(native, null);
      await root.delete(recursive: true);
    });
    SharedPreferences.setMockInitialValues({'device.id': 'source', 'default_account_id_v1': 42});
    prefs = await SharedPreferences.getInstance();
    final old = await open(source);
    sourceUuid = old.ledgers.single.ledgerUuid!;
    final second = await old.create(name: '历史', mode: LedgerMode.local);
    await old.setState(second.localId, LedgerState.archived);
    await old.close();
    await HandoffChannel(storage: source).publish(prefs);
    SharedPreferences.setMockInitialValues({'device.id': 'dest', 'default_account_id_v1': 29});
    prefs = await SharedPreferences.getInstance();
    channel = HandoffChannel(storage: target);
    manager = await open(target);
    addTearDown(() => manager.close());
  });

  test('已移交但回执丢失，重开后整批登记一次，保留编号、归档和独立偏好', () async {
    final p = await preview();
    loseReply = true;
    await expectLater(manager.acceptHandoff(channel, p), throwsA(isA<PlatformException>()));
    expect(phase, 'committed');
    expect(manager.ledgers, hasLength(1));
    await manager.close();
    manager = await open(target);
    expect(manager.ledgers, hasLength(1));
    loseReply = false;
    final retried = await preview();
    final added = await manager.acceptHandoff(channel, retried);
    expect(added.first.ledgerUuid, sourceUuid);
    expect(added.last.state, LedgerState.archived);
    expect(LedgerPreferences.scope(prefs, added.first.localId).getInt('default_account_id_v1'), 42);
    expect(prefs.getInt('default_account_id_v1'), 29);
    expect(prefs.getString('device.id'), 'dest');
    expect((await manager.acceptHandoff(channel, retried)).first.localId, added.first.localId);
    expect(manager.ledgers, hasLength(3));
  });

  test('第二本写满磁盘不移交，清理后可重试', () async {
    final p = await preview();
    var n = 0;
    target.beforeMedia = (_) async {
      if (++n == 2) throw const FileSystemException('空间不足');
    };
    await expectLater(manager.acceptHandoff(channel, p), throwsA(isA<FileSystemException>()));
    expect(manager.ledgers, hasLength(1));
    expect(phase, 'ready');
    target.beforeMedia = null;
    expect(await manager.acceptHandoff(channel, p), hasLength(2));
  });

  test('旧端取消后不能登记旧预览，暂存可回收', () async {
    final p = await preview();
    phase = 'idle';
    await expectLater(manager.acceptHandoff(channel, p), throwsA(isA<PlatformException>()));
    await manager.discardCancelledHandoff(channel);
    expect(manager.ledgers, hasLength(1));
    expect(target.docs.listSync().where((e) => e.path.contains('/ledger_')), isEmpty);
    expect(committed, isNull);
  });

  test('已有同 UUID 时保留原账并拒绝交接', () async {
    await manager.create(name: '另一份', mode: LedgerMode.local, ledgerUuid: sourceUuid);
    await expectLater(manager.acceptHandoff(channel, await preview()), throwsA(isA<HandoffError>()));
    expect(manager.ledgers, hasLength(2));
    expect(committed, isNull);
  });

  test('重启只在核验通过且待核验标记已清除后恢复写入', () async {
    final book = await manager.create(
      name: '待接回', mode: LedgerMode.server, state: LedgerState.handoff,
    );
    Future<LedgerState> restart() async {
      await manager.close();
      manager = await open(target);
      await manager.open(book.localId);
      return manager.ledgers.singleWhere((b) => b.localId == book.localId).state;
    }

    final db = (await manager.open(book.localId)).db;
    await db.customStatement("INSERT INTO sync_meta VALUES ('handoff_verified', '0')");
    expect(await restart(), LedgerState.handoff);
    final pending = (await manager.open(book.localId)).db;
    await pending.customStatement(
      "INSERT OR REPLACE INTO sync_meta VALUES ('handoff_verified', '1'), ('handoff_pending', '1')",
    );
    await expectLater(manager.setState(book.localId, LedgerState.ready), throwsStateError);
    expect(await restart(), LedgerState.handoff);
    final verified = (await manager.open(book.localId)).db;
    await verified.customStatement("DELETE FROM sync_meta WHERE key = 'handoff_pending'");
    expect(await restart(), LedgerState.ready);
  });

  test('传输内容被截断时不进入预览', () async {
    await archive.writeAsString('short');
    await expectLater(preview(), throwsA(isA<HandoffError>()));
    expect(manager.ledgers, hasLength(1));
    expect(committed, isNull);
  });
}
