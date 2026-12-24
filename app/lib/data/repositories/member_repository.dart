import 'package:drift/drift.dart';

import '../database/app_database.dart';

/// 账本成员（“我”“她”）。
class MemberRepository {
  MemberRepository(this.db);

  final AppDatabase db;

  Future<List<Member>> getMembers() {
    final query = db.select(db.members)
      ..where((m) => m.deletedAt.isNull())
      ..orderBy([
        (m) => OrderingTerm.asc(m.sortOrder),
        (m) => OrderingTerm.asc(m.id),
      ]);
    return query.get();
  }

  Stream<List<Member>> watchMembers() {
    final query = db.select(db.members)
      ..where((m) => m.deletedAt.isNull())
      ..orderBy([
        (m) => OrderingTerm.asc(m.sortOrder),
        (m) => OrderingTerm.asc(m.id),
      ]);
    return query.watch();
  }

  Future<Member?> getDefaultMember() async {
    final preferred = await (db.select(db.members)
          ..where((m) => m.deletedAt.isNull() & m.isDefault.equals(true))
          ..limit(1))
        .getSingleOrNull();
    if (preferred != null) return preferred;
    final members = await getMembers();
    return members.isEmpty ? null : members.first;
  }
}
