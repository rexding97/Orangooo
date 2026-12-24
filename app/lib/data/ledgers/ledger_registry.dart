import 'package:drift/drift.dart';

part 'ledger_registry.g.dart';

/// 本机有哪些账本。只记文件在哪、怎么显示，账本内容都在各自的库里。
@DataClassName('LocalLedgerRow')
class LocalLedgers extends Table {
  TextColumn get localId => text()();
  TextColumn get dbName => text()();

  /// 图片目录，相对应用私有目录；第一本账是空串（沿用原来的 `media/`）。
  TextColumn get mediaRoot => text()();
  TextColumn get name => text()();

  /// 仅作列表显示用的缓存，以账本库里的 `sync_mode` 为准。
  TextColumn get mode => text()();
  TextColumn get state => text()();
  TextColumn get ledgerUuid => text().nullable()();
  IntColumn get sort => integer()();
  IntColumn get createdAt => integer()();
  IntColumn get lastOpenedAt => integer().nullable()();

  @override
  Set<Column> get primaryKey => {localId};
}

/// 不属于任何账本、应该删掉的文件：新建到一半，或者删除到一半。
/// 只按这里的记录删，不靠「目录里有但登记里没有」来猜。
@DataClassName('PendingRemoval')
class PendingRemovals extends Table {
  TextColumn get localId => text()();
  TextColumn get dbName => text()();
  TextColumn get mediaRoot => text()();

  @override
  Set<Column> get primaryKey => {localId};
}

@DataClassName('RegistryMetaRow')
class RegistryMeta extends Table {
  TextColumn get key => text()();
  TextColumn get value => text()();

  @override
  Set<Column> get primaryKey => {key};
}

@DriftDatabase(tables: [LocalLedgers, PendingRemovals, RegistryMeta])
class LedgerRegistry extends _$LedgerRegistry {
  LedgerRegistry(super.e);

  static const String databaseName = 'app_registry';

  @override
  int get schemaVersion => 1;

  Future<String?> activeId() async => (await (select(
    registryMeta,
  )..where((m) => m.key.equals('active'))).getSingleOrNull())?.value;

  Future<void> setActiveId(String localId) => into(registryMeta).insertOnConflictUpdate(
    RegistryMetaCompanion.insert(key: 'active', value: localId),
  );
}
