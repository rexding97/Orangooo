import 'dart:async';

import 'package:chengtuan_ledger/p2p/p2p_contracts.dart';
import 'package:chengtuan_ledger/p2p/session/message_channel.dart';
import 'package:chengtuan_ledger/p2p/session/sync_coordinator.dart';
import 'package:flutter_test/flutter_test.dart';

import 'p2p_test_helpers.dart';

void main() {
  PeerDevice peer(TestDevice d) => PeerDevice(
      deviceId: d.id.deviceId, publicKey: d.id.publicKey, name: '', memberUuid: '');

  /// 两台设备，[connects] 记录另开的连接。
  Future<(TestDevice, TestDevice, SyncCoordinator, SyncCoordinator, List<String>)> setup() async {
    final [a, b] = await family(2);
    final toA = StreamController<PeerLink>(), toB = StreamController<PeerLink>();
    final connects = <String>[];
    SyncCoordinator make(TestDevice me, TestDevice other, Stream<PeerLink> incoming, Sink<PeerLink> out) =>
        SyncCoordinator(
          identity: me.id,
          incoming: incoming,
          timings: fastSession,
          connect: (_) async {
            connects.add(me.id.deviceId);
            final (mine, theirs) = MemoryLink.pair(me.id, other.id, tag: '${connects.length + 1}');
            out.add(theirs);
            return mine;
          },
        )..attach(me.ledger());
    final ca = make(a, b, toA.stream, toB), cb = make(b, a, toB.stream, toA);
    addTearDown(() async {
      await ca.close();
      await cb.close();
      await toA.close();
      await toB.close();
    });
    return (a, b, ca, cb, connects);
  }

  test('配对的首次同步还没开始，邀请方又要同步：等这一条，不另开连接', () async {
    final (a, b, ca, cb, connects) = await setup();
    a.versions.edit('b1', '早饭');
    final (la, lb) = MemoryLink.pair(a.id, b.id);
    final inviter = ca.untilSynced(
        testLedger, ca.respond(MessageChannel(la), helloTimeout: const Duration(seconds: 5)));
    final extra = ca.sync(testLedger, peer(b));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await cb.untilSynced(testLedger, cb.initiate(MessageChannel(lb), b.ledger()));
    await Future.wait([inviter, extra]);
    expect(connects, isEmpty);
    expect(b.versions.value('b1'), '早饭');
  });

  for (final byA in [true, false]) {
    test('配对的连接被重复的另一条顶掉：接着等留下的那条（${byA ? '甲' : '乙'}另开）', () async {
      final (a, b, ca, cb, _) = await setup();
      a.versions.edit('b1', '早饭');
      final (la, lb) = MemoryLink.pair(a.id, b.id);
      final (ma, mb) = MemoryLink.pair(a.id, b.id, tag: '9');
      final waits = [
        ca.untilSynced(testLedger, ca.respond(MessageChannel(la))),
        cb.untilSynced(testLedger, cb.initiate(MessageChannel(lb), b.ledger())),
        if (byA) ...[
          ca.untilSynced(testLedger, ca.initiate(MessageChannel(ma), a.ledger())),
          cb.untilSynced(testLedger, cb.respond(MessageChannel(mb))),
        ] else ...[
          cb.untilSynced(testLedger, cb.initiate(MessageChannel(mb), b.ledger())),
          ca.untilSynced(testLedger, ca.respond(MessageChannel(ma))),
        ],
      ];
      await Future.wait(waits);
      expect(b.versions.value('b1'), '早饭');
      expect(ca.isActive(testLedger, b.id.deviceId), isTrue);
    });
  }
}
