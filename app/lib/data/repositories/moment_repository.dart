import 'package:drift/drift.dart';
import 'package:uuid/uuid.dart';

import '../database/app_database.dart';
import '../database/tables.dart';
import 'attachment_repository.dart';
import 'edit_conflict.dart';
import 'stream_utils.dart';

/// 一条时光记录和它的图片（按 sortKey 升序）。
class MomentWithImages {
  const MomentWithImages({required this.moment, this.images = const []});

  final Moment moment;
  final List<Attachment> images;
}

/// 时光记录：属于账本，随账本同步和备份。当天的账单不存在这里，由页面按天拼在一起。
class MomentRepository {
  MomentRepository(this.db);

  final AppDatabase db;
  static const _uuid = Uuid();

  /// 正文上限。同步格式允许更长，这里按手写的篇幅收紧。
  static const maxBody = 5000;
  static const maxImages = 9;

  /// 手写的时光。
  static const note = 'note';

  /// 收藏：截下来、存下来以后想回头看的东西。
  static const collect = 'collect';

  /// 一件事：把几笔账单和几条时光圈在一起。它本身也是一条记录，标题就是这件事的名字。
  static const event = 'event';

  /// 「某笔账单或某条时光属于某件事」的一条关联，内容在 extra_json 里，界面上不直接显示。
  static const link = 'link';

  /// 能当成「一条时光」读、改、删的只有这两类。
  ///
  /// 这张表里还放着一件事和它的关联，以后也可能有这一版不认识的类型。所以每一处读表都要写明
  /// 要哪一类：这个仓库只碰这两类，一件事和关联只由 [EventRepository] 碰，别处不直接读这张表
  /// （`moment_kinds_test` 会查）。不认识的类型照常同步、备份，但哪里都不显示。
  static const entryKinds = [note, collect];

  /// [start, end) 之间的记录，新的在前。不给范围就是全部，[limit] 只取最近的几条。
  /// 只取 [kind] 这一类，只能是时光或收藏。
  Future<List<MomentWithImages>> getMoments({
    DateTime? start, DateTime? end, int? limit, String kind = note,
  }) async {
    _checkKind(kind);
    final query = db.select(db.moments)
      ..where((m) => m.deletedAt.isNull() & m.kind.equals(kind))
      ..orderBy([
        (m) => OrderingTerm.desc(m.occurredAt),
        (m) => OrderingTerm.desc(m.id),
      ]);
    if (start != null) query.where((m) => m.occurredAt.isBiggerOrEqualValue(start));
    if (end != null) query.where((m) => m.occurredAt.isSmallerThanValue(end));
    if (limit != null) query.limit(limit);
    return _withImages(await query.get());
  }

  /// 标题或正文里有这个词的记录，新的在前。空词什么都不找。
  Future<List<MomentWithImages>> findMoments(String keyword, {int limit = 60}) async {
    final word = keyword.trim();
    if (word.isEmpty) return const [];
    // 用户输入的 % 和 _ 按字面找，不当通配符。
    final pattern = '%${word.replaceAllMapped(RegExp(r'[\\%_]'), (m) => '\\${m[0]}')}%';
    final rows = await (db.select(db.moments)
          ..where((m) =>
              m.deletedAt.isNull() &
              m.kind.isIn(entryKinds) &
              (m.title.like(pattern, escapeChar: '\\') | m.body.like(pattern, escapeChar: '\\')))
          ..orderBy([
            (m) => OrderingTerm.desc(m.occurredAt),
            (m) => OrderingTerm.desc(m.id),
          ])
          ..limit(limit))
        .get();
    return _withImages(rows);
  }

  Stream<List<MomentWithImages>> watchFound(String keyword) =>
      watchWithTableUpdates(db, () => findMoments(keyword));

  Future<List<MomentWithImages>> _withImages(List<Moment> rows) async {
    if (rows.isEmpty) return const [];
    final images = await (db.select(db.attachments)
          ..where((a) =>
              a.ownerType.equalsValue(AttachmentOwnerType.moment) &
              a.ownerId.isIn([for (final m in rows) m.id]) &
              a.deletedAt.isNull())
          ..orderBy([
            (a) => OrderingTerm.asc(a.sortKey),
            (a) => OrderingTerm.asc(a.id),
          ]))
        .get();
    final byMoment = <int, List<Attachment>>{};
    for (final a in images) {
      byMoment.putIfAbsent(a.ownerId, () => []).add(a);
    }
    return [
      for (final m in rows) MomentWithImages(moment: m, images: byMoment[m.id] ?? const []),
    ];
  }

  Stream<List<MomentWithImages>> watchMoments({required DateTime start, required DateTime end}) =>
      watchWithTableUpdates(db, () => getMoments(start: start, end: end));

  Stream<List<MomentWithImages>> watchCollected() =>
      watchWithTableUpdates(db, () => getMoments(kind: collect));

  /// 往年的今天写过的时光，近的在前。
  Future<List<MomentWithImages>> getOnThisDay(DateTime today, {int years = 10}) async {
    final found = <MomentWithImages>[];
    for (var back = 1; back <= years; back++) {
      // 2 月 29 日在平年没有对应的日子，这一年就跳过。
      final day = DateTime(today.year - back, today.month, today.day);
      if (day.month != today.month) continue;
      found.addAll(await getMoments(start: day, end: DateTime(day.year, day.month, day.day + 1)));
    }
    return found;
  }

  /// 按全局编号取几条时光或收藏（已删除的不算），新的在前。编号指向别的类型时取不到。
  Future<List<MomentWithImages>> getByUuids(Iterable<String> uuids) async {
    final wanted = uuids.toSet().toList();
    if (wanted.isEmpty) return const [];
    return _withImages(await (db.select(db.moments)
          ..where((m) => m.deletedAt.isNull() & m.kind.isIn(entryKinds) & m.uuid.isIn(wanted))
          ..orderBy([(m) => OrderingTerm.desc(m.occurredAt), (m) => OrderingTerm.desc(m.id)]))
        .get());
  }

  /// 只认时光和收藏。一件事和它的关联也在这张表里，但不能当成一条时光来读、改、删。
  Future<MomentWithImages?> getMoment(int id) async {
    final row = await (db.select(db.moments)
          ..where((m) => m.id.equals(id) & m.deletedAt.isNull() & m.kind.isIn(entryKinds)))
        .getSingleOrNull();
    if (row == null) return null;
    return MomentWithImages(
      moment: row,
      images: await AttachmentRepository(db).getAttachments(AttachmentOwnerType.moment, id),
    );
  }

  /// 撤销时用：删掉的也能取到，好核对它还是不是当初那一条。同样只认时光和收藏。
  Future<Moment?> getRow(int id) => (db.select(db.moments)
        ..where((m) => m.id.equals(id) & m.kind.isIn(entryKinds)))
      .getSingleOrNull();

  /// 把删掉的一条放回来，图片由调用方另行恢复。没删、不存在或不是时光时什么都不做。
  Future<void> restoreMoment(int id) async {
    final row = await getRow(id);
    if (row == null || row.deletedAt == null) return;
    await (db.update(db.moments)..where((m) => m.id.equals(id))).write(
      MomentsCompanion(
        deletedAt: const Value(null),
        updatedAt: Value(DateTime.now()),
        deviceId: Value(db.deviceId),
        rev: Value(row.rev + 1),
      ),
    );
  }

  /// 文字、心情、图片至少要有一样。
  Future<int> createMoment({
    required int ledgerId,
    int? memberId,
    required DateTime occurredAt,
    String title = '',
    String body = '',
    String mood = '',
    String kind = note,
    String source = '',
    List<NewAttachment> images = const [],
  }) async {
    _checkKind(kind);
    _check(title: title, body: body, mood: mood, imageCount: images.length);
    final now = DateTime.now();
    return db.transaction(() async {
      final id = await db.into(db.moments).insert(
            MomentsCompanion.insert(
              uuid: _uuid.v4(),
              ledgerId: ledgerId,
              memberId: Value(memberId),
              occurredAt: occurredAt,
              kind: Value(kind),
              title: Value(title.trim()),
              body: Value(body.trim()),
              mood: Value(mood.trim()),
              source: Value(source),
              createdAt: now,
              updatedAt: now,
              deviceId: Value(db.deviceId),
            ),
          );
      await AttachmentRepository(db).addAttachments(
        ownerType: AttachmentOwnerType.moment,
        ownerId: id,
        items: images,
      );
      return id;
    });
  }

  /// 改文字、心情和日期。[expected] 是打开编辑时看到的那一版，期间被别处改过就不写。
  ///
  /// [imageCount] 是保存后会留下的图片数，由调用方另行增删图片。
  Future<void> updateMoment({
    required int id,
    MomentWithImages? expected,
    required DateTime occurredAt,
    required String title,
    required String body,
    required String mood,
    required int imageCount,
  }) async {
    _check(title: title, body: body, mood: mood, imageCount: imageCount);
    final now = DateTime.now();
    await db.transaction(() async {
      final current = await _current(id, expected);
      await (db.update(db.moments)..where((m) => m.id.equals(id))).write(
        MomentsCompanion(
          occurredAt: Value(occurredAt),
          title: Value(title.trim()),
          body: Value(body.trim()),
          mood: Value(mood.trim()),
          updatedAt: Value(now),
          deviceId: Value(db.deviceId),
          rev: Value(current.rev + 1),
        ),
      );
    });
  }

  /// 软删除，图片一起删。账单和账单图片不受影响。
  Future<void> deleteMoment(int id, {MomentWithImages? expected}) async {
    final now = DateTime.now();
    await db.transaction(() async {
      final current = await _current(id, expected);
      final images = await AttachmentRepository(db).getAttachments(AttachmentOwnerType.moment, id);
      for (final a in images) {
        await (db.update(db.attachments)..where((t) => t.id.equals(a.id))).write(
          AttachmentsCompanion(
            deletedAt: Value(now),
            updatedAt: Value(now),
            deviceId: Value(db.deviceId),
            rev: Value(a.rev + 1),
          ),
        );
      }
      await (db.update(db.moments)..where((m) => m.id.equals(id))).write(
        MomentsCompanion(
          deletedAt: Value(now),
          updatedAt: Value(now),
          deviceId: Value(db.deviceId),
          rev: Value(current.rev + 1),
        ),
      );
    });
  }

  // 读当前值也在事务里，另一部手机的修改同步进来时才不会互相盖掉。
  Future<Moment> _current(int id, MomentWithImages? expected) async {
    final current = await (db.select(db.moments)
          ..where((m) => m.id.equals(id) & m.deletedAt.isNull() & m.kind.isIn(entryKinds)))
        .getSingleOrNull();
    if (expected != null) {
      final images = await AttachmentRepository(db).getAttachments(AttachmentOwnerType.moment, id);
      if (!sameContent(current, expected.moment) || !sameContentList(images, expected.images)) {
        throw const EditConflict('这条时光');
      }
    }
    if (current == null) throw const EditConflict('这条时光');
    return current;
  }

  static void _checkKind(String kind) {
    if (!entryKinds.contains(kind)) throw ArgumentError.value(kind, 'kind', '这里只管时光和收藏');
  }

  static void _check({
    required String title,
    required String body,
    required String mood,
    required int imageCount,
  }) {
    if (body.trim().length > maxBody) throw ArgumentError.value(body.length, 'body', '正文太长');
    if (imageCount > maxImages) throw ArgumentError.value(imageCount, 'images', '图片太多');
    if (title.trim().isEmpty && body.trim().isEmpty && mood.trim().isEmpty && imageCount == 0) {
      throw ArgumentError('时光记录不能为空');
    }
  }
}
