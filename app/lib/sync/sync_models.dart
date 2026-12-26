/// 协议 3.1 的通用同步记录。
class SyncRecord {
  const SyncRecord({
    required this.table,
    required this.uuid,
    required this.rev,
    required this.updatedAt,
    required this.deviceId,
    this.deletedAt,
    this.data = const <String, dynamic>{},
  });

  final String table;
  final String uuid;
  final int rev;
  final String updatedAt;
  final String deviceId;
  final String? deletedAt;
  final Map<String, dynamic> data;

  bool get isDeleted => deletedAt != null;

  Map<String, dynamic> toJson() => {
        'table': table,
        'uuid': uuid,
        'rev': rev,
        'updated_at': updatedAt,
        'device_id': deviceId,
        'deleted_at': deletedAt,
        'data': data,
      };

  factory SyncRecord.fromJson(Map<String, dynamic> json) => SyncRecord(
        table: (json['table'] ?? json['table_name'] ?? '').toString(),
        uuid: (json['uuid'] ?? '').toString(),
        rev: (json['rev'] as num?)?.toInt() ?? 0,
        updatedAt: (json['updated_at'] ?? '').toString(),
        deviceId: (json['device_id'] ?? '').toString(),
        deletedAt: json['deleted_at']?.toString(),
        data: json['data'] is Map
            ? Map<String, dynamic>.from(json['data'] as Map)
            : const <String, dynamic>{},
      );
}

class PulledRecord {
  const PulledRecord({required this.record, required this.seq});

  final SyncRecord record;
  final int seq;

  factory PulledRecord.fromJson(Map<String, dynamic> json) => PulledRecord(
        record: SyncRecord.fromJson(json),
        seq: (json['seq'] as num?)?.toInt() ?? 0,
      );
}

class LoginResult {
  const LoginResult({
    required this.token,
    required this.userUuid,
    required this.username,
    required this.display,
    required this.memberUuid,
    required this.ledgerUuid,
    required this.ledgerName,
  });

  final String token;
  final String userUuid;
  final String username;
  final String display;
  final String memberUuid;
  final String ledgerUuid;
  final String ledgerName;

  factory LoginResult.fromJson(Map<String, dynamic> json) {
    final user = (json['user'] as Map?)?.cast<String, dynamic>() ?? const {};
    final ledger =
        (json['ledger'] as Map?)?.cast<String, dynamic>() ?? const {};
    return LoginResult(
      token: (json['token'] ?? '').toString(),
      userUuid: (user['uuid'] ?? '').toString(),
      username: (user['username'] ?? '').toString(),
      display: (user['display'] ?? '').toString(),
      memberUuid: (user['member_uuid'] ?? '').toString(),
      ledgerUuid: (ledger['uuid'] ?? '').toString(),
      ledgerName: (ledger['name'] ?? '').toString(),
    );
  }
}

/// 某个账号加入的一本账本。
class LedgerSummary {
  const LedgerSummary({
    required this.uuid,
    required this.name,
    required this.memberUuid,
    required this.role,
    required this.memberCount,
    required this.active,
    this.billCount,
  });

  final String uuid;
  final String name;
  final String memberUuid;
  final String role;
  final int memberCount;
  final bool active;

  /// 账单笔数；旧服务端不返回时为空。
  final int? billCount;

  factory LedgerSummary.fromJson(Map<String, dynamic> json) => LedgerSummary(
        uuid: (json['uuid'] ?? '').toString(),
        name: (json['name'] ?? '').toString(),
        memberUuid: (json['member_uuid'] ?? '').toString(),
        role: (json['role'] ?? 'member').toString(),
        memberCount: (json['member_count'] as num?)?.toInt() ?? 1,
        active: json['active'] == true,
        billCount: (json['bill_count'] as num?)?.toInt(),
      );
}

/// 切换 / 新建 / 加入账本后返回的当前会话信息。
class LedgerSession {
  const LedgerSession({
    required this.username,
    required this.display,
    required this.memberUuid,
    required this.ledgerUuid,
    required this.ledgerName,
  });

  final String username;
  final String display;
  final String memberUuid;
  final String ledgerUuid;
  final String ledgerName;

  factory LedgerSession.fromJson(Map<String, dynamic> json) {
    final user = (json['user'] as Map?)?.cast<String, dynamic>() ?? const {};
    final ledger = (json['ledger'] as Map?)?.cast<String, dynamic>() ?? const {};
    return LedgerSession(
      username: (user['username'] ?? '').toString(),
      display: (user['display'] ?? '').toString(),
      memberUuid: (user['member_uuid'] ?? '').toString(),
      ledgerUuid: (ledger['uuid'] ?? '').toString(),
      ledgerName: (ledger['name'] ?? '').toString(),
    );
  }
}

class ShareLedgerResult {
  const ShareLedgerResult({required this.code, required this.ledgerUuid});

  final String code;
  final String ledgerUuid;

  factory ShareLedgerResult.fromJson(Map<String, dynamic> json) => ShareLedgerResult(
        code: (json['code'] ?? '').toString(),
        ledgerUuid: (json['ledger_uuid'] ?? '').toString(),
      );
}

class PushResult {
  const PushResult({
    required this.accepted,
    required this.rejected,
    required this.serverSeq,
  });

  final List<String> accepted;
  final List<SyncRecord> rejected;
  final int serverSeq;

  factory PushResult.fromJson(Map<String, dynamic> json) => PushResult(
        accepted: [
          for (final item in (json['accepted'] as List? ?? const []))
            item.toString(),
        ],
        rejected: [
          for (final item in (json['rejected'] as List? ?? const []))
            if (item is Map)
              SyncRecord.fromJson(Map<String, dynamic>.from(item)),
        ],
        serverSeq: (json['server_seq'] as num?)?.toInt() ?? 0,
      );
}

class PullResult {
  const PullResult({
    required this.records,
    required this.nextSince,
    required this.hasMore,
    this.epoch = '',
  });

  final List<PulledRecord> records;
  final int nextSince;
  final bool hasMore;

  /// 服务器数据库的代号：从备份恢复后会换。空串是旧版服务器。
  final String epoch;

  factory PullResult.fromJson(Map<String, dynamic> json) => PullResult(
        records: [
          for (final item in (json['records'] as List? ?? const []))
            if (item is Map)
              PulledRecord.fromJson(Map<String, dynamic>.from(item)),
        ],
        nextSince: (json['next_since'] as num?)?.toInt() ?? 0,
        hasMore: json['has_more'] == true,
        epoch: json['epoch'] as String? ?? '',
      );
}

/// 登录着这个账号的一台设备。
class AccountDevice {
  const AccountDevice({
    required this.id,
    required this.name,
    this.lastSeen,
    this.current = false,
  });

  factory AccountDevice.fromJson(Map<String, dynamic> json) => AccountDevice(
        id: (json['id'] as num?)?.toInt() ?? 0,
        name: (json['name'] ?? '').toString().trim(),
        lastSeen: DateTime.tryParse('${json['last_seen']}')?.toLocal(),
        current: json['current'] == true,
      );

  final int id;
  final String name;
  final DateTime? lastSeen;

  /// 就是正在用的这台。
  final bool current;
}

/// 同步层的统一异常；[statusCode] 为 0 表示本地校验/非网络错误。
/// 公开服务的等级和额度。自己搭的服务器一般没有，这时 [hosted] 为 false。
class ServerPlan {
  const ServerPlan({
    this.hosted = false,
    this.notice = '',
    this.donateUrl = '',
    this.tierName = '',
    this.aiUsed = 0,
    this.aiLimit = 0,
    this.aiShared = false,
    this.storageUsed = 0,
    this.storageLimit = 0,
    this.inviteRequired = false,
  });

  factory ServerPlan.fromJson(Map<String, dynamic> json) {
    int number(String key) => (json[key] as num?)?.toInt() ?? 0;
    String text(String key) =>
        json[key] is String ? (json[key] as String).trim() : '';
    final donate = text('donate_url');
    return ServerPlan(
      hosted: json['hosted'] == true,
      notice: text('notice'),
      donateUrl: donate.startsWith('https://') ? donate : '',
      tierName: text('tier_name'),
      aiUsed: number('ai_used'),
      aiLimit: number('ai_limit'),
      aiShared: json['ai_shared'] == true,
      storageUsed: number('storage_used'),
      storageLimit: number('storage_limit'),
      inviteRequired: json['invite_required'] == true,
    );
  }

  static const none = ServerPlan();

  final bool hosted;

  /// 服务器的主人写给用户的话，比如谁在出钱维持这个服务。
  final String notice;
  final String donateUrl;
  final String tierName;

  /// 今天用掉的 AI 额度和上限；上限为 0 表示不限。[aiShared] 表示同等级的人合用一份。
  final int aiUsed;
  final int aiLimit;
  final bool aiShared;

  /// 图片空间，单位是字节；上限为 0 表示不限。
  final int storageUsed;
  final int storageLimit;

  /// 注册要不要填邀请码。
  final bool inviteRequired;
}

/// 服务器拒收图片时的错误码：账本主人的图片空间用完了。
const storageQuotaExceeded = 'storage_quota_exceeded';

class SyncException implements Exception {
  const SyncException(this.message, {this.statusCode = 0});

  final String message;
  final int statusCode;

  bool get unauthorized => statusCode == 401;

  bool get storageFull => message == storageQuotaExceeded;

  @override
  String toString() => message;
}

/// 明确表示网络不可用（离线），用于主页状态点与自动重试。
class SyncOfflineException extends SyncException {
  const SyncOfflineException([super.message = '网络不可用，稍后会自动重试']);
}
