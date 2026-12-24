import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:chengtuan_ledger/p2p/identity/invite_code.dart';
import 'package:chengtuan_ledger/p2p/identity/membership.dart';
import 'package:chengtuan_ledger/p2p/identity/p2p_codec.dart';
import 'package:chengtuan_ledger/p2p/identity/pairing.dart';
import 'package:chengtuan_ledger/p2p/net/signal_channels.dart';
import 'package:chengtuan_ledger/p2p/p2p_contracts.dart';
import 'package:chengtuan_ledger/p2p/session/frames.dart';
import 'package:chengtuan_ledger/p2p/session/message_channel.dart';
import 'package:chengtuan_ledger/p2p/session/sync_coordinator.dart';
import 'package:flutter_test/flutter_test.dart';

import 'p2p_test_helpers.dart';

/// 只会转交敲门的通道。故意不核对口令，用来确认邀请方自己会核对。
class FakePairingSignal implements PairingSignal {
  final _knocks = StreamController<KnockEvent>.broadcast(sync: true);
  final Set<String> open = {};
  P2pErrorCode? failOpen;

  @override
  Stream<KnockEvent> get knocks => _knocks.stream;
  @override
  Stream<SignalEnvelope> get incoming => const Stream.empty();
  @override
  Stream<PresenceChange> get presence => const Stream.empty();
  @override
  Future<void> openInvite(Uint8List token, Duration ttl) async {
    if (failOpen case final code?) throw P2pException(code);
    open.add(hashText(token));
  }

  @override
  Future<void> closeInvite(Uint8List token) async => open.remove(hashText(token));
  @override
  Future<void> knock(Uint8List token, SignalEnvelope envelope) async =>
      _knocks.add(KnockEvent(tokenHash: hashText(token), envelope: envelope));
  @override
  Future<void> send(SignalEnvelope envelope) async {}
  @override
  Future<void> watch(Set<String> deviceIds) async {}
}

class World {
  late TestDevice a;
  final signal = FakePairingSignal();
  late SyncCoordinator aSync;

  /// 邀请方按 sid 找到对应的那头连接。
  final Map<String, MemoryLink> waiting = {};
  final List<MemoryLink> links = [];
  DateTime now = DateTime.now();
  int membersCreated = 0;
  late InviterPairing inviter;

  static Future<World> create({Duration lifetime = inviteLifetime}) async {
    final w = World();
    w.a = (await family(1)).single;
    w.aSync = SyncCoordinator(
      identity: w.a.id,
      connect: (_) => throw UnimplementedError(),
      incoming: const Stream.empty(),
      timings: fastSession,
    )..attach(w.a.ledger());
    w.inviter = InviterPairing(
      identity: w.a.id,
      members: w.a.members,
      ledgerName: '家庭账本',
      schemaVersion: 14,
      deviceName: '甲的手机',
      channels: [w.signal],
      accept: (knock, via) async => w.waiting.remove(knock.envelope.sid)!,
      resolveMember: () async {
        w.membersCreated++;
        return 'new-member';
      },
      sync: (channel, deviceId) => w.aSync.respond(channel).synced,
      now: () => w.now,
      lifetime: lifetime,
    );
    addTearDown(() async {
      w.inviter.dispose();
      await w.aSync.close();
    });
    return w;
  }

  Future<PeerLink> connect(TestDevice me, PeerDevice peer, SignalChannel via) async {
    final (mine, theirs) = MemoryLink.pair(me.id, a.id);
    final sid = 's${waiting.length}-${me.id.deviceId}-${links.length}';
    waiting[sid] = theirs;
    links.add(mine);
    await via.send(
        await signEnvelope(me.id, to: peer.deviceId, sid: sid, ts: 1, type: 'offer', sdp: 'x'));
    return mine;
  }

  /// 加入方：建自己的名单和数据，然后首次同步。
  JoinerPairing joiner(
    TestDevice me, {
    String? qr,
    int schema = 14,
    List<Future<PairingSignal> Function()>? channels,
    ConnectPeer? connect,
  }) {
    final pairing = JoinerPairing(
      payload: InvitePayload.parse(qr ?? inviter.qrText),
      identity: me.id,
      deviceName: '乙的手机',
      schemaVersion: schema,
      channels: channels ?? [() async => signal],
      connect: connect ?? (peer, via) => this.connect(me, peer, via),
      now: () => now,
      join: (approval) async {
        await me.openMembers();
        await me.members.bootstrap(
          root: approval.root,
          remote: approval.members,
          inviter: approval.inviterDeviceId,
          me: me.id,
        );
        final sync = SyncCoordinator(
          identity: me.id,
          connect: (_) => throw UnimplementedError(),
          incoming: const Stream.empty(),
          timings: fastSession,
        );
        addTearDown(sync.close);
        await sync.initiate(approval.channel, me.ledger()).synced;
        return 'local-1';
      },
    );
    addTearDown(pairing.dispose);
    return pairing;
  }
}

Future<void> reach(PairingSession session, PairingStep step) async {
  if (session.status.step == step) return;
  final done = Completer<void>();
  void check() {
    if (session.status.step == step && !done.isCompleted) done.complete();
  }

  session.addListener(check);
  await done.future.timeout(const Duration(seconds: 5),
      onTimeout: () => fail('停在 ${session.status.step} ${session.status.error}'));
  session.removeListener(check);
}

Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 40));

void main() {
  test('正常配对：两边校验码一致，同意后才加名单并同步数据', () async {
    final w = await World.create();
    final b = await TestDevice.create(2);
    w.a.versions.edit('bill', '12.5');
    await w.inviter.start();
    expect(w.inviter.status.step, PairingStep.waitingScan);
    final j = w.joiner(b);
    final joining = j.start();
    await reach(w.inviter, PairingStep.confirmCode);
    await reach(j, PairingStep.confirmCode);
    expect(w.inviter.status.code, matches(RegExp(r'^\d{6}$')));
    expect(j.status.code, w.inviter.status.code);
    expect((w.inviter.status.remoteName, j.status.remoteName), ('乙的手机', '甲的手机'));
    // 同意之前：没进名单、没建成员、没有任何账本内容发出去。
    expect(w.a.members.roster.active, hasLength(1));
    expect(w.membersCreated, 0);
    expect(w.signal.open, isEmpty, reason: '有人用了就立即作废');

    await w.inviter.approve();
    await joining;
    await reach(w.inviter, PairingStep.done);
    expect((j.status.step, j.joinedLedgerId), (PairingStep.done, 'local-1'));
    expect(b.versions.value('bill'), '12.5');
    expect(b.members.roster.isActive(w.a.id.deviceId), isTrue);
    expect(w.a.members.roster.entries[b.id.deviceId]!.memberUuid, 'new-member');
    expect(w.membersCreated, 1);
  });

  test('邀请方不同意：两边都显示原因，名单和成员都不变', () async {
    final w = await World.create();
    final b = await TestDevice.create(2);
    await w.inviter.start();
    final j = w.joiner(b);
    final joining = j.start();
    await reach(w.inviter, PairingStep.confirmCode);
    await w.inviter.reject();
    await joining;
    await reach(w.inviter, PairingStep.failed);
    expect(j.status.error, P2pErrorCode.codeRejected);
    expect(w.inviter.status.error, P2pErrorCode.codeRejected);
    expect(w.a.members.roster.active, hasLength(1));
    expect(w.membersCreated, 0);
  });

  test('二维码用过一次就作废，第二台拿同一张码进不来', () async {
    final w = await World.create();
    final b = await TestDevice.create(2), c = await TestDevice.create(3);
    await w.inviter.start();
    final qr = w.inviter.qrText;
    final j = w.joiner(b);
    unawaited(j.start());
    await reach(w.inviter, PairingStep.confirmCode);

    final late = w.joiner(c, qr: qr);
    unawaited(late.start());
    await settle();
    expect(late.status.step, isNot(PairingStep.confirmCode));
    expect(w.inviter.status.remoteName, '乙的手机', reason: '不影响正在进行的配对');
    await w.inviter.approve();
    await reach(j, PairingStep.done);
    expect(w.a.members.roster.isActive(c.id.deviceId), isFalse);
  });

  test('两台同时敲门：只有一台进入核对，另一台被告知已用过', () async {
    final w = await World.create();
    final b = await TestDevice.create(2), c = await TestDevice.create(3);
    await w.inviter.start();
    final j1 = w.joiner(b), j2 = w.joiner(c);
    unawaited(j1.start());
    unawaited(j2.start());
    await reach(w.inviter, PairingStep.confirmCode);
    await until(() => j1.finished || j2.finished);
    final steps = [j1.status.step, j2.status.step];
    expect(steps, containsAll([PairingStep.confirmCode, PairingStep.failed]));
    final loser = j1.status.step == PairingStep.failed ? j1 : j2;
    expect(loser.status.error, P2pErrorCode.inviteUsed);
  });

  test('过期的二维码：双方各自拒绝', () async {
    final w = await World.create();
    final b = await TestDevice.create(2);
    await w.inviter.start();
    // 刚过期：扫码方容忍时钟误差会放行，邀请方按自己的时间拒绝。
    w.now = w.now.add(const Duration(minutes: 10, seconds: 1));
    var reached = false;
    final j = w.joiner(b, connect: (peer, via) {
      reached = true;
      return w.connect(b, peer, via);
    });
    unawaited(j.start());
    await until(() => reached);
    await settle();
    expect(w.inviter.status.step, PairingStep.waitingScan);
    expect(w.a.members.roster.active, hasLength(1));
    // 早就过期的，连都不用连。
    w.now = w.now.add(const Duration(minutes: 10));
    final old = w.joiner(b, connect: (_, _) => fail('不应尝试连接'));
    await old.start();
    expect(old.status.error, P2pErrorCode.inviteExpired);
  });

  test('到时间没人扫：自动结束并撤掉登记', () async {
    final w = await World.create(lifetime: const Duration(milliseconds: 30));
    await w.inviter.start();
    await reach(w.inviter, PairingStep.failed);
    expect(w.inviter.status.error, P2pErrorCode.inviteExpired);
    expect(w.signal.open, isEmpty);
  });

  test('口令不对：不理会，真的来了照常配对', () async {
    final w = await World.create();
    final b = await TestDevice.create(2), evil = await TestDevice.create(9);
    await w.inviter.start();
    final good = InvitePayload.parse(w.inviter.qrText);
    final fake = InvitePayload(
      ledgerUuid: good.ledgerUuid,
      ledgerName: good.ledgerName,
      inviterKey: good.inviterKey,
      token: Uint8List(32),
      expiresAt: good.expiresAt,
    );
    unawaited(w.joiner(evil, qr: fake.encode()).start());
    // 敲门时口令对、进来后口令不对。
    final (mine, theirs) = MemoryLink.pair(evil.id, w.a.id);
    w.waiting['x'] = theirs;
    w.signal._knocks.add(KnockEvent(
      tokenHash: hashText(good.token),
      envelope: await signEnvelope(evil.id,
          to: w.a.id.deviceId, sid: 'x', ts: 1, type: 'offer', sdp: 'x'),
    ));
    final channel = MessageChannel(mine);
    await channel.sendJson({
      'type': 'pair_hello',
      'proto': 1,
      'schema': 14,
      'ledger_uuid': testLedger,
      'token': b64Encode(Uint8List(32)),
      'name': 'x',
      'nonce': b64Encode(Uint8List(32)),
    });
    await expectLater(
        channel.expect(const {'pair_challenge'}, timeout: const Duration(seconds: 2)),
        throwsP2p(P2pErrorCode.inviteExpired));
    expect(w.inviter.status.step, PairingStep.waitingScan);

    final j = w.joiner(b);
    unawaited(j.start());
    await reach(w.inviter, PairingStep.confirmCode);
    await w.inviter.approve();
    await reach(j, PairingStep.done);
    expect(w.a.members.roster.isActive(evil.id.deviceId), isFalse);
  });

  test('没等同意就发别的内容：断开，不会被加进来', () async {
    final w = await World.create();
    final b = await TestDevice.create(2);
    await w.inviter.start();
    unawaited(w.joiner(b).start());
    await reach(w.inviter, PairingStep.confirmCode);
    w.links.single.inject(Frame(
      kind: FrameKind.json,
      last: true,
      msgId: 99,
      payload: utf8.encode('{"type":"hello"}'),
    ).encode());
    await reach(w.inviter, PairingStep.failed);
    await w.inviter.approve();
    await settle();
    expect(w.a.members.roster.active, hasLength(1));
  });

  test('核对时任一方取消或断线，另一方马上知道', () async {
    for (final act in ['加入方取消', '邀请方取消', '断线']) {
      final w = await World.create();
      final b = await TestDevice.create(2);
      await w.inviter.start();
      final j = w.joiner(b);
      unawaited(j.start());
      await reach(j, PairingStep.confirmCode);
      switch (act) {
        case '加入方取消':
          await j.cancel();
        case '邀请方取消':
          await w.inviter.cancel();
        case '断线':
          await w.links.single.close();
      }
      await reach(w.inviter, PairingStep.failed);
      await reach(j, PairingStep.failed);
      await w.inviter.approve();
      await settle();
      expect(w.a.members.roster.active, hasLength(1), reason: act);
      expect(w.inviter.status.step, PairingStep.failed, reason: act);
    }
  });

  test('同意后同步到一半断线：名单已有对方，之后可直接补同步', () async {
    final w = await World.create();
    final b = await TestDevice.create(2);
    for (var i = 0; i < 1500; i++) {
      w.a.versions.edit('r$i', 'x' * 50);
    }
    await w.inviter.start();
    final j = w.joiner(b);
    unawaited(j.start());
    await reach(w.inviter, PairingStep.confirmCode);
    w.links.single.cutAfter = w.links.single.sent.length + 3;
    await w.inviter.approve();
    await reach(j, PairingStep.failed);
    expect(j.status.error, P2pErrorCode.directUnavailable);
    expect(b.versions.rows.length, lessThan(1500));
    final (result, _) = await syncPair(b, w.a);
    expect(result.synced, isTrue);
    expect(b.versions.snapshot(), w.a.versions.snapshot());
  });

  test('App 版本不同：两边都说明原因', () async {
    final w = await World.create();
    await w.inviter.start();
    final j = w.joiner(await TestDevice.create(2), schema: 15);
    await j.start();
    expect(j.status.error, P2pErrorCode.schemaMismatch);
    expect(w.inviter.status.step, PairingStep.waitingScan, reason: '还可以换一台再扫');
  });

  test('连上的不是二维码里的那台设备：拒绝', () async {
    final w = await World.create();
    final b = await TestDevice.create(2), evil = await TestDevice.create(9);
    await w.inviter.start();
    final j =
        w.joiner(b, connect: (_, _) async => MemoryLink.pair(b.id, evil.id).$1);
    await j.start();
    expect(j.status.error, P2pErrorCode.badSignature);
  });

  test('扫了自己的码', () async {
    final w = await World.create();
    await w.inviter.start();
    final j = w.joiner(w.a);
    await j.start();
    expect(j.status.error, P2pErrorCode.wrongLedger);
  });

  test('局域网连不上就换发现服务；都失败时报最有用的原因', () async {
    final w = await World.create();
    final b = await TestDevice.create(2);
    await w.inviter.start();
    final lan = FakePairingSignal();
    final order = <String>[];
    var failBoth = true;
    JoinerPairing make() => w.joiner(
          b,
          channels: [
            () async {
              order.add('lan');
              return lan;
            },
            () async {
              order.add('server');
              if (failBoth) throw const P2pException(P2pErrorCode.signalUnavailable);
              return w.signal;
            },
          ],
          connect: (peer, via) async {
            if (order.last == 'lan') throw const P2pException(P2pErrorCode.directUnavailable);
            return w.connect(b, peer, via);
          },
        );
    final first = make();
    await first.start();
    expect(first.status.error, P2pErrorCode.directUnavailable);
    failBoth = false;
    order.clear();
    final second = make();
    unawaited(second.start());
    await reach(second, PairingStep.confirmCode);
    expect(order, ['lan', 'server']);
  });

  test('登记邀请：一个通道失败不要紧，全失败要报错', () async {
    final w = await World.create();
    w.signal.failOpen = P2pErrorCode.rateLimited;
    await expectLater(w.inviter.start(), throwsP2p(P2pErrorCode.rateLimited));
    expect(w.inviter.status.error, P2pErrorCode.rateLimited);
  });

  test('加入方核对名单：邀请方给的名单不对就失败', () async {
    final w = await World.create();
    final b = await TestDevice.create(2);
    final book = await MembershipBook.open(MemoryMembershipStore(), testLedger);
    await expectLater(
      book.bootstrap(
          root: w.a.id.deviceId,
          remote: w.a.members.export(),
          inviter: w.a.id.deviceId,
          me: b.id),
      throwsP2p(P2pErrorCode.badSignature),
    );
  });
}
