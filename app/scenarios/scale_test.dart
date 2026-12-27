import 'dart:io';

import 'package:chengtuan_ledger/p2p/session/blob_store.dart';
import 'package:chengtuan_ledger/p2p/session/drift_blob_references.dart';
import 'package:chengtuan_ledger/sync/sync_engine.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_test/flutter_test.dart';

import 'fixture.dart';

void main() {
  late Directory tmp;
  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('ledger_bench');
  });
  tearDown(() => tmp.delete(recursive: true));
  test('P02 单条出队', () async {
    final a = await ScenarioPhone.create(tmp, 'perf');
    final db = a.db;
    final engine = SyncEngine(db: db, mediaStore: a.store);
    await a.bill('A', 100);
    int prev = 1;
    for (final n in [3000, 20000, 100000]) {
      await db.customStatement(
        """WITH RECURSIVE nums(i) AS (SELECT ${prev + 1} UNION ALL SELECT i+1 FROM nums WHERE i<$n)
 INSERT INTO bills(uuid,ledger_id,type,amount,occurred_at,created_at,updated_at,device_id)
 SELECT 'bench-'||i,1,'expense',100,1700000000,1700000000,1700000000,'test' FROM nums""",
      );
      prev = n;
      await db.customStatement('delete from sync_outbox');
      final times = <int>[];
      for (var i = 0; i < 6; i++) {
        await db.customStatement('UPDATE bills SET rev=rev+1 WHERE id=1');
        final sw = Stopwatch()..start();
        final rows = await engine.pendingRecords();
        expect(rows.length, 1);
        await engine.clearPushed(rows);
        if (i > 0) times.add(sw.elapsedMicroseconds);
      }
      times.sort();
      debugPrint('n=$n median_ms=${times[2] / 1000} samples_us=$times');
    }
  }, timeout: const Timeout(Duration(minutes: 2)));
  test('P01 单张缩略图引用查询', () async {
    final a = await ScenarioPhone.create(tmp, 'open');
    final db = a.db;
    final sha = await a.bill('A', 123);
    final store = FileBlobStore(
      a.store,
      references: () => loadBlobReferences(db),
      lookup: (key) => lookupBlobReference(db, key),
    );
    final k = BlobKey(sha, BlobPart.thumb);
    int prev = 1;
    for (final n in [1000, 10000, 30000]) {
      await db.customStatement(
        """WITH RECURSIVE nums(i) AS (SELECT ${prev + 1} UNION ALL SELECT i+1 FROM nums WHERE i<$n)
 INSERT INTO attachments(uuid,owner_type,owner_id,sha256,original_path,thumb_path,sort_key,created_at,updated_at)
 SELECT 'bench-'||i,'bill',1,printf('%064x',i),'originals/'||i||'.jpg','thumbs/'||i||'.jpg',0,1700000000,1700000000 FROM nums""",
      );
      prev = n;
      final t = <int>[], u = <int>[];
      for (var i = 0; i < 12; i++) {
        final sw = Stopwatch()..start();
        final f = await store.open(k);
        if (i > 0) t.add(sw.elapsedMicroseconds);
        expect(f, isNotNull);
        sw.reset();
        final hit = await db
            .customSelect(
              "SELECT original_path FROM attachments WHERE sha256='$sha' AND deleted_at IS NULL LIMIT 1",
            )
            .get();
        await a.store.thumbFile('media/thumbs/$sha.jpg').exists();
        if (i > 0) u.add(sw.elapsedMicroseconds);
        expect(hit.length, 1);
      }
      t.sort();
      u.sort();
      debugPrint('blob n=$n open_us=${t[5]} point_query_exists_us=${u[5]}');
    }
  });
}
