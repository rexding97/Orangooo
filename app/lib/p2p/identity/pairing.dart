import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';

import '../net/signal_channels.dart';
import '../p2p_contracts.dart';
import '../session/message_channel.dart';
import '../session/p2p_session.dart' show p2pProtocolVersion;
import 'device_identity.dart';
import 'invite_code.dart';
import 'membership.dart';
import 'p2p_codec.dart';
import 'pairing_code.dart';

const Duration _stepTimeout = Duration(seconds: 20);

/// 等用户核对校验码、点同意的时间。
const Duration _approvalTimeout = Duration(minutes: 5);

/// 一次邀请最多接受的敲门次数，防止有人拿着二维码照片反复骚扰。
const int _maxKnocks = 16;

/// 接受一次敲门，建立直连；由传输层提供。
typedef AcceptKnock = Future<PeerLink> Function(KnockEvent knock, SignalChannel via);

/// 通过某个通道连接邀请方；由传输层提供。
typedef ConnectPeer = Future<PeerLink> Function(PeerDevice peer, SignalChannel via);

abstract class _PairingBase extends ChangeNotifier implements PairingSession {
  PairingStatus _status = const PairingStatus(PairingStep.connecting);
  bool _disposed = false;

  @override
  PairingStatus get status => _status;

  bool get finished => _status.step == PairingStep.done || _status.step == PairingStep.failed;

  void _set(PairingStatus next) {
    if (finished || _disposed) return;
    _status = next;
    notifyListeners();
  }

  /// 首次同步的进度。
  void reportProgress(int done, int total) {
    if (_status.step != PairingStep.syncing) return;
    _set(PairingStatus(PairingStep.syncing,
        code: _status.code, remoteName: _status.remoteName, done: done, total: total));
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}

/// 邀请方：显示二维码 → 有人敲门 → 核对校验码 → 同意后签发 add → 首次同步。
class InviterPairing extends _PairingBase {
  InviterPairing({
    required this._identity,
    required this._members,
    required this._ledgerName,
    required this._schemaVersion,
    required this._deviceName,
    required this._channels,
    required this._accept,
    required this._resolveMember,
    required this._sync,
    String signalUrl = '',
    String accessKey = '',
    List<String> lanAddresses = const [],
    this._now = DateTime.now,
    this._random,
    Duration lifetime = inviteLifetime,
  }) {
    _payload = InvitePayload(
      ledgerUuid: _members.ledgerUuid,
      ledgerName: _ledgerName,
      inviterKey: _identity.publicKey,
      token: randomBytes(32, _random),
      expiresAt: _now().add(lifetime),
      signalUrl: signalUrl,
      accessKey: accessKey,
      lanAddresses: lanAddresses,
    );
    _tokenHash = hashText(_payload.token);
    _status = const PairingStatus(PairingStep.waitingScan);
    _expiry = Timer(lifetime, () {
      if (!_used) _finish(P2pErrorCode.inviteExpired);
    });
  }

  final DeviceIdentity _identity;
  final MembershipBook _members;
  final String _ledgerName;
  final int _schemaVersion;
  final String _deviceName;
  final List<PairingSignal> _channels;
  final AcceptKnock _accept;

  /// 同意之后才确定对方是哪位成员：新成员在这一步才建，拒绝时不会留下空成员。
  final Future<String> Function() _resolveMember;

  /// 同意之后用同一条连接做首次同步，等对方发起；返回时应已同步完。
  final Future<void> Function(MessageChannel channel, String deviceId) _sync;
  final DateTime Function() _now;
  final Random? _random;

  late final InvitePayload _payload;
  late final String _tokenHash;
  late final Timer _expiry;
  final List<StreamSubscription<KnockEvent>> _subscriptions = [];
  final Set<MessageChannel> _open = {};
  int _knocks = 0;
  bool _used = false;
  Completer<bool>? _decision;

  @override
  String get qrText => _payload.encode();
  @override
  DateTime get expiresAt => _payload.expiresAt;
  @override
  String? get joinedLedgerId => null;

  /// 开始等人扫码。至少要有一个通道开成功，否则抛 [P2pException]。
  Future<void> start() async {
    P2pException? failure;
    var opened = 0;
    for (final channel in _channels) {
      _subscriptions.add(channel.knocks.listen((k) => unawaited(_onKnock(k, channel))));
      try {
        await channel.openInvite(_payload.token, _payload.expiresAt.difference(_now()));
        opened++;
      } on P2pException catch (e) {
        failure = e;
      }
    }
    if (opened == 0) {
      final e = failure ?? const P2pException(P2pErrorCode.signalUnavailable);
      _finish(e.code);
      throw e;
    }
  }

  Future<void> _onKnock(KnockEvent knock, PairingSignal via) async {
    // 口令、有效期、是否用过都由自己核对，不依赖发现服务。
    if (finished ||
        _used ||
        knock.tokenHash != _tokenHash ||
        !_now().isBefore(_payload.expiresAt) ||
        ++_knocks > _maxKnocks) {
      return;
    }
    MessageChannel? channel;
    try {
      channel = MessageChannel(await _accept(knock, via));
      _open.add(channel);
      await _talk(channel);
    } on P2pException catch (e) {
      await channel?.bye(e.code.wire);
      // 还没有人拿着有效口令进来之前，一次失败不影响继续等。
      if (channel != null && identical(channel, _winner)) _finish(e.code);
    } on FormatException {
      await channel?.bye(P2pErrorCode.protoMismatch.wire);
      if (channel != null && identical(channel, _winner)) _finish(P2pErrorCode.protoMismatch);
    } catch (_) {
      await channel?.close();
      if (channel != null && identical(channel, _winner)) _finish(P2pErrorCode.directUnavailable);
    } finally {
      _open.remove(channel);
    }
  }

  MessageChannel? _winner;

  Future<void> _talk(MessageChannel channel) async {
    final link = channel.link;
    final hello = await channel.expect(const {'pair_hello'}, timeout: _stepTimeout);
    if (hello['proto'] != p2pProtocolVersion) {
      throw const P2pException(P2pErrorCode.protoMismatch);
    }
    if (readInt(hello, 'schema') != _schemaVersion) {
      throw const P2pException(P2pErrorCode.schemaMismatch);
    }
    if (readLedgerUuid(hello, 'ledger_uuid') != _members.ledgerUuid) {
      throw const P2pException(P2pErrorCode.wrongLedger);
    }
    final token = b64Decode(readText(hello, 'token'), length: 32);
    if (hashText(token) != _tokenHash) throw const P2pException(P2pErrorCode.inviteExpired);
    if (!_now().isBefore(_payload.expiresAt)) {
      throw const P2pException(P2pErrorCode.inviteExpired);
    }
    final joinerNonce = readText(hello, 'nonce', max: 64);
    b64Decode(joinerNonce, length: 32);
    final name = cleanDeviceName(readText(hello, 'name'));
    // 检查和作废之间没有 await：两台设备同时进来也只有一台能用。
    if (_used) throw const P2pException(P2pErrorCode.inviteUsed);
    _used = true;
    _winner = channel;
    unawaited(_closeInvites());

    final nonce = b64Encode(randomBytes(32, _random));
    await channel.sendJson({
      'type': 'pair_challenge',
      'nonce': nonce,
      'name': cleanDeviceName(_deviceName),
      'ledger_name': _ledgerName,
    });
    final code = pairingCode(
      ledgerUuid: _members.ledgerUuid,
      inviterKey: _identity.publicKey,
      joinerKey: link.remotePublicKey,
      inviterNonce: nonce,
      joinerNonce: joinerNonce,
      inviterFingerprint: link.fingerprints.local,
      joinerFingerprint: link.fingerprints.remote,
    );
    final decision = _decision = Completer<bool>();
    _set(PairingStatus(PairingStep.confirmCode, code: code, remoteName: name));
    final approved = await Future.any([
      decision.future.timeout(_approvalTimeout, onTimeout: () => false),
      _untilClosed(channel).then((_) => throw const P2pException(P2pErrorCode.directUnavailable)),
    ]);
    if (!approved) throw const P2pException(P2pErrorCode.codeRejected);

    _set(PairingStatus(PairingStep.syncing, code: code, remoteName: name));
    final memberUuid = await _resolveMember();
    // 先入库再告诉对方：反过来的话，对方以为进来了，本机却不认识它。
    await _members.add(_identity,
        publicKey: link.remotePublicKey, name: name, memberUuid: memberUuid);
    await channel.sendJson({
      'type': 'pair_ok',
      'root': _members.root,
      'member_uuid': memberUuid,
      'members': _members.export(),
    });
    await _sync(channel, link.remoteDeviceId);
    _finish(null);
  }

  /// 等待核对期间对方断开就不用再等了。
  Future<void> _untilClosed(MessageChannel channel) async {
    // 这个阶段对方只可能说 bye；说别的也按不守约定处理。
    if (await channel.peek() != null) return;
  }

  @override
  Future<void> approve() async {
    final decision = _decision;
    if (decision != null && !decision.isCompleted) decision.complete(true);
  }

  @override
  Future<void> reject() async {
    final decision = _decision;
    if (decision != null && !decision.isCompleted) decision.complete(false);
  }

  @override
  Future<void> cancel() async {
    if (finished) return;
    for (final channel in _open.toList()) {
      unawaited(channel.bye(P2pErrorCode.codeRejected.wire));
    }
    _finish(P2pErrorCode.codeRejected);
  }

  Future<void> _closeInvites() async {
    for (final channel in _channels) {
      try {
        await channel.closeInvite(_payload.token);
      } on P2pException {
        // 到期会自己失效。
      }
    }
  }

  void _finish(P2pErrorCode? error) {
    if (finished) return;
    _expiry.cancel();
    for (final s in _subscriptions) {
      unawaited(s.cancel());
    }
    if (!_used) {
      _used = true;
      unawaited(_closeInvites());
    }
    _set(error == null
        ? PairingStatus(PairingStep.done, code: _status.code, remoteName: _status.remoteName)
        : PairingStatus(PairingStep.failed, remoteName: _status.remoteName, error: error));
  }

  @override
  void dispose() {
    unawaited(cancel());
    super.dispose();
  }
}

/// 邀请方同意后，加入方拿到的内容。
class JoinApproval {
  const JoinApproval({
    required this.ledgerUuid,
    required this.ledgerName,
    required this.root,
    required this.members,
    required this.memberUuid,
    required this.inviterDeviceId,
    required this.channel,
  });

  final String ledgerUuid;
  final String ledgerName;

  /// 交给 [MembershipBook.bootstrap]，由它验签并核对。
  final String root;
  final List<dynamic> members;
  final String memberUuid;
  final String inviterDeviceId;

  /// 同一条连接，接着做首次同步（本机发起）。
  final MessageChannel channel;
}

/// 加入方：扫码 → 敲门 → 显示校验码等对方同意 → 建账本 → 首次同步。
class JoinerPairing extends _PairingBase {
  JoinerPairing({
    required this.payload,
    required this._identity,
    required this._deviceName,
    required this._schemaVersion,
    required this._channels,
    required this._connect,
    required this._join,
    this._now = DateTime.now,
    this._random,
  });

  final InvitePayload payload;
  final DeviceIdentity _identity;
  final String _deviceName;
  final int _schemaVersion;

  /// 按顺序尝试：先局域网，再发现服务。用到时才建立。
  final List<Future<PairingSignal> Function()> _channels;
  final ConnectPeer _connect;

  /// 对方同意后：建账本（或沿用本机同一本）、核对名单、首次同步，返回本机账本编号。
  final Future<String> Function(JoinApproval approval) _join;
  final DateTime Function() _now;
  final Random? _random;

  String? _joinedId;
  MessageChannel? _channel;

  @override
  String? get qrText => null;
  @override
  DateTime get expiresAt => payload.expiresAt;
  @override
  String? get joinedLedgerId => _joinedId;

  Future<void> start() async {
    try {
      if (payload.expired(_now())) throw const P2pException(P2pErrorCode.inviteExpired);
      if (payload.inviterDeviceId == _identity.deviceId) {
        throw const P2pException(P2pErrorCode.wrongLedger, 'own_invite');
      }
      final channel = _channel = MessageChannel(await _dial());
      if (finished) {
        await channel.close();
        return;
      }
      await _talk(channel);
    } on P2pException catch (e) {
      await _channel?.bye(e.code.wire);
      _fail(e.code, e.message);
    } on FormatException {
      await _channel?.bye(P2pErrorCode.protoMismatch.wire);
      _fail(P2pErrorCode.protoMismatch);
    } catch (_) {
      await _channel?.close();
      _fail(P2pErrorCode.directUnavailable);
    }
  }

  Future<PeerLink> _dial() async {
    final inviter = PeerDevice(
      deviceId: payload.inviterDeviceId,
      publicKey: payload.inviterKey,
      name: '',
      memberUuid: '',
    );
    var failure = const P2pException(P2pErrorCode.signalUnavailable);
    var ranked = -1;
    for (final open in _channels) {
      if (finished) break;
      try {
        final link = await _connect(inviter, KnockSignalChannel(await open(), payload.token));
        if (link.remoteDeviceId != inviter.deviceId) {
          await link.close();
          throw const P2pException(P2pErrorCode.badSignature, 'inviter');
        }
        return link;
      } on P2pException catch (e) {
        // 都失败时报最能说明问题的那个，而不是最后一个。
        final rank = switch (e.code) {
          P2pErrorCode.signalUnavailable => 0,
          P2pErrorCode.peerOffline => 1,
          P2pErrorCode.directUnavailable => 2,
          _ => 3,
        };
        if (rank > ranked) {
          ranked = rank;
          failure = e;
        }
      }
    }
    throw failure;
  }

  Future<void> _talk(MessageChannel channel) async {
    final link = channel.link;
    final nonce = b64Encode(randomBytes(32, _random));
    await channel.sendJson({
      'type': 'pair_hello',
      'proto': p2pProtocolVersion,
      'schema': _schemaVersion,
      'ledger_uuid': payload.ledgerUuid,
      'token': b64Encode(payload.token),
      'name': cleanDeviceName(_deviceName),
      'nonce': nonce,
    });
    final challenge = await channel.expect(const {'pair_challenge'}, timeout: _stepTimeout);
    final inviterNonce = readText(challenge, 'nonce', max: 64);
    b64Decode(inviterNonce, length: 32);
    final inviterName = cleanDeviceName(readText(challenge, 'name'));
    final code = pairingCode(
      ledgerUuid: payload.ledgerUuid,
      inviterKey: payload.inviterKey,
      joinerKey: _identity.publicKey,
      inviterNonce: inviterNonce,
      joinerNonce: nonce,
      inviterFingerprint: link.fingerprints.remote,
      joinerFingerprint: link.fingerprints.local,
    );
    _set(PairingStatus(PairingStep.confirmCode, code: code, remoteName: inviterName));
    final approval =
        await channel.expect(const {'pair_ok'}, timeout: _approvalTimeout + _stepTimeout);
    final members = approval['members'], root = approval['root'];
    if (members is! List || members.length > maxMemberOps || !isHashText(root)) {
      throw const FormatException('名单不正确');
    }
    _set(PairingStatus(PairingStep.syncing, code: code, remoteName: inviterName));
    _joinedId = await _join(JoinApproval(
      ledgerUuid: payload.ledgerUuid,
      ledgerName: readText(challenge, 'ledger_name', allowEmpty: true),
      root: root as String,
      members: members,
      memberUuid: readText(approval, 'member_uuid'),
      inviterDeviceId: payload.inviterDeviceId,
      channel: channel,
    ));
    _set(PairingStatus(PairingStep.done, code: code, remoteName: inviterName));
  }

  void _fail(P2pErrorCode code, [String? message]) => _set(PairingStatus(PairingStep.failed,
      remoteName: _status.remoteName, error: code, message: message));

  /// 加入方没有同意和拒绝，只能等或取消。
  @override
  Future<void> approve() async {}
  @override
  Future<void> reject() async => cancel();

  @override
  Future<void> cancel() async {
    if (finished) return;
    _fail(P2pErrorCode.codeRejected);
    await _channel?.bye(P2pErrorCode.codeRejected.wire);
  }

  @override
  void dispose() {
    unawaited(cancel());
    super.dispose();
  }
}
