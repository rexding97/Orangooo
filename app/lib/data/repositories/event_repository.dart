import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:uuid/uuid.dart';

import '../database/app_database.dart';
import 'bill_repository.dart';
import 'models.dart';
import 'moment_repository.dart';
import 'stream_utils.dart';

/// 一件事和圈在里面的账单、时光。
class EventDetail {
  const EventDetail({required this.event, required this.bills, required this.moments});

  /// 这件事本身：标题是名字，正文是可选的说明。
  final Moment event;

  /// 新的在前。原账单各自保留，这里只是引用。
  final List<BillListItem> bills;
  final List<MomentWithImages> moments;

  /// 圈进来的账单合计支出，已扣退款和报销；收入和转账不算。
  int get spentCents => summarizeBillItems(bills).expenseNetCents;

  bool get isEmpty => bills.isEmpty && moments.isEmpty;

  /// 从最早到最晚一条的日期；什么都没圈时是建这件事的那天。
  (DateTime, DateTime) get range {
    final times = [
      for (final b in bills) b.bill.occurredAt,
      for (final m in moments) m.moment.occurredAt,
    ];
    if (times.isEmpty) return (event.occurredAt, event.occurredAt);
    times.sort();
    return (times.first, times.last);
  }
}

/// 一件事：把几笔账单和几条时光圈在一起，明细各自保留。
///
/// 不另建表。一件事是时光表里 `kind = event` 的一条；每条「属于」关系是 `kind = link` 的一条，
/// extra_json 里写着 `{"event": 事的编号, "bill" 或 "moment": 对方的编号}`。这样它们和时光一样
/// 同步、直连、备份，不用再改同步格式。关联的编号由两头算出来，两部手机各自圈同一笔只会得到一条。
class EventRepository {
  EventRepository(this.db);

  final AppDatabase db;
  static const _uuid = Uuid();

  // 只用来算关联的编号，换了就认不出以前的关联。
  static const _namespace = '0b1f6f0e-6f0f-5e86-9d5a-6f2a3d0c7e11';

  static String linkUuid(String eventUuid, String target, String targetUuid) =>
      _uuid.v5(_namespace, '$eventUuid|$target|$targetUuid');

  Future<int> createEvent({required int ledgerId, int? memberId, required String name}) async {
    final title = _name(name);
    final now = DateTime.now();
    return db.into(db.moments).insert(MomentsCompanion.insert(
      uuid: _uuid.v4(),
      ledgerId: ledgerId,
      memberId: Value(memberId),
      occurredAt: now,
      kind: const Value(MomentRepository.event),
      title: Value(title),
      createdAt: now,
      updatedAt: now,
      deviceId: Value(db.deviceId),
    ));
  }

  Future<void> renameEvent(int id, String name) async {
    final title = _name(name);
    await db.transaction(() async {
      final event = await _event(id);
      await _touch(event, MomentsCompanion(title: Value(title)));
    });
  }

  /// 只拆掉这件事和它的关联，圈在里面的账单和时光都留着。
  Future<void> deleteEvent(int id) => db.transaction(() async {
    final event = await _event(id);
    final now = DateTime.now();
    for (final link in await _links(event.uuid)) {
      await _touch(link.row, MomentsCompanion(deletedAt: Value(now)), now: now);
    }
    await _touch(event, MomentsCompanion(deletedAt: Value(now)), now: now);
  });

  /// 撤销「拆掉」：这件事和当时还在的那几条关联一起回来。
  /// 编号指的不是一件事、或者不是这件事的关联时不动它。
  Future<void> restoreEvent(int id, Iterable<String> linkUuids) => db.transaction(() async {
    final event = await getRow(id);
    if (event == null) throw StateError('这件事已经不在了');
    final now = DateTime.now();
    final links = await (db.select(db.moments)
          ..where((m) => m.kind.equals(MomentRepository.link) & m.uuid.isIn(linkUuids.toList())))
        .get();
    for (final row in [event, for (final l in links) if (_parse(l)?.event == event.uuid) l]) {
      if (row.deletedAt != null) await _touch(row, const MomentsCompanion(deletedAt: Value(null)), now: now);
    }
  });

  /// 撤销时用：拆掉的也能取到，好核对它还是不是当初那一件。只认一件事。
  Future<Moment?> getRow(int id) => (db.select(db.moments)
        ..where((m) => m.id.equals(id) & m.kind.equals(MomentRepository.event)))
      .getSingleOrNull();

  /// 这件事现在有哪些关联（关联的编号、对方是哪笔账单或哪条时光）。
  Future<List<({String uuid, String? bill, String? moment})>> getLinks(int id) async => [
    for (final l in await _links((await _event(id)).uuid)) (uuid: l.row.uuid, bill: l.bill, moment: l.moment),
  ];

  /// 把账单、时光圈进这件事。已经在里面的不重复加。
  ///
  /// 只圈现在还在的账单、时光和收藏。编号指向别的东西（另一件事、一条关联、删掉的记录）时跳过，
  /// 一件事里不会套着另一件事。
  Future<void> attach(int id, {Iterable<String> billUuids = const [], Iterable<String> momentUuids = const []}) =>
      db.transaction(() async {
        final event = await _event(id);
        final now = DateTime.now();
        final wantedBills = billUuids.toSet().toList(), wantedMoments = momentUuids.toSet().toList();
        final bills = wantedBills.isEmpty
            ? const <String>[]
            : [
                for (final b in await (db.select(db.bills)
                      ..where((b) => b.deletedAt.isNull() & b.uuid.isIn(wantedBills)))
                    .get())
                  b.uuid,
              ];
        final moments = [for (final m in await MomentRepository(db).getByUuids(wantedMoments)) m.moment.uuid];
        for (final (target, uuids) in [('bill', bills), ('moment', moments)]) {
          for (final targetUuid in uuids) {
            final uuid = linkUuid(event.uuid, target, targetUuid);
            final old = await (db.select(db.moments)..where((m) => m.uuid.equals(uuid))).getSingleOrNull();
            // 编号是算出来的，撞上别的类型只可能是数据被人改坏了，不去动它。
            if (old != null && old.kind != MomentRepository.link) continue;
            if (old == null) {
              await db.into(db.moments).insert(MomentsCompanion.insert(
                uuid: uuid,
                ledgerId: event.ledgerId,
                occurredAt: now,
                kind: const Value(MomentRepository.link),
                extraJson: Value(jsonEncode({'event': event.uuid, target: targetUuid})),
                createdAt: now,
                updatedAt: now,
                deviceId: Value(db.deviceId),
              ));
            } else if (old.deletedAt != null) {
              // 以前移出去过，现在又圈回来：还是原来那一条。
              await _touch(old, const MomentsCompanion(deletedAt: Value(null)), now: now);
            }
          }
        }
      });

  /// 从这件事里移出去，账单或时光本身不动。
  Future<void> detach(int id, {String? billUuid, String? momentUuid}) => db.transaction(() async {
    final event = await _event(id);
    final now = DateTime.now();
    for (final link in await _links(event.uuid)) {
      if ((billUuid != null && link.bill == billUuid) || (momentUuid != null && link.moment == momentUuid)) {
        await _touch(link.row, MomentsCompanion(deletedAt: Value(now)), now: now);
      }
    }
  });

  /// 全部的事，最近有动静的在前。
  Future<List<EventDetail>> getEvents() async {
    final events = await (db.select(db.moments)
          ..where((m) => m.deletedAt.isNull() & m.kind.equals(MomentRepository.event)))
        .get();
    final details = [for (final e in events) await _detail(e)];
    details.sort((a, b) => b.range.$2.compareTo(a.range.$2));
    return details;
  }

  Stream<List<EventDetail>> watchEvents() => watchWithTableUpdates(db, getEvents);

  Future<EventDetail?> getEvent(int id) async {
    final event = await (db.select(db.moments)
          ..where((m) => m.id.equals(id) & m.deletedAt.isNull() & m.kind.equals(MomentRepository.event)))
        .getSingleOrNull();
    return event == null ? null : _detail(event);
  }

  Stream<EventDetail?> watchEvent(int id) => watchWithTableUpdates(db, () => getEvent(id));

  Future<EventDetail> _detail(Moment event) async {
    final links = await _links(event.uuid);
    return EventDetail(
      event: event,
      // 圈进来以后被删掉的账单、时光自然就不在了，关联留着也不碍事。
      bills: await BillRepository(db).getItemsByUuids([for (final l in links) ?l.bill]),
      // 只会取到时光和收藏：关联指向另一件事或别的类型时这里取不到。
      moments: await MomentRepository(db).getByUuids([for (final l in links) ?l.moment]),
    );
  }

  Future<List<({Moment row, String? bill, String? moment})>> _links(String eventUuid) async {
    final rows = await (db.select(db.moments)
          ..where((m) => m.deletedAt.isNull() & m.kind.equals(MomentRepository.link)))
        .get();
    final found = <({Moment row, String? bill, String? moment})>[];
    for (final row in rows) {
      final link = _parse(row);
      if (link == null || link.event != eventUuid) continue;
      found.add((row: row, bill: link.bill, moment: link.moment));
    }
    return found;
  }

  /// 读一条关联。内容对不上格式的（别的版本写的、同步来的坏数据）当它不存在。
  static ({String event, String? bill, String? moment})? _parse(Moment row) {
    final Object? data;
    try {
      data = jsonDecode(row.extraJson);
    } on FormatException {
      return null;
    }
    if (data is! Map) return null;
    final event = data['event'], bill = data['bill'], moment = data['moment'];
    if (event is! String || event.isEmpty) return null;
    final billUuid = bill is String && bill.isNotEmpty ? bill : null;
    final momentUuid = moment is String && moment.isNotEmpty ? moment : null;
    // 一条关联只指一样东西。
    if ((billUuid == null) == (momentUuid == null)) return null;
    return (event: event, bill: billUuid, moment: momentUuid);
  }

  Future<Moment> _event(int id) async {
    final event = await (db.select(db.moments)
          ..where((m) => m.id.equals(id) & m.deletedAt.isNull() & m.kind.equals(MomentRepository.event)))
        .getSingleOrNull();
    if (event == null) throw StateError('这件事已经不在了');
    return event;
  }

  Future<void> _touch(Moment row, MomentsCompanion change, {DateTime? now}) =>
      (db.update(db.moments)..where((m) => m.id.equals(row.id))).write(change.copyWith(
        updatedAt: Value(now ?? DateTime.now()),
        deviceId: Value(db.deviceId),
        rev: Value(row.rev + 1),
      ));

  static String _name(String name) {
    final title = name.trim();
    if (title.isEmpty) throw ArgumentError.value(name, 'name', '这件事要有个名字');
    if (title.runes.length > 40) throw ArgumentError.value(name, 'name', '名字最多 40 个字');
    return title;
  }
}
