import 'dart:io';
import 'dart:ui' as ui;

import 'package:chengtuan_ledger/ai/ai_duplicate_checker.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
import 'package:chengtuan_ledger/sync/sync_engine.dart';
import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_test/flutter_test.dart';

import 'fixture.dart';

class _Counter extends QueryInterceptor {
  int reads = 0;

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) {
    reads++;
    return super.runSelect(executor, statement, args);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('P05 冷查、热查和已核对的缩略图消失后重新补齐', () async {
    final dir = await Directory.systemTemp.createTemp('thumb_scan');
    addTearDown(() => dir.delete(recursive: true));
    final phone = await ScenarioPhone.create(dir, 'scan');
    final db = phone.db;
    final engine = SyncEngine(db: db, mediaStore: phone.store);
    final ledger = await db.select(db.ledgers).getSingle();
    await db.customStatement(
      """INSERT INTO bills(uuid,ledger_id,type,amount,occurred_at,created_at,updated_at)
      VALUES('test',?,'expense',100,1000,1000,1000)""",
      [ledger.id],
    );
    final id = (await db.select(db.bills).getSingle()).id;
    const n = 1000;
    await db.customStatement(
      """WITH RECURSIVE nums(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM nums WHERE i<$n)
      INSERT INTO attachments(uuid,owner_type,owner_id,sha256,original_path,thumb_path,sort_key,created_at,updated_at)
      SELECT 'a-'||i,'bill',?,printf('%064x',i),'media/originals/'||i||'.jpg','media/thumbs/'||i||'.jpg',0,1000,1000 FROM nums""",
      [id],
    );
    // 计时前生成一次完整 PNG，冷查和复原使用同一份可解码图片。
    final recorder = ui.PictureRecorder();
    ui.Canvas(recorder).drawColor(const ui.Color(0xffee8833), ui.BlendMode.src);
    final picture = recorder.endRecording();
    final image = await picture.toImage(720, 720);
    final data = (await image.toByteData(format: ui.ImageByteFormat.png))!;
    final png = data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
    image.dispose();
    picture.dispose();
    File thumb(int i) => phone.store.thumbFile('media/thumbs/$i.jpg');
    for (var i = 1; i <= n; i++) {
      thumb(i).writeAsBytesSync(png);
    }
    final times = <int>[];
    for (var i = 0; i < 6; i++) {
      final timer = Stopwatch()..start();
      expect(await engine.missingBlobDownloads(), isEmpty);
      times.add(timer.elapsedMicroseconds);
    }
    final warm = times.skip(1).toList()..sort();
    for (final i in [1, 500, 1000]) {
      thumb(i).deleteSync();
    }
    final missing = await engine.missingBlobDownloads();
    debugPrint(
      'P05 n=$n cold_us=${times.first} warm_us=${warm[2]} missing=${missing.length}',
    );
    expect(
      missing.map((t) => t.relativePath),
      unorderedEquals([
        for (final i in [1, 500, 1000]) 'media/thumbs/$i.jpg',
      ]),
    );
    for (final task in missing) {
      await engine.saveBlobBytes(task, png);
    }
    expect(await engine.missingBlobDownloads(), isEmpty);
  });

  test('P06 同金额候选批量读取分类与成员，保留时间顺序', () async {
    final counter = _Counter();
    final db = AppDatabase(
      NativeDatabase.memory().interceptWith(counter),
      deviceId: 'lookup',
    );
    addTearDown(db.close);
    final at = DateTime(2026, 12, 1, 12);
    await seedIfNeeded(db, now: at);
    final ledger = await db.select(db.ledgers).getSingle();
    final category = (await db.select(db.categories).get()).first;
    final member = (await db.select(db.members).get()).first;
    const n = 1000;
    await db.customStatement(
      """WITH RECURSIVE nums(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM nums WHERE i<$n)
      INSERT INTO bills(uuid,ledger_id,type,amount,occurred_at,created_at,updated_at,category_id,member_id)
      SELECT 'b-'||i,?,'expense',2500,?+i,1000,1000,?,? FROM nums""",
      [ledger.id, at.millisecondsSinceEpoch ~/ 1000, category.id, member.id],
    );
    final times = <int>[];
    for (var i = 0; i < 6; i++) {
      counter.reads = 0;
      final timer = Stopwatch()..start();
      final matches = await findDuplicateBills(
        db,
        type: BillType.expense,
        amountCents: 2500,
        occurredAt: at,
      );
      if (i > 0) times.add(timer.elapsedMicroseconds);
      expect(matches, hasLength(n));
      expect(matches.where((m) => m.strong), hasLength(119));
      expect(
        matches.every(
          (m) => m.title == category.name && m.memberName == member.name,
        ),
        isTrue,
      );
      expect(
        matches.map((m) => m.occurredAt.difference(at).inSeconds),
        List.generate(n, (i) => i + 1),
      );
    }
    times.sort();
    debugPrint('P06 n=$n selects=${counter.reads} median_us=${times[2]}');
    expect(counter.reads, lessThanOrEqualTo(3));
  });
}
