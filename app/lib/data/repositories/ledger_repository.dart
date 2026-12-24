import 'package:drift/drift.dart';
import 'package:uuid/uuid.dart';

import '../database/app_database.dart';

/// 账本仓库。
class LedgerRepository {
  LedgerRepository(this.db);

  final AppDatabase db;
  static const _uuid = Uuid();

  Future<Ledger> getDefaultLedger() async {
    final ledger = await (db.select(db.ledgers)
          ..where((l) => l.deletedAt.isNull())
          ..orderBy([(l) => OrderingTerm.asc(l.id)])
          ..limit(1))
        .getSingleOrNull();
    if (ledger == null) {
      throw StateError('账本尚未初始化，请先调用 seedIfNeeded');
    }
    return ledger;
  }

  Stream<Ledger?> watchDefaultLedger() {
    return (db.select(db.ledgers)
          ..where((l) => l.deletedAt.isNull())
          ..orderBy([(l) => OrderingTerm.asc(l.id)])
          ..limit(1))
        .watchSingleOrNull();
  }

  /// 创建账本。
  Future<int> createLedger({required String name, String currency = 'CNY'}) {
    final now = DateTime.now();
    return db.into(db.ledgers).insert(
          LedgersCompanion.insert(
            uuid: _uuid.v4(),
            name: name,
            currency: Value(currency),
            createdAt: now,
            updatedAt: now,
            deviceId: Value(db.deviceId),
          ),
        );
  }
}
