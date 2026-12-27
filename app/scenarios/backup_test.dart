import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:chengtuan_ledger/data/backup/ledger_backup.dart';
import 'package:chengtuan_ledger/data/cloud_backup/backup_crypto.dart';
import 'package:chengtuan_ledger/data/cloud_backup/cloud_backup.dart';
import 'package:chengtuan_ledger/data/cloud_backup/webdav_client.dart';
import 'package:chengtuan_ledger/data/repositories/attachment_repository.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../test/fake_webdav.dart';
import 'fixture.dart';

void main() {
  late Directory tmp;
  late FakeWebDav server;
  final key = BackupKey.generate(Random(7));

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('cloud_backup_');
    server = await FakeWebDav.start();
  });
  tearDown(() async {
    await server.close();
    tmp.deleteSync(recursive: true);
  });

  CloudBackup cloud([BackupKey? k]) {
    final dav = WebDavClient(baseUrl: server.url, username: 'u', password: 'p');
    addTearDown(dav.close);
    return CloudBackup(dav: dav, key: k ?? key);
  }

  Future<ScenarioPhone> restoreLatest() async {
    final b = await ScenarioPhone.create(tmp, 'two', seed: false);
    final zip = File(p.join(tmp.path, 'copy.zip'));
    final id = (await cloud().ledgers()).single.uuid;
    await cloud().downloadSnapshot(
      id,
      (await cloud().snapshots(id)).first,
      zip,
    );
    await LedgerBackupService(db: b.db, mediaStore: b.store).importFile(
      zip,
      asNew: const RestoreAsNew(ledgerUuid: 'restored', name: '恢复'),
    );
    return b;
  }

  test('S01 只删最新快照后应重新上传', () async {
    final a = await ScenarioPhone.create(tmp, 'review');
    await a.bill('A', 111);
    await cloud().backup(
      db: a.db,
      mediaStore: a.store,
      now: DateTime.utc(2026, 12, 19),
    );
    await a.bill('B', 222);
    await cloud().backup(
      db: a.db,
      mediaStore: a.store,
      now: DateTime.utc(2026, 12, 20),
    );
    final snapshots =
        server.files.keys.where((k) => k.contains('/snapshots/')).toList()
          ..sort();
    expect(snapshots.length, 2);
    server.files.remove(snapshots.last);
    final state = await cloud().backup(
      db: a.db,
      mediaStore: a.store,
      now: DateTime.utc(2026, 12, 21),
    );
    debugPrint(
      'lastOk=${state.lastOk} snapshots=${server.files.keys.where((k) => k.contains("/snapshots/")).map((s) => s.split("/").last)}',
    );
    final b = await restoreLatest();
    final bills = await b.db.select(b.db.bills).get();
    expect(bills.map((bill) => bill.amount), unorderedEquals([111, 222]));
  });
  test('S02 上传快照时移除附件，恢复仍应完整', () async {
    final a = await ScenarioPhone.create(tmp, 'one');
    await a.bill('A', 123);
    final att = (await a.db.select(a.db.attachments).get()).single;
    server.wait = (m, path) {
      if (m == 'PUT' && path.contains('/snapshots/')) {
        server.wait = null;
        return AttachmentRepository(a.db).removeAttachment(att.id);
      }
      return null;
    };
    final state = await cloud().backup(db: a.db, mediaStore: a.store);
    expect(server.wait, isNull);
    final b = await restoreLatest();
    final result = await cloud().restoreImages(db: b.db, mediaStore: b.store);
    debugPrint(
      'backup images=${state.images} pending=${state.pending} thumbOnly=${state.thumbOnly} restored missing=${result.missing}',
    );
    expect(result.missing, 0);
  });

  test('S04 本机无原图时不能把截断文件判为完整', () async {
    final a = await ScenarioPhone.create(tmp, 'one');
    await a.bill('A', 123);
    await cloud().backup(db: a.db, mediaStore: a.store);
    final k = server.files.keys.singleWhere((k) => k.contains('/blobs/o/'));
    server.files[k] = Uint8List(12);
    final att = (await a.db.select(a.db.attachments).get()).single;
    await a.store.originalFile(att.originalPath).delete();
    var fetch = 0;
    final result = await cloud().backup(
      db: a.db,
      mediaStore: a.store,
      now: DateTime.now().add(const Duration(days: 40)),
      fetchOriginal: (sha) async {
        fetch++;
        return null;
      },
    );
    debugPrint(
      'after recheck: fetch=$fetch pending=${result.pending} thumbOnly=${result.thumbOnly}',
    );
    final images = await cloud().restoreImages(db: a.db, mediaStore: a.store);
    debugPrint('missing=${images.missing} damaged=${images.damaged}');
    expect(images.damaged + images.missing, 1);
    expect(result.thumbOnly, 1);
  });
}
