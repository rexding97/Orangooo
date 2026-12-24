// GENERATED CODE - DO NOT MODIFY BY HAND

part of 'ledger_registry.dart';

// ignore_for_file: type=lint
class $LocalLedgersTable extends LocalLedgers
    with TableInfo<$LocalLedgersTable, LocalLedgerRow> {
  @override
  final GeneratedDatabase attachedDatabase;
  final String? _alias;
  $LocalLedgersTable(this.attachedDatabase, [this._alias]);
  static const VerificationMeta _localIdMeta = const VerificationMeta(
    'localId',
  );
  @override
  late final GeneratedColumn<String> localId = GeneratedColumn<String>(
    'local_id',
    aliasedName,
    false,
    type: DriftSqlType.string,
    requiredDuringInsert: true,
  );
  static const VerificationMeta _dbNameMeta = const VerificationMeta('dbName');
  @override
  late final GeneratedColumn<String> dbName = GeneratedColumn<String>(
    'db_name',
    aliasedName,
    false,
    type: DriftSqlType.string,
    requiredDuringInsert: true,
  );
  static const VerificationMeta _mediaRootMeta = const VerificationMeta(
    'mediaRoot',
  );
  @override
  late final GeneratedColumn<String> mediaRoot = GeneratedColumn<String>(
    'media_root',
    aliasedName,
    false,
    type: DriftSqlType.string,
    requiredDuringInsert: true,
  );
  static const VerificationMeta _nameMeta = const VerificationMeta('name');
  @override
  late final GeneratedColumn<String> name = GeneratedColumn<String>(
    'name',
    aliasedName,
    false,
    type: DriftSqlType.string,
    requiredDuringInsert: true,
  );
  static const VerificationMeta _modeMeta = const VerificationMeta('mode');
  @override
  late final GeneratedColumn<String> mode = GeneratedColumn<String>(
    'mode',
    aliasedName,
    false,
    type: DriftSqlType.string,
    requiredDuringInsert: true,
  );
  static const VerificationMeta _stateMeta = const VerificationMeta('state');
  @override
  late final GeneratedColumn<String> state = GeneratedColumn<String>(
    'state',
    aliasedName,
    false,
    type: DriftSqlType.string,
    requiredDuringInsert: true,
  );
  static const VerificationMeta _ledgerUuidMeta = const VerificationMeta(
    'ledgerUuid',
  );
  @override
  late final GeneratedColumn<String> ledgerUuid = GeneratedColumn<String>(
    'ledger_uuid',
    aliasedName,
    true,
    type: DriftSqlType.string,
    requiredDuringInsert: false,
  );
  static const VerificationMeta _sortMeta = const VerificationMeta('sort');
  @override
  late final GeneratedColumn<int> sort = GeneratedColumn<int>(
    'sort',
    aliasedName,
    false,
    type: DriftSqlType.int,
    requiredDuringInsert: true,
  );
  static const VerificationMeta _createdAtMeta = const VerificationMeta(
    'createdAt',
  );
  @override
  late final GeneratedColumn<int> createdAt = GeneratedColumn<int>(
    'created_at',
    aliasedName,
    false,
    type: DriftSqlType.int,
    requiredDuringInsert: true,
  );
  static const VerificationMeta _lastOpenedAtMeta = const VerificationMeta(
    'lastOpenedAt',
  );
  @override
  late final GeneratedColumn<int> lastOpenedAt = GeneratedColumn<int>(
    'last_opened_at',
    aliasedName,
    true,
    type: DriftSqlType.int,
    requiredDuringInsert: false,
  );
  @override
  List<GeneratedColumn> get $columns => [
    localId,
    dbName,
    mediaRoot,
    name,
    mode,
    state,
    ledgerUuid,
    sort,
    createdAt,
    lastOpenedAt,
  ];
  @override
  String get aliasedName => _alias ?? actualTableName;
  @override
  String get actualTableName => $name;
  static const String $name = 'local_ledgers';
  @override
  VerificationContext validateIntegrity(
    Insertable<LocalLedgerRow> instance, {
    bool isInserting = false,
  }) {
    final context = VerificationContext();
    final data = instance.toColumns(true);
    if (data.containsKey('local_id')) {
      context.handle(
        _localIdMeta,
        localId.isAcceptableOrUnknown(data['local_id']!, _localIdMeta),
      );
    } else if (isInserting) {
      context.missing(_localIdMeta);
    }
    if (data.containsKey('db_name')) {
      context.handle(
        _dbNameMeta,
        dbName.isAcceptableOrUnknown(data['db_name']!, _dbNameMeta),
      );
    } else if (isInserting) {
      context.missing(_dbNameMeta);
    }
    if (data.containsKey('media_root')) {
      context.handle(
        _mediaRootMeta,
        mediaRoot.isAcceptableOrUnknown(data['media_root']!, _mediaRootMeta),
      );
    } else if (isInserting) {
      context.missing(_mediaRootMeta);
    }
    if (data.containsKey('name')) {
      context.handle(
        _nameMeta,
        name.isAcceptableOrUnknown(data['name']!, _nameMeta),
      );
    } else if (isInserting) {
      context.missing(_nameMeta);
    }
    if (data.containsKey('mode')) {
      context.handle(
        _modeMeta,
        mode.isAcceptableOrUnknown(data['mode']!, _modeMeta),
      );
    } else if (isInserting) {
      context.missing(_modeMeta);
    }
    if (data.containsKey('state')) {
      context.handle(
        _stateMeta,
        state.isAcceptableOrUnknown(data['state']!, _stateMeta),
      );
    } else if (isInserting) {
      context.missing(_stateMeta);
    }
    if (data.containsKey('ledger_uuid')) {
      context.handle(
        _ledgerUuidMeta,
        ledgerUuid.isAcceptableOrUnknown(data['ledger_uuid']!, _ledgerUuidMeta),
      );
    }
    if (data.containsKey('sort')) {
      context.handle(
        _sortMeta,
        sort.isAcceptableOrUnknown(data['sort']!, _sortMeta),
      );
    } else if (isInserting) {
      context.missing(_sortMeta);
    }
    if (data.containsKey('created_at')) {
      context.handle(
        _createdAtMeta,
        createdAt.isAcceptableOrUnknown(data['created_at']!, _createdAtMeta),
      );
    } else if (isInserting) {
      context.missing(_createdAtMeta);
    }
    if (data.containsKey('last_opened_at')) {
      context.handle(
        _lastOpenedAtMeta,
        lastOpenedAt.isAcceptableOrUnknown(
          data['last_opened_at']!,
          _lastOpenedAtMeta,
        ),
      );
    }
    return context;
  }

  @override
  Set<GeneratedColumn> get $primaryKey => {localId};
  @override
  LocalLedgerRow map(Map<String, dynamic> data, {String? tablePrefix}) {
    final effectivePrefix = tablePrefix != null ? '$tablePrefix.' : '';
    return LocalLedgerRow(
      localId: attachedDatabase.typeMapping.read(
        DriftSqlType.string,
        data['${effectivePrefix}local_id'],
      )!,
      dbName: attachedDatabase.typeMapping.read(
        DriftSqlType.string,
        data['${effectivePrefix}db_name'],
      )!,
      mediaRoot: attachedDatabase.typeMapping.read(
        DriftSqlType.string,
        data['${effectivePrefix}media_root'],
      )!,
      name: attachedDatabase.typeMapping.read(
        DriftSqlType.string,
        data['${effectivePrefix}name'],
      )!,
      mode: attachedDatabase.typeMapping.read(
        DriftSqlType.string,
        data['${effectivePrefix}mode'],
      )!,
      state: attachedDatabase.typeMapping.read(
        DriftSqlType.string,
        data['${effectivePrefix}state'],
      )!,
      ledgerUuid: attachedDatabase.typeMapping.read(
        DriftSqlType.string,
        data['${effectivePrefix}ledger_uuid'],
      ),
      sort: attachedDatabase.typeMapping.read(
        DriftSqlType.int,
        data['${effectivePrefix}sort'],
      )!,
      createdAt: attachedDatabase.typeMapping.read(
        DriftSqlType.int,
        data['${effectivePrefix}created_at'],
      )!,
      lastOpenedAt: attachedDatabase.typeMapping.read(
        DriftSqlType.int,
        data['${effectivePrefix}last_opened_at'],
      ),
    );
  }

  @override
  $LocalLedgersTable createAlias(String alias) {
    return $LocalLedgersTable(attachedDatabase, alias);
  }
}

class LocalLedgerRow extends DataClass implements Insertable<LocalLedgerRow> {
  final String localId;
  final String dbName;

  /// 图片目录，相对应用私有目录；第一本账是空串（沿用原来的 `media/`）。
  final String mediaRoot;
  final String name;

  /// 仅作列表显示用的缓存，以账本库里的 `sync_mode` 为准。
  final String mode;
  final String state;
  final String? ledgerUuid;
  final int sort;
  final int createdAt;
  final int? lastOpenedAt;
  const LocalLedgerRow({
    required this.localId,
    required this.dbName,
    required this.mediaRoot,
    required this.name,
    required this.mode,
    required this.state,
    this.ledgerUuid,
    required this.sort,
    required this.createdAt,
    this.lastOpenedAt,
  });
  @override
  Map<String, Expression> toColumns(bool nullToAbsent) {
    final map = <String, Expression>{};
    map['local_id'] = Variable<String>(localId);
    map['db_name'] = Variable<String>(dbName);
    map['media_root'] = Variable<String>(mediaRoot);
    map['name'] = Variable<String>(name);
    map['mode'] = Variable<String>(mode);
    map['state'] = Variable<String>(state);
    if (!nullToAbsent || ledgerUuid != null) {
      map['ledger_uuid'] = Variable<String>(ledgerUuid);
    }
    map['sort'] = Variable<int>(sort);
    map['created_at'] = Variable<int>(createdAt);
    if (!nullToAbsent || lastOpenedAt != null) {
      map['last_opened_at'] = Variable<int>(lastOpenedAt);
    }
    return map;
  }

  LocalLedgersCompanion toCompanion(bool nullToAbsent) {
    return LocalLedgersCompanion(
      localId: Value(localId),
      dbName: Value(dbName),
      mediaRoot: Value(mediaRoot),
      name: Value(name),
      mode: Value(mode),
      state: Value(state),
      ledgerUuid: ledgerUuid == null && nullToAbsent
          ? const Value.absent()
          : Value(ledgerUuid),
      sort: Value(sort),
      createdAt: Value(createdAt),
      lastOpenedAt: lastOpenedAt == null && nullToAbsent
          ? const Value.absent()
          : Value(lastOpenedAt),
    );
  }

  factory LocalLedgerRow.fromJson(
    Map<String, dynamic> json, {
    ValueSerializer? serializer,
  }) {
    serializer ??= driftRuntimeOptions.defaultSerializer;
    return LocalLedgerRow(
      localId: serializer.fromJson<String>(json['localId']),
      dbName: serializer.fromJson<String>(json['dbName']),
      mediaRoot: serializer.fromJson<String>(json['mediaRoot']),
      name: serializer.fromJson<String>(json['name']),
      mode: serializer.fromJson<String>(json['mode']),
      state: serializer.fromJson<String>(json['state']),
      ledgerUuid: serializer.fromJson<String?>(json['ledgerUuid']),
      sort: serializer.fromJson<int>(json['sort']),
      createdAt: serializer.fromJson<int>(json['createdAt']),
      lastOpenedAt: serializer.fromJson<int?>(json['lastOpenedAt']),
    );
  }
  @override
  Map<String, dynamic> toJson({ValueSerializer? serializer}) {
    serializer ??= driftRuntimeOptions.defaultSerializer;
    return <String, dynamic>{
      'localId': serializer.toJson<String>(localId),
      'dbName': serializer.toJson<String>(dbName),
      'mediaRoot': serializer.toJson<String>(mediaRoot),
      'name': serializer.toJson<String>(name),
      'mode': serializer.toJson<String>(mode),
      'state': serializer.toJson<String>(state),
      'ledgerUuid': serializer.toJson<String?>(ledgerUuid),
      'sort': serializer.toJson<int>(sort),
      'createdAt': serializer.toJson<int>(createdAt),
      'lastOpenedAt': serializer.toJson<int?>(lastOpenedAt),
    };
  }

  LocalLedgerRow copyWith({
    String? localId,
    String? dbName,
    String? mediaRoot,
    String? name,
    String? mode,
    String? state,
    Value<String?> ledgerUuid = const Value.absent(),
    int? sort,
    int? createdAt,
    Value<int?> lastOpenedAt = const Value.absent(),
  }) => LocalLedgerRow(
    localId: localId ?? this.localId,
    dbName: dbName ?? this.dbName,
    mediaRoot: mediaRoot ?? this.mediaRoot,
    name: name ?? this.name,
    mode: mode ?? this.mode,
    state: state ?? this.state,
    ledgerUuid: ledgerUuid.present ? ledgerUuid.value : this.ledgerUuid,
    sort: sort ?? this.sort,
    createdAt: createdAt ?? this.createdAt,
    lastOpenedAt: lastOpenedAt.present ? lastOpenedAt.value : this.lastOpenedAt,
  );
  LocalLedgerRow copyWithCompanion(LocalLedgersCompanion data) {
    return LocalLedgerRow(
      localId: data.localId.present ? data.localId.value : this.localId,
      dbName: data.dbName.present ? data.dbName.value : this.dbName,
      mediaRoot: data.mediaRoot.present ? data.mediaRoot.value : this.mediaRoot,
      name: data.name.present ? data.name.value : this.name,
      mode: data.mode.present ? data.mode.value : this.mode,
      state: data.state.present ? data.state.value : this.state,
      ledgerUuid: data.ledgerUuid.present
          ? data.ledgerUuid.value
          : this.ledgerUuid,
      sort: data.sort.present ? data.sort.value : this.sort,
      createdAt: data.createdAt.present ? data.createdAt.value : this.createdAt,
      lastOpenedAt: data.lastOpenedAt.present
          ? data.lastOpenedAt.value
          : this.lastOpenedAt,
    );
  }

  @override
  String toString() {
    return (StringBuffer('LocalLedgerRow(')
          ..write('localId: $localId, ')
          ..write('dbName: $dbName, ')
          ..write('mediaRoot: $mediaRoot, ')
          ..write('name: $name, ')
          ..write('mode: $mode, ')
          ..write('state: $state, ')
          ..write('ledgerUuid: $ledgerUuid, ')
          ..write('sort: $sort, ')
          ..write('createdAt: $createdAt, ')
          ..write('lastOpenedAt: $lastOpenedAt')
          ..write(')'))
        .toString();
  }

  @override
  int get hashCode => Object.hash(
    localId,
    dbName,
    mediaRoot,
    name,
    mode,
    state,
    ledgerUuid,
    sort,
    createdAt,
    lastOpenedAt,
  );
  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is LocalLedgerRow &&
          other.localId == this.localId &&
          other.dbName == this.dbName &&
          other.mediaRoot == this.mediaRoot &&
          other.name == this.name &&
          other.mode == this.mode &&
          other.state == this.state &&
          other.ledgerUuid == this.ledgerUuid &&
          other.sort == this.sort &&
          other.createdAt == this.createdAt &&
          other.lastOpenedAt == this.lastOpenedAt);
}

class LocalLedgersCompanion extends UpdateCompanion<LocalLedgerRow> {
  final Value<String> localId;
  final Value<String> dbName;
  final Value<String> mediaRoot;
  final Value<String> name;
  final Value<String> mode;
  final Value<String> state;
  final Value<String?> ledgerUuid;
  final Value<int> sort;
  final Value<int> createdAt;
  final Value<int?> lastOpenedAt;
  final Value<int> rowid;
  const LocalLedgersCompanion({
    this.localId = const Value.absent(),
    this.dbName = const Value.absent(),
    this.mediaRoot = const Value.absent(),
    this.name = const Value.absent(),
    this.mode = const Value.absent(),
    this.state = const Value.absent(),
    this.ledgerUuid = const Value.absent(),
    this.sort = const Value.absent(),
    this.createdAt = const Value.absent(),
    this.lastOpenedAt = const Value.absent(),
    this.rowid = const Value.absent(),
  });
  LocalLedgersCompanion.insert({
    required String localId,
    required String dbName,
    required String mediaRoot,
    required String name,
    required String mode,
    required String state,
    this.ledgerUuid = const Value.absent(),
    required int sort,
    required int createdAt,
    this.lastOpenedAt = const Value.absent(),
    this.rowid = const Value.absent(),
  }) : localId = Value(localId),
       dbName = Value(dbName),
       mediaRoot = Value(mediaRoot),
       name = Value(name),
       mode = Value(mode),
       state = Value(state),
       sort = Value(sort),
       createdAt = Value(createdAt);
  static Insertable<LocalLedgerRow> custom({
    Expression<String>? localId,
    Expression<String>? dbName,
    Expression<String>? mediaRoot,
    Expression<String>? name,
    Expression<String>? mode,
    Expression<String>? state,
    Expression<String>? ledgerUuid,
    Expression<int>? sort,
    Expression<int>? createdAt,
    Expression<int>? lastOpenedAt,
    Expression<int>? rowid,
  }) {
    return RawValuesInsertable({
      if (localId != null) 'local_id': localId,
      if (dbName != null) 'db_name': dbName,
      if (mediaRoot != null) 'media_root': mediaRoot,
      if (name != null) 'name': name,
      if (mode != null) 'mode': mode,
      if (state != null) 'state': state,
      if (ledgerUuid != null) 'ledger_uuid': ledgerUuid,
      if (sort != null) 'sort': sort,
      if (createdAt != null) 'created_at': createdAt,
      if (lastOpenedAt != null) 'last_opened_at': lastOpenedAt,
      if (rowid != null) 'rowid': rowid,
    });
  }

  LocalLedgersCompanion copyWith({
    Value<String>? localId,
    Value<String>? dbName,
    Value<String>? mediaRoot,
    Value<String>? name,
    Value<String>? mode,
    Value<String>? state,
    Value<String?>? ledgerUuid,
    Value<int>? sort,
    Value<int>? createdAt,
    Value<int?>? lastOpenedAt,
    Value<int>? rowid,
  }) {
    return LocalLedgersCompanion(
      localId: localId ?? this.localId,
      dbName: dbName ?? this.dbName,
      mediaRoot: mediaRoot ?? this.mediaRoot,
      name: name ?? this.name,
      mode: mode ?? this.mode,
      state: state ?? this.state,
      ledgerUuid: ledgerUuid ?? this.ledgerUuid,
      sort: sort ?? this.sort,
      createdAt: createdAt ?? this.createdAt,
      lastOpenedAt: lastOpenedAt ?? this.lastOpenedAt,
      rowid: rowid ?? this.rowid,
    );
  }

  @override
  Map<String, Expression> toColumns(bool nullToAbsent) {
    final map = <String, Expression>{};
    if (localId.present) {
      map['local_id'] = Variable<String>(localId.value);
    }
    if (dbName.present) {
      map['db_name'] = Variable<String>(dbName.value);
    }
    if (mediaRoot.present) {
      map['media_root'] = Variable<String>(mediaRoot.value);
    }
    if (name.present) {
      map['name'] = Variable<String>(name.value);
    }
    if (mode.present) {
      map['mode'] = Variable<String>(mode.value);
    }
    if (state.present) {
      map['state'] = Variable<String>(state.value);
    }
    if (ledgerUuid.present) {
      map['ledger_uuid'] = Variable<String>(ledgerUuid.value);
    }
    if (sort.present) {
      map['sort'] = Variable<int>(sort.value);
    }
    if (createdAt.present) {
      map['created_at'] = Variable<int>(createdAt.value);
    }
    if (lastOpenedAt.present) {
      map['last_opened_at'] = Variable<int>(lastOpenedAt.value);
    }
    if (rowid.present) {
      map['rowid'] = Variable<int>(rowid.value);
    }
    return map;
  }

  @override
  String toString() {
    return (StringBuffer('LocalLedgersCompanion(')
          ..write('localId: $localId, ')
          ..write('dbName: $dbName, ')
          ..write('mediaRoot: $mediaRoot, ')
          ..write('name: $name, ')
          ..write('mode: $mode, ')
          ..write('state: $state, ')
          ..write('ledgerUuid: $ledgerUuid, ')
          ..write('sort: $sort, ')
          ..write('createdAt: $createdAt, ')
          ..write('lastOpenedAt: $lastOpenedAt, ')
          ..write('rowid: $rowid')
          ..write(')'))
        .toString();
  }
}

class $PendingRemovalsTable extends PendingRemovals
    with TableInfo<$PendingRemovalsTable, PendingRemoval> {
  @override
  final GeneratedDatabase attachedDatabase;
  final String? _alias;
  $PendingRemovalsTable(this.attachedDatabase, [this._alias]);
  static const VerificationMeta _localIdMeta = const VerificationMeta(
    'localId',
  );
  @override
  late final GeneratedColumn<String> localId = GeneratedColumn<String>(
    'local_id',
    aliasedName,
    false,
    type: DriftSqlType.string,
    requiredDuringInsert: true,
  );
  static const VerificationMeta _dbNameMeta = const VerificationMeta('dbName');
  @override
  late final GeneratedColumn<String> dbName = GeneratedColumn<String>(
    'db_name',
    aliasedName,
    false,
    type: DriftSqlType.string,
    requiredDuringInsert: true,
  );
  static const VerificationMeta _mediaRootMeta = const VerificationMeta(
    'mediaRoot',
  );
  @override
  late final GeneratedColumn<String> mediaRoot = GeneratedColumn<String>(
    'media_root',
    aliasedName,
    false,
    type: DriftSqlType.string,
    requiredDuringInsert: true,
  );
  @override
  List<GeneratedColumn> get $columns => [localId, dbName, mediaRoot];
  @override
  String get aliasedName => _alias ?? actualTableName;
  @override
  String get actualTableName => $name;
  static const String $name = 'pending_removals';
  @override
  VerificationContext validateIntegrity(
    Insertable<PendingRemoval> instance, {
    bool isInserting = false,
  }) {
    final context = VerificationContext();
    final data = instance.toColumns(true);
    if (data.containsKey('local_id')) {
      context.handle(
        _localIdMeta,
        localId.isAcceptableOrUnknown(data['local_id']!, _localIdMeta),
      );
    } else if (isInserting) {
      context.missing(_localIdMeta);
    }
    if (data.containsKey('db_name')) {
      context.handle(
        _dbNameMeta,
        dbName.isAcceptableOrUnknown(data['db_name']!, _dbNameMeta),
      );
    } else if (isInserting) {
      context.missing(_dbNameMeta);
    }
    if (data.containsKey('media_root')) {
      context.handle(
        _mediaRootMeta,
        mediaRoot.isAcceptableOrUnknown(data['media_root']!, _mediaRootMeta),
      );
    } else if (isInserting) {
      context.missing(_mediaRootMeta);
    }
    return context;
  }

  @override
  Set<GeneratedColumn> get $primaryKey => {localId};
  @override
  PendingRemoval map(Map<String, dynamic> data, {String? tablePrefix}) {
    final effectivePrefix = tablePrefix != null ? '$tablePrefix.' : '';
    return PendingRemoval(
      localId: attachedDatabase.typeMapping.read(
        DriftSqlType.string,
        data['${effectivePrefix}local_id'],
      )!,
      dbName: attachedDatabase.typeMapping.read(
        DriftSqlType.string,
        data['${effectivePrefix}db_name'],
      )!,
      mediaRoot: attachedDatabase.typeMapping.read(
        DriftSqlType.string,
        data['${effectivePrefix}media_root'],
      )!,
    );
  }

  @override
  $PendingRemovalsTable createAlias(String alias) {
    return $PendingRemovalsTable(attachedDatabase, alias);
  }
}

class PendingRemoval extends DataClass implements Insertable<PendingRemoval> {
  final String localId;
  final String dbName;
  final String mediaRoot;
  const PendingRemoval({
    required this.localId,
    required this.dbName,
    required this.mediaRoot,
  });
  @override
  Map<String, Expression> toColumns(bool nullToAbsent) {
    final map = <String, Expression>{};
    map['local_id'] = Variable<String>(localId);
    map['db_name'] = Variable<String>(dbName);
    map['media_root'] = Variable<String>(mediaRoot);
    return map;
  }

  PendingRemovalsCompanion toCompanion(bool nullToAbsent) {
    return PendingRemovalsCompanion(
      localId: Value(localId),
      dbName: Value(dbName),
      mediaRoot: Value(mediaRoot),
    );
  }

  factory PendingRemoval.fromJson(
    Map<String, dynamic> json, {
    ValueSerializer? serializer,
  }) {
    serializer ??= driftRuntimeOptions.defaultSerializer;
    return PendingRemoval(
      localId: serializer.fromJson<String>(json['localId']),
      dbName: serializer.fromJson<String>(json['dbName']),
      mediaRoot: serializer.fromJson<String>(json['mediaRoot']),
    );
  }
  @override
  Map<String, dynamic> toJson({ValueSerializer? serializer}) {
    serializer ??= driftRuntimeOptions.defaultSerializer;
    return <String, dynamic>{
      'localId': serializer.toJson<String>(localId),
      'dbName': serializer.toJson<String>(dbName),
      'mediaRoot': serializer.toJson<String>(mediaRoot),
    };
  }

  PendingRemoval copyWith({
    String? localId,
    String? dbName,
    String? mediaRoot,
  }) => PendingRemoval(
    localId: localId ?? this.localId,
    dbName: dbName ?? this.dbName,
    mediaRoot: mediaRoot ?? this.mediaRoot,
  );
  PendingRemoval copyWithCompanion(PendingRemovalsCompanion data) {
    return PendingRemoval(
      localId: data.localId.present ? data.localId.value : this.localId,
      dbName: data.dbName.present ? data.dbName.value : this.dbName,
      mediaRoot: data.mediaRoot.present ? data.mediaRoot.value : this.mediaRoot,
    );
  }

  @override
  String toString() {
    return (StringBuffer('PendingRemoval(')
          ..write('localId: $localId, ')
          ..write('dbName: $dbName, ')
          ..write('mediaRoot: $mediaRoot')
          ..write(')'))
        .toString();
  }

  @override
  int get hashCode => Object.hash(localId, dbName, mediaRoot);
  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is PendingRemoval &&
          other.localId == this.localId &&
          other.dbName == this.dbName &&
          other.mediaRoot == this.mediaRoot);
}

class PendingRemovalsCompanion extends UpdateCompanion<PendingRemoval> {
  final Value<String> localId;
  final Value<String> dbName;
  final Value<String> mediaRoot;
  final Value<int> rowid;
  const PendingRemovalsCompanion({
    this.localId = const Value.absent(),
    this.dbName = const Value.absent(),
    this.mediaRoot = const Value.absent(),
    this.rowid = const Value.absent(),
  });
  PendingRemovalsCompanion.insert({
    required String localId,
    required String dbName,
    required String mediaRoot,
    this.rowid = const Value.absent(),
  }) : localId = Value(localId),
       dbName = Value(dbName),
       mediaRoot = Value(mediaRoot);
  static Insertable<PendingRemoval> custom({
    Expression<String>? localId,
    Expression<String>? dbName,
    Expression<String>? mediaRoot,
    Expression<int>? rowid,
  }) {
    return RawValuesInsertable({
      if (localId != null) 'local_id': localId,
      if (dbName != null) 'db_name': dbName,
      if (mediaRoot != null) 'media_root': mediaRoot,
      if (rowid != null) 'rowid': rowid,
    });
  }

  PendingRemovalsCompanion copyWith({
    Value<String>? localId,
    Value<String>? dbName,
    Value<String>? mediaRoot,
    Value<int>? rowid,
  }) {
    return PendingRemovalsCompanion(
      localId: localId ?? this.localId,
      dbName: dbName ?? this.dbName,
      mediaRoot: mediaRoot ?? this.mediaRoot,
      rowid: rowid ?? this.rowid,
    );
  }

  @override
  Map<String, Expression> toColumns(bool nullToAbsent) {
    final map = <String, Expression>{};
    if (localId.present) {
      map['local_id'] = Variable<String>(localId.value);
    }
    if (dbName.present) {
      map['db_name'] = Variable<String>(dbName.value);
    }
    if (mediaRoot.present) {
      map['media_root'] = Variable<String>(mediaRoot.value);
    }
    if (rowid.present) {
      map['rowid'] = Variable<int>(rowid.value);
    }
    return map;
  }

  @override
  String toString() {
    return (StringBuffer('PendingRemovalsCompanion(')
          ..write('localId: $localId, ')
          ..write('dbName: $dbName, ')
          ..write('mediaRoot: $mediaRoot, ')
          ..write('rowid: $rowid')
          ..write(')'))
        .toString();
  }
}

class $RegistryMetaTable extends RegistryMeta
    with TableInfo<$RegistryMetaTable, RegistryMetaRow> {
  @override
  final GeneratedDatabase attachedDatabase;
  final String? _alias;
  $RegistryMetaTable(this.attachedDatabase, [this._alias]);
  static const VerificationMeta _keyMeta = const VerificationMeta('key');
  @override
  late final GeneratedColumn<String> key = GeneratedColumn<String>(
    'key',
    aliasedName,
    false,
    type: DriftSqlType.string,
    requiredDuringInsert: true,
  );
  static const VerificationMeta _valueMeta = const VerificationMeta('value');
  @override
  late final GeneratedColumn<String> value = GeneratedColumn<String>(
    'value',
    aliasedName,
    false,
    type: DriftSqlType.string,
    requiredDuringInsert: true,
  );
  @override
  List<GeneratedColumn> get $columns => [key, value];
  @override
  String get aliasedName => _alias ?? actualTableName;
  @override
  String get actualTableName => $name;
  static const String $name = 'registry_meta';
  @override
  VerificationContext validateIntegrity(
    Insertable<RegistryMetaRow> instance, {
    bool isInserting = false,
  }) {
    final context = VerificationContext();
    final data = instance.toColumns(true);
    if (data.containsKey('key')) {
      context.handle(
        _keyMeta,
        key.isAcceptableOrUnknown(data['key']!, _keyMeta),
      );
    } else if (isInserting) {
      context.missing(_keyMeta);
    }
    if (data.containsKey('value')) {
      context.handle(
        _valueMeta,
        value.isAcceptableOrUnknown(data['value']!, _valueMeta),
      );
    } else if (isInserting) {
      context.missing(_valueMeta);
    }
    return context;
  }

  @override
  Set<GeneratedColumn> get $primaryKey => {key};
  @override
  RegistryMetaRow map(Map<String, dynamic> data, {String? tablePrefix}) {
    final effectivePrefix = tablePrefix != null ? '$tablePrefix.' : '';
    return RegistryMetaRow(
      key: attachedDatabase.typeMapping.read(
        DriftSqlType.string,
        data['${effectivePrefix}key'],
      )!,
      value: attachedDatabase.typeMapping.read(
        DriftSqlType.string,
        data['${effectivePrefix}value'],
      )!,
    );
  }

  @override
  $RegistryMetaTable createAlias(String alias) {
    return $RegistryMetaTable(attachedDatabase, alias);
  }
}

class RegistryMetaRow extends DataClass implements Insertable<RegistryMetaRow> {
  final String key;
  final String value;
  const RegistryMetaRow({required this.key, required this.value});
  @override
  Map<String, Expression> toColumns(bool nullToAbsent) {
    final map = <String, Expression>{};
    map['key'] = Variable<String>(key);
    map['value'] = Variable<String>(value);
    return map;
  }

  RegistryMetaCompanion toCompanion(bool nullToAbsent) {
    return RegistryMetaCompanion(key: Value(key), value: Value(value));
  }

  factory RegistryMetaRow.fromJson(
    Map<String, dynamic> json, {
    ValueSerializer? serializer,
  }) {
    serializer ??= driftRuntimeOptions.defaultSerializer;
    return RegistryMetaRow(
      key: serializer.fromJson<String>(json['key']),
      value: serializer.fromJson<String>(json['value']),
    );
  }
  @override
  Map<String, dynamic> toJson({ValueSerializer? serializer}) {
    serializer ??= driftRuntimeOptions.defaultSerializer;
    return <String, dynamic>{
      'key': serializer.toJson<String>(key),
      'value': serializer.toJson<String>(value),
    };
  }

  RegistryMetaRow copyWith({String? key, String? value}) =>
      RegistryMetaRow(key: key ?? this.key, value: value ?? this.value);
  RegistryMetaRow copyWithCompanion(RegistryMetaCompanion data) {
    return RegistryMetaRow(
      key: data.key.present ? data.key.value : this.key,
      value: data.value.present ? data.value.value : this.value,
    );
  }

  @override
  String toString() {
    return (StringBuffer('RegistryMetaRow(')
          ..write('key: $key, ')
          ..write('value: $value')
          ..write(')'))
        .toString();
  }

  @override
  int get hashCode => Object.hash(key, value);
  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is RegistryMetaRow &&
          other.key == this.key &&
          other.value == this.value);
}

class RegistryMetaCompanion extends UpdateCompanion<RegistryMetaRow> {
  final Value<String> key;
  final Value<String> value;
  final Value<int> rowid;
  const RegistryMetaCompanion({
    this.key = const Value.absent(),
    this.value = const Value.absent(),
    this.rowid = const Value.absent(),
  });
  RegistryMetaCompanion.insert({
    required String key,
    required String value,
    this.rowid = const Value.absent(),
  }) : key = Value(key),
       value = Value(value);
  static Insertable<RegistryMetaRow> custom({
    Expression<String>? key,
    Expression<String>? value,
    Expression<int>? rowid,
  }) {
    return RawValuesInsertable({
      if (key != null) 'key': key,
      if (value != null) 'value': value,
      if (rowid != null) 'rowid': rowid,
    });
  }

  RegistryMetaCompanion copyWith({
    Value<String>? key,
    Value<String>? value,
    Value<int>? rowid,
  }) {
    return RegistryMetaCompanion(
      key: key ?? this.key,
      value: value ?? this.value,
      rowid: rowid ?? this.rowid,
    );
  }

  @override
  Map<String, Expression> toColumns(bool nullToAbsent) {
    final map = <String, Expression>{};
    if (key.present) {
      map['key'] = Variable<String>(key.value);
    }
    if (value.present) {
      map['value'] = Variable<String>(value.value);
    }
    if (rowid.present) {
      map['rowid'] = Variable<int>(rowid.value);
    }
    return map;
  }

  @override
  String toString() {
    return (StringBuffer('RegistryMetaCompanion(')
          ..write('key: $key, ')
          ..write('value: $value, ')
          ..write('rowid: $rowid')
          ..write(')'))
        .toString();
  }
}

abstract class _$LedgerRegistry extends GeneratedDatabase {
  _$LedgerRegistry(QueryExecutor e) : super(e);
  $LedgerRegistryManager get managers => $LedgerRegistryManager(this);
  late final $LocalLedgersTable localLedgers = $LocalLedgersTable(this);
  late final $PendingRemovalsTable pendingRemovals = $PendingRemovalsTable(
    this,
  );
  late final $RegistryMetaTable registryMeta = $RegistryMetaTable(this);
  @override
  Iterable<TableInfo<Table, Object?>> get allTables =>
      allSchemaEntities.whereType<TableInfo<Table, Object?>>();
  @override
  List<DatabaseSchemaEntity> get allSchemaEntities => [
    localLedgers,
    pendingRemovals,
    registryMeta,
  ];
}

typedef $$LocalLedgersTableCreateCompanionBuilder =
    LocalLedgersCompanion Function({
      required String localId,
      required String dbName,
      required String mediaRoot,
      required String name,
      required String mode,
      required String state,
      Value<String?> ledgerUuid,
      required int sort,
      required int createdAt,
      Value<int?> lastOpenedAt,
      Value<int> rowid,
    });
typedef $$LocalLedgersTableUpdateCompanionBuilder =
    LocalLedgersCompanion Function({
      Value<String> localId,
      Value<String> dbName,
      Value<String> mediaRoot,
      Value<String> name,
      Value<String> mode,
      Value<String> state,
      Value<String?> ledgerUuid,
      Value<int> sort,
      Value<int> createdAt,
      Value<int?> lastOpenedAt,
      Value<int> rowid,
    });

class $$LocalLedgersTableFilterComposer
    extends Composer<_$LedgerRegistry, $LocalLedgersTable> {
  $$LocalLedgersTableFilterComposer({
    required super.$db,
    required super.$table,
    super.joinBuilder,
    super.$addJoinBuilderToRootComposer,
    super.$removeJoinBuilderFromRootComposer,
  });
  ColumnFilters<String> get localId => $composableBuilder(
    column: $table.localId,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<String> get dbName => $composableBuilder(
    column: $table.dbName,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<String> get mediaRoot => $composableBuilder(
    column: $table.mediaRoot,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<String> get name => $composableBuilder(
    column: $table.name,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<String> get mode => $composableBuilder(
    column: $table.mode,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<String> get state => $composableBuilder(
    column: $table.state,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<String> get ledgerUuid => $composableBuilder(
    column: $table.ledgerUuid,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<int> get sort => $composableBuilder(
    column: $table.sort,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<int> get createdAt => $composableBuilder(
    column: $table.createdAt,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<int> get lastOpenedAt => $composableBuilder(
    column: $table.lastOpenedAt,
    builder: (column) => ColumnFilters(column),
  );
}

class $$LocalLedgersTableOrderingComposer
    extends Composer<_$LedgerRegistry, $LocalLedgersTable> {
  $$LocalLedgersTableOrderingComposer({
    required super.$db,
    required super.$table,
    super.joinBuilder,
    super.$addJoinBuilderToRootComposer,
    super.$removeJoinBuilderFromRootComposer,
  });
  ColumnOrderings<String> get localId => $composableBuilder(
    column: $table.localId,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<String> get dbName => $composableBuilder(
    column: $table.dbName,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<String> get mediaRoot => $composableBuilder(
    column: $table.mediaRoot,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<String> get name => $composableBuilder(
    column: $table.name,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<String> get mode => $composableBuilder(
    column: $table.mode,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<String> get state => $composableBuilder(
    column: $table.state,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<String> get ledgerUuid => $composableBuilder(
    column: $table.ledgerUuid,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<int> get sort => $composableBuilder(
    column: $table.sort,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<int> get createdAt => $composableBuilder(
    column: $table.createdAt,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<int> get lastOpenedAt => $composableBuilder(
    column: $table.lastOpenedAt,
    builder: (column) => ColumnOrderings(column),
  );
}

class $$LocalLedgersTableAnnotationComposer
    extends Composer<_$LedgerRegistry, $LocalLedgersTable> {
  $$LocalLedgersTableAnnotationComposer({
    required super.$db,
    required super.$table,
    super.joinBuilder,
    super.$addJoinBuilderToRootComposer,
    super.$removeJoinBuilderFromRootComposer,
  });
  GeneratedColumn<String> get localId =>
      $composableBuilder(column: $table.localId, builder: (column) => column);

  GeneratedColumn<String> get dbName =>
      $composableBuilder(column: $table.dbName, builder: (column) => column);

  GeneratedColumn<String> get mediaRoot =>
      $composableBuilder(column: $table.mediaRoot, builder: (column) => column);

  GeneratedColumn<String> get name =>
      $composableBuilder(column: $table.name, builder: (column) => column);

  GeneratedColumn<String> get mode =>
      $composableBuilder(column: $table.mode, builder: (column) => column);

  GeneratedColumn<String> get state =>
      $composableBuilder(column: $table.state, builder: (column) => column);

  GeneratedColumn<String> get ledgerUuid => $composableBuilder(
    column: $table.ledgerUuid,
    builder: (column) => column,
  );

  GeneratedColumn<int> get sort =>
      $composableBuilder(column: $table.sort, builder: (column) => column);

  GeneratedColumn<int> get createdAt =>
      $composableBuilder(column: $table.createdAt, builder: (column) => column);

  GeneratedColumn<int> get lastOpenedAt => $composableBuilder(
    column: $table.lastOpenedAt,
    builder: (column) => column,
  );
}

class $$LocalLedgersTableTableManager
    extends
        RootTableManager<
          _$LedgerRegistry,
          $LocalLedgersTable,
          LocalLedgerRow,
          $$LocalLedgersTableFilterComposer,
          $$LocalLedgersTableOrderingComposer,
          $$LocalLedgersTableAnnotationComposer,
          $$LocalLedgersTableCreateCompanionBuilder,
          $$LocalLedgersTableUpdateCompanionBuilder,
          (
            LocalLedgerRow,
            BaseReferences<
              _$LedgerRegistry,
              $LocalLedgersTable,
              LocalLedgerRow
            >,
          ),
          LocalLedgerRow,
          PrefetchHooks Function()
        > {
  $$LocalLedgersTableTableManager(_$LedgerRegistry db, $LocalLedgersTable table)
    : super(
        TableManagerState(
          db: db,
          table: table,
          createFilteringComposer: () =>
              $$LocalLedgersTableFilterComposer($db: db, $table: table),
          createOrderingComposer: () =>
              $$LocalLedgersTableOrderingComposer($db: db, $table: table),
          createComputedFieldComposer: () =>
              $$LocalLedgersTableAnnotationComposer($db: db, $table: table),
          updateCompanionCallback:
              ({
                Value<String> localId = const Value.absent(),
                Value<String> dbName = const Value.absent(),
                Value<String> mediaRoot = const Value.absent(),
                Value<String> name = const Value.absent(),
                Value<String> mode = const Value.absent(),
                Value<String> state = const Value.absent(),
                Value<String?> ledgerUuid = const Value.absent(),
                Value<int> sort = const Value.absent(),
                Value<int> createdAt = const Value.absent(),
                Value<int?> lastOpenedAt = const Value.absent(),
                Value<int> rowid = const Value.absent(),
              }) => LocalLedgersCompanion(
                localId: localId,
                dbName: dbName,
                mediaRoot: mediaRoot,
                name: name,
                mode: mode,
                state: state,
                ledgerUuid: ledgerUuid,
                sort: sort,
                createdAt: createdAt,
                lastOpenedAt: lastOpenedAt,
                rowid: rowid,
              ),
          createCompanionCallback:
              ({
                required String localId,
                required String dbName,
                required String mediaRoot,
                required String name,
                required String mode,
                required String state,
                Value<String?> ledgerUuid = const Value.absent(),
                required int sort,
                required int createdAt,
                Value<int?> lastOpenedAt = const Value.absent(),
                Value<int> rowid = const Value.absent(),
              }) => LocalLedgersCompanion.insert(
                localId: localId,
                dbName: dbName,
                mediaRoot: mediaRoot,
                name: name,
                mode: mode,
                state: state,
                ledgerUuid: ledgerUuid,
                sort: sort,
                createdAt: createdAt,
                lastOpenedAt: lastOpenedAt,
                rowid: rowid,
              ),
          withReferenceMapper: (p0) => p0
              .map(
                (e) => (
                  e.readTable<$LocalLedgersTable, LocalLedgerRow>(table),
                  BaseReferences<
                    _$LedgerRegistry,
                    $LocalLedgersTable,
                    LocalLedgerRow
                  >(db, table, e),
                ),
              )
              .toList(),
          prefetchHooksCallback: null,
        ),
      );
}

typedef $$LocalLedgersTableProcessedTableManager =
    ProcessedTableManager<
      _$LedgerRegistry,
      $LocalLedgersTable,
      LocalLedgerRow,
      $$LocalLedgersTableFilterComposer,
      $$LocalLedgersTableOrderingComposer,
      $$LocalLedgersTableAnnotationComposer,
      $$LocalLedgersTableCreateCompanionBuilder,
      $$LocalLedgersTableUpdateCompanionBuilder,
      (
        LocalLedgerRow,
        BaseReferences<_$LedgerRegistry, $LocalLedgersTable, LocalLedgerRow>,
      ),
      LocalLedgerRow,
      PrefetchHooks Function()
    >;
typedef $$PendingRemovalsTableCreateCompanionBuilder =
    PendingRemovalsCompanion Function({
      required String localId,
      required String dbName,
      required String mediaRoot,
      Value<int> rowid,
    });
typedef $$PendingRemovalsTableUpdateCompanionBuilder =
    PendingRemovalsCompanion Function({
      Value<String> localId,
      Value<String> dbName,
      Value<String> mediaRoot,
      Value<int> rowid,
    });

class $$PendingRemovalsTableFilterComposer
    extends Composer<_$LedgerRegistry, $PendingRemovalsTable> {
  $$PendingRemovalsTableFilterComposer({
    required super.$db,
    required super.$table,
    super.joinBuilder,
    super.$addJoinBuilderToRootComposer,
    super.$removeJoinBuilderFromRootComposer,
  });
  ColumnFilters<String> get localId => $composableBuilder(
    column: $table.localId,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<String> get dbName => $composableBuilder(
    column: $table.dbName,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<String> get mediaRoot => $composableBuilder(
    column: $table.mediaRoot,
    builder: (column) => ColumnFilters(column),
  );
}

class $$PendingRemovalsTableOrderingComposer
    extends Composer<_$LedgerRegistry, $PendingRemovalsTable> {
  $$PendingRemovalsTableOrderingComposer({
    required super.$db,
    required super.$table,
    super.joinBuilder,
    super.$addJoinBuilderToRootComposer,
    super.$removeJoinBuilderFromRootComposer,
  });
  ColumnOrderings<String> get localId => $composableBuilder(
    column: $table.localId,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<String> get dbName => $composableBuilder(
    column: $table.dbName,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<String> get mediaRoot => $composableBuilder(
    column: $table.mediaRoot,
    builder: (column) => ColumnOrderings(column),
  );
}

class $$PendingRemovalsTableAnnotationComposer
    extends Composer<_$LedgerRegistry, $PendingRemovalsTable> {
  $$PendingRemovalsTableAnnotationComposer({
    required super.$db,
    required super.$table,
    super.joinBuilder,
    super.$addJoinBuilderToRootComposer,
    super.$removeJoinBuilderFromRootComposer,
  });
  GeneratedColumn<String> get localId =>
      $composableBuilder(column: $table.localId, builder: (column) => column);

  GeneratedColumn<String> get dbName =>
      $composableBuilder(column: $table.dbName, builder: (column) => column);

  GeneratedColumn<String> get mediaRoot =>
      $composableBuilder(column: $table.mediaRoot, builder: (column) => column);
}

class $$PendingRemovalsTableTableManager
    extends
        RootTableManager<
          _$LedgerRegistry,
          $PendingRemovalsTable,
          PendingRemoval,
          $$PendingRemovalsTableFilterComposer,
          $$PendingRemovalsTableOrderingComposer,
          $$PendingRemovalsTableAnnotationComposer,
          $$PendingRemovalsTableCreateCompanionBuilder,
          $$PendingRemovalsTableUpdateCompanionBuilder,
          (
            PendingRemoval,
            BaseReferences<
              _$LedgerRegistry,
              $PendingRemovalsTable,
              PendingRemoval
            >,
          ),
          PendingRemoval,
          PrefetchHooks Function()
        > {
  $$PendingRemovalsTableTableManager(
    _$LedgerRegistry db,
    $PendingRemovalsTable table,
  ) : super(
        TableManagerState(
          db: db,
          table: table,
          createFilteringComposer: () =>
              $$PendingRemovalsTableFilterComposer($db: db, $table: table),
          createOrderingComposer: () =>
              $$PendingRemovalsTableOrderingComposer($db: db, $table: table),
          createComputedFieldComposer: () =>
              $$PendingRemovalsTableAnnotationComposer($db: db, $table: table),
          updateCompanionCallback:
              ({
                Value<String> localId = const Value.absent(),
                Value<String> dbName = const Value.absent(),
                Value<String> mediaRoot = const Value.absent(),
                Value<int> rowid = const Value.absent(),
              }) => PendingRemovalsCompanion(
                localId: localId,
                dbName: dbName,
                mediaRoot: mediaRoot,
                rowid: rowid,
              ),
          createCompanionCallback:
              ({
                required String localId,
                required String dbName,
                required String mediaRoot,
                Value<int> rowid = const Value.absent(),
              }) => PendingRemovalsCompanion.insert(
                localId: localId,
                dbName: dbName,
                mediaRoot: mediaRoot,
                rowid: rowid,
              ),
          withReferenceMapper: (p0) => p0
              .map(
                (e) => (
                  e.readTable<$PendingRemovalsTable, PendingRemoval>(table),
                  BaseReferences<
                    _$LedgerRegistry,
                    $PendingRemovalsTable,
                    PendingRemoval
                  >(db, table, e),
                ),
              )
              .toList(),
          prefetchHooksCallback: null,
        ),
      );
}

typedef $$PendingRemovalsTableProcessedTableManager =
    ProcessedTableManager<
      _$LedgerRegistry,
      $PendingRemovalsTable,
      PendingRemoval,
      $$PendingRemovalsTableFilterComposer,
      $$PendingRemovalsTableOrderingComposer,
      $$PendingRemovalsTableAnnotationComposer,
      $$PendingRemovalsTableCreateCompanionBuilder,
      $$PendingRemovalsTableUpdateCompanionBuilder,
      (
        PendingRemoval,
        BaseReferences<_$LedgerRegistry, $PendingRemovalsTable, PendingRemoval>,
      ),
      PendingRemoval,
      PrefetchHooks Function()
    >;
typedef $$RegistryMetaTableCreateCompanionBuilder =
    RegistryMetaCompanion Function({
      required String key,
      required String value,
      Value<int> rowid,
    });
typedef $$RegistryMetaTableUpdateCompanionBuilder =
    RegistryMetaCompanion Function({
      Value<String> key,
      Value<String> value,
      Value<int> rowid,
    });

class $$RegistryMetaTableFilterComposer
    extends Composer<_$LedgerRegistry, $RegistryMetaTable> {
  $$RegistryMetaTableFilterComposer({
    required super.$db,
    required super.$table,
    super.joinBuilder,
    super.$addJoinBuilderToRootComposer,
    super.$removeJoinBuilderFromRootComposer,
  });
  ColumnFilters<String> get key => $composableBuilder(
    column: $table.key,
    builder: (column) => ColumnFilters(column),
  );

  ColumnFilters<String> get value => $composableBuilder(
    column: $table.value,
    builder: (column) => ColumnFilters(column),
  );
}

class $$RegistryMetaTableOrderingComposer
    extends Composer<_$LedgerRegistry, $RegistryMetaTable> {
  $$RegistryMetaTableOrderingComposer({
    required super.$db,
    required super.$table,
    super.joinBuilder,
    super.$addJoinBuilderToRootComposer,
    super.$removeJoinBuilderFromRootComposer,
  });
  ColumnOrderings<String> get key => $composableBuilder(
    column: $table.key,
    builder: (column) => ColumnOrderings(column),
  );

  ColumnOrderings<String> get value => $composableBuilder(
    column: $table.value,
    builder: (column) => ColumnOrderings(column),
  );
}

class $$RegistryMetaTableAnnotationComposer
    extends Composer<_$LedgerRegistry, $RegistryMetaTable> {
  $$RegistryMetaTableAnnotationComposer({
    required super.$db,
    required super.$table,
    super.joinBuilder,
    super.$addJoinBuilderToRootComposer,
    super.$removeJoinBuilderFromRootComposer,
  });
  GeneratedColumn<String> get key =>
      $composableBuilder(column: $table.key, builder: (column) => column);

  GeneratedColumn<String> get value =>
      $composableBuilder(column: $table.value, builder: (column) => column);
}

class $$RegistryMetaTableTableManager
    extends
        RootTableManager<
          _$LedgerRegistry,
          $RegistryMetaTable,
          RegistryMetaRow,
          $$RegistryMetaTableFilterComposer,
          $$RegistryMetaTableOrderingComposer,
          $$RegistryMetaTableAnnotationComposer,
          $$RegistryMetaTableCreateCompanionBuilder,
          $$RegistryMetaTableUpdateCompanionBuilder,
          (
            RegistryMetaRow,
            BaseReferences<
              _$LedgerRegistry,
              $RegistryMetaTable,
              RegistryMetaRow
            >,
          ),
          RegistryMetaRow,
          PrefetchHooks Function()
        > {
  $$RegistryMetaTableTableManager(_$LedgerRegistry db, $RegistryMetaTable table)
    : super(
        TableManagerState(
          db: db,
          table: table,
          createFilteringComposer: () =>
              $$RegistryMetaTableFilterComposer($db: db, $table: table),
          createOrderingComposer: () =>
              $$RegistryMetaTableOrderingComposer($db: db, $table: table),
          createComputedFieldComposer: () =>
              $$RegistryMetaTableAnnotationComposer($db: db, $table: table),
          updateCompanionCallback: ({
            Value<String> key = const Value.absent(),
            Value<String> value = const Value.absent(),
            Value<int> rowid = const Value.absent(),
          }) => RegistryMetaCompanion(key: key, value: value, rowid: rowid),
          createCompanionCallback:
              ({
                required String key,
                required String value,
                Value<int> rowid = const Value.absent(),
              }) => RegistryMetaCompanion.insert(
                key: key,
                value: value,
                rowid: rowid,
              ),
          withReferenceMapper: (p0) => p0
              .map(
                (e) => (
                  e.readTable<$RegistryMetaTable, RegistryMetaRow>(table),
                  BaseReferences<
                    _$LedgerRegistry,
                    $RegistryMetaTable,
                    RegistryMetaRow
                  >(db, table, e),
                ),
              )
              .toList(),
          prefetchHooksCallback: null,
        ),
      );
}

typedef $$RegistryMetaTableProcessedTableManager =
    ProcessedTableManager<
      _$LedgerRegistry,
      $RegistryMetaTable,
      RegistryMetaRow,
      $$RegistryMetaTableFilterComposer,
      $$RegistryMetaTableOrderingComposer,
      $$RegistryMetaTableAnnotationComposer,
      $$RegistryMetaTableCreateCompanionBuilder,
      $$RegistryMetaTableUpdateCompanionBuilder,
      (
        RegistryMetaRow,
        BaseReferences<_$LedgerRegistry, $RegistryMetaTable, RegistryMetaRow>,
      ),
      RegistryMetaRow,
      PrefetchHooks Function()
    >;

class $LedgerRegistryManager {
  final _$LedgerRegistry _db;
  $LedgerRegistryManager(this._db);
  $$LocalLedgersTableTableManager get localLedgers =>
      $$LocalLedgersTableTableManager(_db, _db.localLedgers);
  $$PendingRemovalsTableTableManager get pendingRemovals =>
      $$PendingRemovalsTableTableManager(_db, _db.pendingRemovals);
  $$RegistryMetaTableTableManager get registryMeta =>
      $$RegistryMetaTableTableManager(_db, _db.registryMeta);
}
