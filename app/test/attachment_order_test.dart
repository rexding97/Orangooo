import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/repositories/attachment_repository.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/repositories/ledger_repository.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';

NewAttachment _attachment(String tag) => NewAttachment(
      sha256: 'sha-$tag',
      originalPath: 'media/originals/sh/$tag.jpg',
      thumbPath: 'media/thumbs/$tag.jpg',
      kind: 'bill',
    );

void main() {
  late AppDatabase db;
  late AttachmentRepository attachments;
  late int billId;

  setUp(() async {
    db = AppDatabase(NativeDatabase.memory(), deviceId: 'test-device');
    await seedIfNeeded(db, now: DateTime(2026, 12, 1));
    final ledgerId = (await LedgerRepository(db).getDefaultLedger()).id;
    billId = await BillRepository(db).createBill(
      ledgerId: ledgerId,
      type: BillType.expense,
      amountCents: 1000,
      occurredAt: DateTime(2026, 12, 18),
    );
    attachments = AttachmentRepository(db);
  });

  tearDown(() async {
    await db.close();
  });

  group('附件排序', () {
    test('批量追加按顺序分配递增 sortKey', () async {
      final ids = await attachments.addAttachments(
        ownerType: AttachmentOwnerType.bill,
        ownerId: billId,
        items: [
          _attachment('a'),
          _attachment('b'),
          _attachment('c'),
          _attachment('d'),
        ],
      );
      expect(ids.length, 4);

      final stored = await attachments.getAttachments(
        AttachmentOwnerType.bill,
        billId,
      );
      expect(stored.map((a) => a.sha256), ['sha-a', 'sha-b', 'sha-c', 'sha-d']);
      expect(
        stored.map((a) => a.sortKey),
        [1024, 2048, 3072, 4096],
      );
    });

    test('拖拽重排后顺序与 sortKey 同步更新，后续新增追加在末尾', () async {
      final ids = await attachments.addAttachments(
        ownerType: AttachmentOwnerType.bill,
        ownerId: billId,
        items: [
          _attachment('a'),
          _attachment('b'),
          _attachment('c'),
          _attachment('d'),
        ],
      );

      // 把第 3 张拖到最前：c, a, d, b
      await attachments.reorderAttachments(
        ownerType: AttachmentOwnerType.bill,
        ownerId: billId,
        orderedIds: [ids[2], ids[0], ids[3], ids[1]],
      );

      var stored = await attachments.getAttachments(
        AttachmentOwnerType.bill,
        billId,
      );
      expect(stored.map((a) => a.sha256), ['sha-c', 'sha-a', 'sha-d', 'sha-b']);
      expect(
        stored.map((a) => a.sortKey),
        [1024, 2048, 3072, 4096],
      );
      expect(
        stored.map((a) => a.rev),
        [2, 2, 2, 2],
      );

      final appendedId = await attachments.addAttachment(
        ownerType: AttachmentOwnerType.bill,
        ownerId: billId,
        sha256: 'sha-e',
        originalPath: 'media/originals/sh/e.jpg',
        thumbPath: 'media/thumbs/e.jpg',
      );
      stored = await attachments.getAttachments(
        AttachmentOwnerType.bill,
        billId,
      );
      expect(stored.last.id, appendedId);
      expect(stored.last.sha256, 'sha-e');
      expect(stored.last.sortKey, 5120);
    });

    test('删除附件后不再参与排序；非法的重排列表会被拒绝', () async {
      final ids = await attachments.addAttachments(
        ownerType: AttachmentOwnerType.bill,
        ownerId: billId,
        items: [_attachment('a'), _attachment('b'), _attachment('c')],
      );

      await expectLater(
        attachments.reorderAttachments(
          ownerType: AttachmentOwnerType.bill,
          ownerId: billId,
          orderedIds: [ids[0], ids[0], ids[1]],
        ),
        throwsArgumentError,
      );
      await expectLater(
        attachments.reorderAttachments(
          ownerType: AttachmentOwnerType.bill,
          ownerId: billId,
          orderedIds: [ids[0], ids[1]],
        ),
        throwsArgumentError,
      );

      await attachments.removeAttachment(ids[1]);
      final remaining = await attachments.getAttachments(
        AttachmentOwnerType.bill,
        billId,
      );
      expect(remaining.map((a) => a.id), [ids[0], ids[2]]);

      await attachments.reorderAttachments(
        ownerType: AttachmentOwnerType.bill,
        ownerId: billId,
        orderedIds: [ids[2], ids[0]],
      );
      final reordered = await attachments.getAttachments(
        AttachmentOwnerType.bill,
        billId,
      );
      expect(reordered.map((a) => a.id), [ids[2], ids[0]]);
      expect(reordered.map((a) => a.sortKey), [1024, 2048]);
    });

    test('账单与退款的附件互相隔离', () async {
      await attachments.addAttachments(
        ownerType: AttachmentOwnerType.bill,
        ownerId: billId,
        items: [_attachment('bill-1')],
      );
      await attachments.addAttachments(
        ownerType: AttachmentOwnerType.refund,
        ownerId: billId,
        items: [_attachment('refund-1'), _attachment('refund-2')],
      );

      final billImages = await attachments.getAttachments(
        AttachmentOwnerType.bill,
        billId,
      );
      final refundImages = await attachments.getAttachments(
        AttachmentOwnerType.refund,
        billId,
      );
      expect(billImages.map((a) => a.sha256), ['sha-bill-1']);
      expect(refundImages.map((a) => a.sha256), ['sha-refund-1', 'sha-refund-2']);
    });
  });
}
