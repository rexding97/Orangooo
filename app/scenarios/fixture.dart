import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/media/media_store.dart';
import 'package:chengtuan_ledger/data/repositories/attachment_repository.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
import 'package:crypto/crypto.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

class ScenarioPhone {
  ScenarioPhone(this.db, this.store);
  final AppDatabase db;
  final MediaStore store;

  static Future<ScenarioPhone> create(
    Directory tmp,
    String name, {
    bool seed = true,
  }) async {
    final store = MediaStore(Directory(p.join(tmp.path, name)));
    await store.ensureDirectories();
    final db = AppDatabase(NativeDatabase.memory(), deviceId: name);
    addTearDown(db.close);
    if (seed) await seedIfNeeded(db, now: DateTime(2026, 12, 1));
    return ScenarioPhone(db, store);
  }

  /// 记一笔带图的账。
  Future<String> bill(String title, int cents) async {
    final ledger = (await db.select(db.ledgers).get()).first;
    final id = await BillRepository(db).createBill(
      ledgerId: ledger.id,
      type: BillType.expense,
      amountCents: cents,
      occurredAt: DateTime(2026, 12, 18, 23, 59, 30),
      title: title,
      account: '微信支付',
    );
    final image = Uint8List.fromList(utf8.encode('原图：$title' * 50));
    final sha = sha256.convert(image).toString();
    final orig = 'media/originals/${sha.substring(0, 2)}/$sha.png';
    final thumb = 'media/thumbs/$sha.jpg';
    await store.originalFile(orig).parent.create(recursive: true);
    await store.originalFile(orig).writeAsBytes(image);
    await store.thumbFile(thumb).writeAsBytes(utf8.encode('缩略图：$title'));
    await AttachmentRepository(db).addAttachment(
      ownerType: AttachmentOwnerType.bill,
      ownerId: id,
      sha256: sha,
      originalPath: orig,
      thumbPath: thumb,
      kind: 'bill',
    );
    return sha;
  }
}
