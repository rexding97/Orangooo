import 'package:drift/drift.dart';
import 'package:uuid/uuid.dart';

import '../database/app_database.dart';
import '../database/tables.dart';

/// 新建附件时的输入（文件已由 MediaStore 落盘）。
class NewAttachment {
  const NewAttachment({
    required this.sha256,
    required this.originalPath,
    required this.thumbPath,
    this.width,
    this.height,
    this.kind = 'other',
  });

  final String sha256;
  final String originalPath;
  final String thumbPath;
  final int? width;
  final int? height;
  final String kind;
}

/// 图片附件的读写与排序。
/// 排序使用浮点 `sortKey`：新增追加在末尾，重排时按 1024 间隔重写。
class AttachmentRepository {
  AttachmentRepository(this.db);

  final AppDatabase db;
  static const double sortGap = 1024;
  static const _uuid = Uuid();

  Future<List<Attachment>> getAttachments(
    AttachmentOwnerType ownerType,
    int ownerId,
  ) {
    final query = db.select(db.attachments)
      ..where(
        (a) =>
            a.ownerType.equalsValue(ownerType) &
            a.ownerId.equals(ownerId) &
            a.deletedAt.isNull(),
      )
      ..orderBy([
        (a) => OrderingTerm.asc(a.sortKey),
        (a) => OrderingTerm.asc(a.id),
      ]);
    return query.get();
  }

  Stream<List<Attachment>> watchAttachments(
    AttachmentOwnerType ownerType,
    int ownerId,
  ) {
    final query = db.select(db.attachments)
      ..where(
        (a) =>
            a.ownerType.equalsValue(ownerType) &
            a.ownerId.equals(ownerId) &
            a.deletedAt.isNull(),
      )
      ..orderBy([
        (a) => OrderingTerm.asc(a.sortKey),
        (a) => OrderingTerm.asc(a.id),
      ]);
    return query.watch();
  }

  Future<double> _maxSortKey(
    AttachmentOwnerType ownerType,
    int ownerId,
  ) async {
    final maxKey = db.attachments.sortKey.max();
    final query = db.selectOnly(db.attachments)
      ..addColumns([maxKey])
      ..where(
        db.attachments.ownerType.equalsValue(ownerType) &
            db.attachments.ownerId.equals(ownerId) &
            db.attachments.deletedAt.isNull(),
      );
    final row = await query.getSingleOrNull();
    return row?.read(maxKey) ?? 0.0;
  }

  /// 下一个追加位置的 sortKey（已有最大 sortKey + 1024）。
  Future<double> nextSortKey(
    AttachmentOwnerType ownerType,
    int ownerId,
  ) async {
    final current = await _maxSortKey(ownerType, ownerId);
    return current + sortGap;
  }

  Future<int> addAttachment({
    required AttachmentOwnerType ownerType,
    required int ownerId,
    required String sha256,
    required String originalPath,
    required String thumbPath,
    int? width,
    int? height,
    String kind = 'other',
    double? sortKey,
  }) async {
    final now = DateTime.now();
    final key = sortKey ?? await nextSortKey(ownerType, ownerId);
    return db.into(db.attachments).insert(
          AttachmentsCompanion.insert(
            uuid: _uuid.v4(),
            ownerType: ownerType,
            ownerId: ownerId,
            sha256: sha256,
            originalPath: originalPath,
            thumbPath: thumbPath,
            width: Value(width),
            height: Value(height),
            sortKey: key,
            kind: Value(kind),
            createdAt: now,
            updatedAt: now,
            deviceId: Value(db.deviceId),
          ),
        );
  }

  /// 批量追加，返回按顺序的附件 id。
  Future<List<int>> addAttachments({
    required AttachmentOwnerType ownerType,
    required int ownerId,
    required List<NewAttachment> items,
  }) async {
    if (items.isEmpty) return const [];
    final now = DateTime.now();
    return db.transaction(() async {
      final start = await _maxSortKey(ownerType, ownerId);
      final ids = <int>[];
      for (var i = 0; i < items.length; i++) {
        final item = items[i];
        final id = await db.into(db.attachments).insert(
              AttachmentsCompanion.insert(
                uuid: _uuid.v4(),
                ownerType: ownerType,
                ownerId: ownerId,
                sha256: item.sha256,
                originalPath: item.originalPath,
                thumbPath: item.thumbPath,
                width: Value(item.width),
                height: Value(item.height),
                sortKey: start + (i + 1) * sortGap,
                kind: Value(item.kind),
                createdAt: now,
                updatedAt: now,
                deviceId: Value(db.deviceId),
              ),
            );
        ids.add(id);
      }
      return ids;
    });
  }

  /// 按用户拖拽后的完整顺序重写 `sortKey`。
  /// [orderedIds] 必须恰好包含该 owner 当前的全部未删除附件，不能重复或遗漏。
  Future<void> reorderAttachments({
    required AttachmentOwnerType ownerType,
    required int ownerId,
    required List<int> orderedIds,
  }) async {
    final current = await getAttachments(ownerType, ownerId);
    final byId = {for (final a in current) a.id: a};
    if (orderedIds.length != current.length ||
        orderedIds.toSet().length != orderedIds.length ||
        !orderedIds.every(byId.containsKey)) {
      throw ArgumentError('orderedIds 必须恰好包含当前全部附件，且不能重复');
    }
    final now = DateTime.now();
    await db.transaction(() async {
      for (var i = 0; i < orderedIds.length; i++) {
        final attachment = byId[orderedIds[i]]!;
        await (db.update(db.attachments)
              ..where((t) => t.id.equals(attachment.id)))
            .write(
          AttachmentsCompanion(
            sortKey: Value((i + 1) * sortGap),
            updatedAt: Value(now),
            rev: Value(attachment.rev + 1),
          ),
        );
      }
    });
  }

  Future<void> removeAttachment(int id) => _setDeleted(id, DateTime.now());

  /// 撤销 [removeAttachment]：图片文件一直都在，位置也不变。
  Future<void> restoreAttachment(int id) => _setDeleted(id, null);

  Future<void> _setDeleted(int id, DateTime? deletedAt) async {
    final attachment = await (db.select(db.attachments)
          ..where((t) => t.id.equals(id)))
        .getSingleOrNull();
    if (attachment == null || (attachment.deletedAt == null) == (deletedAt == null)) return;
    await (db.update(db.attachments)..where((t) => t.id.equals(id))).write(
      AttachmentsCompanion(
        deletedAt: Value(deletedAt),
        updatedAt: Value(DateTime.now()),
        rev: Value(attachment.rev + 1),
      ),
    );
  }
}
