import 'package:flutter/foundation.dart';

import '../sync_models.dart';

/// 一行数据的版本。先比 [cl]，再比 [hlc]，大的赢。
@immutable
class RowVersion {
  const RowVersion({required this.cl, required this.hlc, required this.vv});

  /// 删除计数：偶数 = 存在，奇数 = 已删除。
  final int cl;

  /// `13位毫秒-6位计数-replica_id`，定长，可以直接按字符串比大小。
  final String hlc;

  /// 这一行包含了哪些数据库副本的改动：replica_id → 该副本的 seq。
  final Map<String, int> vv;

  bool get deleted => cl.isOdd;
}

@immutable
class VersionedRecord {
  const VersionedRecord({
    required this.table,
    required this.uuid,
    required this.version,
    this.record,
  });

  final String table;
  final String uuid;
  final RowVersion version;

  /// 软删除的行也带内容；为空表示只剩墓碑。
  final SyncRecord? record;

  Map<String, dynamic> toJson() => {
        't': table,
        'u': uuid,
        'cl': version.cl,
        'h': version.hlc,
        'vv': version.vv,
        if (record != null) 'rec': record!.toJson(),
      };

  /// 对端数据不可信：格式不对抛 [FormatException]。
  factory VersionedRecord.fromJson(Map<String, dynamic> json) {
    final cl = json['cl'], hlc = json['h'], vv = json['vv'], rec = json['rec'];
    final table = json['t'], uuid = json['u'];
    if (table is! String ||
        uuid is! String ||
        uuid.isEmpty ||
        uuid.length > 200 ||
        cl is! int ||
        cl < 0 ||
        hlc is! String ||
        !hlcPattern.hasMatch(hlc) ||
        vv is! Map ||
        vv.length > 1024 ||
        vv.entries.any((e) => e.key is! String || e.value is! int || (e.value as int) < 0) ||
        (rec != null && rec is! Map)) {
      throw const FormatException('记录格式不正确');
    }
    final record = rec == null ? null : SyncRecord.fromJson(Map<String, dynamic>.from(rec as Map));
    if (record != null && (record.table != table || record.uuid != uuid)) {
      throw const FormatException('记录与版本对不上');
    }
    return VersionedRecord(
      table: table,
      uuid: uuid,
      version: RowVersion(cl: cl, hlc: hlc, vv: vv.cast<String, int>()),
      record: record,
    );
  }

  /// replica_id 是 32 位小写十六进制随机数，拼进 SQL 和 JSON 路径都安全。
  static final RegExp hlcPattern = RegExp(r'^\d{13}-\d{6}-[0-9a-f]{32}$');
}

@immutable
class PeerCursor {
  const PeerCursor({required this.deviceId, required this.replicaId, required this.receivedSeq});

  final String deviceId;
  final String replicaId;

  /// 已收到并落库的、对方的最大 seq。
  final int receivedSeq;
}

class ChangeBatch {
  const ChangeBatch({required this.records, required this.toSeq, required this.more});

  final List<VersionedRecord> records;
  final int toSeq;
  final bool more;
}

class ApplyReport {
  const ApplyReport({this.applied = 0, this.unchanged = 0, this.deferred = 0, this.conflicts = 0});

  final int applied;
  final int unchanged;

  /// 父记录还没到、先暂存的条数。
  final int deferred;
  final int conflicts;
}

/// 收到的修改时间比本机快太多：两台手机有一台时钟不准，整批都没写入。
class ClockSkewException implements Exception {
  const ClockSkewException();
  @override
  String toString() => '两台设备的时间相差太大，请校准手机时间后再同步。';
}

/// 直连账本的版本与合并。实现直接读写账本库。
abstract interface class VersionStore {
  /// 这份数据库的随机编号；重装、恢复后会变。
  Future<String> replicaId();
  Future<int> currentSeq();

  /// (seq, upTo] 之间的改动，按 seq 升序。
  Future<ChangeBatch> changesSince(int seq, {required int upTo, int limit = 256});

  /// 合并一批；数据和 [advance] 游标在同一个事务里落库。
  Future<ApplyReport> apply(
    List<VersionedRecord> records, {
    required String fromDevice,
    PeerCursor? advance,
  });

  /// 对方的副本编号变了时返回 null，从头对账。
  Future<PeerCursor?> cursorOf(String deviceId, {required String replicaId});

  /// 对方确认收到了我的哪个 seq；用来算「待同步」条数。
  Future<void> saveAcked(String deviceId, {required String replicaId, required int seq});

  /// 还有多少条改动没有传到任何一台 / 全部 [deviceIds] 里的设备。
  Future<int> pendingFor(Iterable<String> deviceIds);

  /// 进入设备直连时，把现有数据全部登记成版本基线。调用方负责放进事务。
  Future<void> rebuildBaseline();

  /// 每次会话结束后调用：库存这类计数按日志重算。
  Future<void> reconcileDerived();
}
