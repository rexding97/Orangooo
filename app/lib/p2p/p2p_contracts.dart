import 'package:flutter/foundation.dart';

/// 设备直连的错误码；中文文案统一在 [P2pError.text]。
enum P2pErrorCode {
  peerOffline('peer_offline', '对方不在线。改动已存在本机，对方上线后自动同步。'),
  directUnavailable('direct_unavailable', '当前网络无法直接连到对方，这次没有同步。连到同一个 Wi-Fi 就可以。'),
  signalUnavailable('signal_unavailable', '连不上发现服务。同一个 Wi-Fi 下仍可同步，记账不受影响。'),
  inviteExpired('invite_expired', '二维码已过期，请让对方重新生成。'),
  inviteUsed('invite_used', '二维码已经用过了，请让对方重新生成。'),
  codeRejected('code_rejected', '对方没有同意这次配对。'),
  notMember('not_member', '这台设备已不在账本的设备名单里。请让对方重新生成二维码，再扫一次。'),
  protoMismatch('proto_mismatch', '两台设备的 App 版本不一致，请都更新到最新版。'),
  schemaMismatch('schema_mismatch', '两台设备的 App 版本不一致，请都更新到最新版。'),
  clockSkew('clock_skew', '两台设备的时间相差太大，请校准手机时间后再同步。'),
  wrongLedger('wrong_ledger', '对方设备上没有这本账。'),
  tooLarge('too_large', '收到的数据超出限制，已停止同步。'),
  badSignature('bad_signature', '无法确认对方设备的身份，已断开。'),
  rateLimited('rate_limited', '操作太频繁，请稍后再试。'),
  localPrepare('local_prepare', '本机原来的这本账没能转成设备直连，账本没有变化。');

  const P2pErrorCode(this.wire, this.text);
  final String wire;
  final String text;

  static P2pErrorCode? fromWire(String? value) {
    for (final code in values) {
      if (code.wire == value) return code;
    }
    return null;
  }
}

class P2pException implements Exception {
  const P2pException(this.code, [this.debug, this.message]);
  final P2pErrorCode code;

  /// 给用户看的具体原因；为空时用 [P2pErrorCode.text]。
  final String? message;

  /// 只用于开发排查，不展示、不写日志。
  final String? debug;
  @override
  String toString() => message ?? code.text;
}

// ---------------------------------------------------------------------------
// 传输
// ---------------------------------------------------------------------------

/// 实际走的路径。没有「中转」这一项：查不到或是中转，就不产生 [PeerLink]。
enum PathKind { host, srflx, prflx }

@immutable
class PeerDevice {
  const PeerDevice({
    required this.deviceId,
    required this.publicKey,
    required this.name,
    required this.memberUuid,
    this.isSelf = false,
    this.online = false,
    this.lastSyncAt,
    this.lastError,
  });

  final String deviceId;
  final Uint8List publicKey;
  final String name;
  final String memberUuid;
  final bool isSelf;
  final bool online;
  final DateTime? lastSyncAt;
  final P2pErrorCode? lastError;
}

abstract interface class PeerLink {
  /// 已验签的对方设备。
  String get remoteDeviceId;
  Uint8List get remotePublicKey;
  PathKind get path;

  /// 双方加密指纹，配对校验码要用：(本机, 对方)。
  ({String local, String remote}) get fingerprints;

  /// 单条不超过 [maxPeerMessageBytes]，有序可靠；对方断开时流结束。
  Stream<Uint8List> get messages;

  /// 发送缓冲过高时会等待。
  Future<void> send(Uint8List message);
  Future<void> close([String? reason]);
}

const int maxPeerMessageBytes = 16384;

@immutable
class SignalEnvelope {
  const SignalEnvelope({
    required this.from,
    required this.to,
    required this.sid,
    required this.ts,
    required this.type,
    required this.sig,
    this.sdp,
    this.publicKey,
  });

  final String from;
  final String to;
  final String sid;
  final int ts;

  /// offer / answer / reject / has_updates。
  final String type;
  final String sig;
  final String? sdp;

  /// 仅配对时携带：对方还不认识我。
  final Uint8List? publicKey;
}

@immutable
class PresenceChange {
  const PresenceChange(this.deviceId, this.online);
  final String deviceId;
  final bool online;
}

/// 交换连接信息的通道：发现服务或局域网，实现不同、用法相同。
abstract interface class SignalChannel {
  Stream<SignalEnvelope> get incoming;
  Stream<PresenceChange> get presence;

  /// 对方不在线抛 [P2pErrorCode.peerOffline]。
  Future<void> send(SignalEnvelope envelope);

  /// 更新关注的设备。
  Future<void> watch(Set<String> deviceIds);
}

abstract interface class PeerTransport {
  Future<PeerLink> connect(
    PeerDevice peer, {
    required SignalChannel via,
    Duration timeout = const Duration(seconds: 20),
  });

  /// 名单内设备主动连过来的连接。
  Stream<PeerLink> get incoming;
}

// ---------------------------------------------------------------------------
// 给界面用的门面
// ---------------------------------------------------------------------------

/// 邀请时说明对方是谁。
sealed class InviteAs {
  const InviteAs();
}

/// 我自己的另一台设备。
class InviteMyDevice extends InviteAs {
  const InviteMyDevice();
}

class InviteMember extends InviteAs {
  const InviteMember(this.memberUuid);
  final String memberUuid;
}

class InviteNewMember extends InviteAs {
  const InviteNewMember(this.name);
  final String name;
}

enum PairingStep {
  /// 邀请方：正在显示二维码。
  waitingScan,
  connecting,

  /// 两边都显示 [PairingStatus.code]，邀请方要点同意。
  confirmCode,

  /// 已同意，正在传账本。
  syncing,
  done,
  failed,
}

@immutable
class PairingStatus {
  const PairingStatus(
    this.step, {
    this.code,
    this.remoteName,
    this.done = 0,
    this.total = 0,
    this.error,
    this.message,
  });

  final PairingStep step;
  final String? code;
  final String? remoteName;
  final int done;
  final int total;
  final P2pErrorCode? error;

  /// 比 [error] 更具体的说明，有就优先显示。
  final String? message;
}

/// 一次配对。邀请方和加入方共用。
abstract interface class PairingSession implements Listenable {
  /// 仅邀请方有：二维码内容。
  String? get qrText;
  DateTime? get expiresAt;
  PairingStatus get status;

  /// 仅邀请方：核对校验码后同意或拒绝。
  Future<void> approve();
  Future<void> reject();
  Future<void> cancel();

  /// 加入方完成后是新账本的 localId。
  String? get joinedLedgerId;
}

enum ConflictState { fresh, seen, restored }

@immutable
class ConflictEntry {
  const ConflictEntry({
    required this.id,
    required this.table,
    required this.rowUuid,
    required this.lost,
    required this.kept,
    required this.lostDeviceName,
    required this.createdAt,
    required this.state,
    this.keptDeleted = false,
  });

  final int id;
  final String table;
  final String rowUuid;

  /// 同步记录里的 data 部分。
  final Map<String, dynamic> lost;
  final Map<String, dynamic> kept;
  final String lostDeviceName;
  final DateTime createdAt;
  final ConflictState state;
  final bool keptDeleted;
}

@immutable
class ConnectAttempt {
  const ConnectAttempt({
    required this.at,
    required this.peerName,
    required this.viaLan,
    required this.elapsed,
    this.path,
    this.error,
  });

  final DateTime at;
  final String peerName;
  final bool viaLan;
  final Duration elapsed;
  final PathKind? path;
  final P2pErrorCode? error;
}

/// 有人把这本账转到了服务器，之后要用服务器账号继续。
@immutable
class LedgerMoved {
  const LedgerMoved({
    required this.serverUrl,
    required this.ledgerUuid,
    required this.inviteCode,
    required this.byDeviceName,
  });

  final String serverUrl;
  final String ledgerUuid;
  final String inviteCode;
  final String byDeviceName;
}

/// 这本账的冲突记录：两边都改过时没有生效的那一版。
abstract interface class ConflictSource implements Listenable {
  /// 第一次读完库之后完成；在这之前 [conflicts] 是空的。
  Future<void> get ready;
  List<ConflictEntry> get conflicts;

  /// 用输掉的那一版作为一次新修改写回；原记录已删除时会恢复它。
  Future<void> restoreConflict(int id);
  Future<void> markConflictsSeen();
}

/// 当前直连账本的设备、冲突和诊断。
abstract interface class P2pLedgerService implements ConflictSource {
  /// 非空时界面要提示用户去服务器上继续。
  LedgerMoved? get moved;

  List<PeerDevice> get devices;
  List<ConnectAttempt> get attempts;

  Future<PairingSession> invite(InviteAs who);

  /// 移除后对方无法再同步，但它已有的数据删不掉。
  Future<void> removeDevice(String deviceId);
  Future<void> renameThisDevice(String name);
}

@immutable
class P2pSettings {
  const P2pSettings({
    this.signalUrl = '',
    this.signalAccessKey = '',
    this.builtInSignal = false,
    this.keepAlive = true,
    this.startOnBoot = true,
    this.originalsOnWifi = true,
  });

  /// 源码里不预置地址；打包时可以带一个默认的，用户没填过就用它。
  final String signalUrl;
  final String signalAccessKey;

  /// true = 现在用的是安装包自带的发现服务，不是用户自己填的。
  final bool builtInSignal;
  final bool keepAlive;
  final bool startOnBoot;

  /// true = Wi-Fi 下自动传原图；false = 点开才传。
  final bool originalsOnWifi;

  P2pSettings copyWith({
    String? signalUrl,
    String? signalAccessKey,
    bool? keepAlive,
    bool? startOnBoot,
    bool? originalsOnWifi,
  }) => P2pSettings(
    signalUrl: signalUrl ?? this.signalUrl,
    signalAccessKey: signalAccessKey ?? this.signalAccessKey,
    builtInSignal: builtInSignal,
    keepAlive: keepAlive ?? this.keepAlive,
    startOnBoot: startOnBoot ?? this.startOnBoot,
    originalsOnWifi: originalsOnWifi ?? this.originalsOnWifi,
  );
}

/// 全 App 一个：设备身份、发现服务连接、后台常驻。
abstract interface class P2pNodeService implements Listenable {
  P2pSettings get settings;
  Future<void> updateSettings(P2pSettings settings);

  /// 安装包自带的发现服务地址；没带就是空。
  String get builtInSignalUrl;

  /// 发现服务当前是否连着；没填地址时为 false。
  bool get signalConnected;

  /// 手机里有直连账本时才会启动、才去连发现服务；一本都没有就不连。
  bool get running;
  bool get notificationAllowed;
  bool get batteryUnrestricted;
  Future<void> requestNotification();
  Future<void> openBatterySettings();

  /// 扫码加入；内容不对抛 [FormatException]。会新建一本账，不碰已有的。
  Future<PairingSession> join(String qrText);
}
