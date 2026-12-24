import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:chengtuan_ledger/p2p/identity/p2p_codec.dart';
import 'package:chengtuan_ledger/p2p/p2p_contracts.dart';
import 'package:chengtuan_ledger/p2p/session/frames.dart';
import 'package:chengtuan_ledger/p2p/session/message_channel.dart';
import 'package:chengtuan_ledger/p2p/session/p2p_session.dart';
import 'package:flutter_test/flutter_test.dart';

import 'p2p_test_helpers.dart';

Uint8List jsonFrame(int id, Object body) => Frame(
      kind: FrameKind.json,
      last: true,
      msgId: id,
      payload: Uint8List.fromList(utf8.encode(jsonEncode(body))),
    ).encode();

void main() {
  group('帧', () {
    test('大消息分片后能拼回；单条不超过 16 KiB', () async {
      final a = await identity(1), b = await identity(2);
      final (la, lb) = MemoryLink.pair(a, b);
      final left = MessageChannel(la), right = MessageChannel(lb);
      final text = '账' * 100000;
      await Future.wait([
        left.sendJson({'type': 'x', 'text': text}),
        left.sendJson({'type': 'y'}),
      ]);
      expect(la.sent.length, greaterThan(18));
      expect(la.sent.every((m) => m.length <= maxPeerMessageBytes), isTrue);
      expect((await right.next() as JsonMessage).body['text'], text);
      expect((await right.next() as JsonMessage).type, 'y');
    });

    final cases = <String, (List<Uint8List>, P2pErrorCode)>{
      '太短': ([Uint8List(5)], P2pErrorCode.protoMismatch),
      '超过 16 KiB': ([Uint8List(16385)], P2pErrorCode.protoMismatch),
      '未知类型': (
        [
          Uint8List.fromList([2, 1, 0, 0, 0, 1, 0]),
        ],
        P2pErrorCode.protoMismatch
      ),
      '未知标记': (
        [
          Uint8List.fromList([0, 3, 0, 0, 0, 1, 0]),
        ],
        P2pErrorCode.protoMismatch
      ),
      '不是 JSON': (
        [
          Uint8List.fromList([0, 1, 0, 0, 0, 1, 1, 2, 3]),
        ],
        P2pErrorCode.protoMismatch
      ),
      '不是对象': ([jsonFrame(1, [])], P2pErrorCode.protoMismatch),
      '没有 type': ([jsonFrame(1, {})], P2pErrorCode.protoMismatch),
      '编号倒退': (
        [
          jsonFrame(5, {'type': 'a'}),
          jsonFrame(4, {'type': 'b'}),
        ],
        P2pErrorCode.protoMismatch
      ),
      '两条 JSON 分片交错': (
        [
          Uint8List.fromList([0, 0, 0, 0, 0, 1, 123]),
          Uint8List.fromList([0, 0, 0, 0, 0, 2, 123]),
        ],
        P2pErrorCode.protoMismatch
      ),
      '合并后超过 4 MiB': (
        [
          for (var i = 0; i < 260; i++)
            Frame(
                    kind: FrameKind.json,
                    last: false,
                    msgId: 1,
                    payload: Uint8List(maxFramePayload))
                .encode(),
        ],
        P2pErrorCode.tooLarge
      ),
    };
    for (final MapEntry(key: name, value: (messages, code)) in cases.entries) {
      test('$name：立即断开', () async {
        final (la, lb) = MemoryLink.pair(await identity(1), await identity(2));
        final right = MessageChannel(lb);
        messages.forEach(la.inject);
        await expectLater(() async {
          while (await right.next() != null) {}
        }(), throwsP2p(code));
        expect(lb.closed, isTrue);
        await expectLater(right.next(), throwsP2p(code));
      });
    }

    test('断开后先读完已到的内容，再返回空', () async {
      final (la, lb) = MemoryLink.pair(await identity(1), await identity(2));
      final right = MessageChannel(lb);
      await MessageChannel(la).sendJson({'type': 'a'});
      await la.close();
      expect((await right.next() as JsonMessage).type, 'a');
      expect(await right.next(), isNull);
    });

    test('自己要发的超过 4 MiB 时不发', () async {
      final (la, _) = MemoryLink.pair(await identity(1), await identity(2));
      await expectLater(MessageChannel(la).sendJson({'type': 'a', 'x': 'a' * maxJsonBytes}),
          throwsP2p(P2pErrorCode.tooLarge));
      expect(la.sent, isEmpty);
    });
  });

  group('对账', () {
    test('两台：互相补齐，再连时不重复传', () async {
      final [a, b] = await family(2);
      for (var i = 0; i < 600; i++) {
        a.versions.edit('a$i', '$i');
      }
      b.versions.edit('b1', '早饭');
      b.versions.edit('b2', '删掉的', delete: true);
      final (ra, rb) = await syncPair(a, b);
      expect((ra.synced, rb.synced), (true, true));
      expect(a.versions.snapshot(), b.versions.snapshot());
      expect(b.versions.appliedSizes.every((n) => n <= maxBatchRecords), isTrue);
      expect(a.versions.acked[b.id.deviceId], greaterThan(0));
      expect(b.versions.reconciles, greaterThan(0));
      // 对方刚发来的不会原样发回去。
      expect(rb.sent, 2);
      expect(ra.sent, 600);

      final (again, _) = await syncPair(a, b);
      expect((again.synced, again.applied, again.error), (true, 0, null));
      final (third, _) = await syncPair(b, a);
      expect((third.sent, third.applied), (0, 0));
    });

    test('三台：A 和 C 从不直接连，经 B 接力后一致', () async {
      final [a, b, c] = await family(3);
      a.versions.edit('x', '1');
      c.versions.edit('y', '2');
      await syncPair(a, b);
      await syncPair(b, c);
      await syncPair(a, b);
      expect(a.versions.snapshot(), c.versions.snapshot());
      expect(a.versions.value('y'), '2');
      a.versions.edit('y', '3');
      await syncPair(a, b);
      await syncPair(c, b);
      expect(c.versions.value('y'), '3');
    });

    test('同时改同一笔：两边结果一致并计入冲突', () async {
      final [a, b] = await family(2);
      a.versions.edit('x', '1');
      await syncPair(a, b);
      a.versions.edit('x', '甲');
      b.versions.edit('x', '乙');
      final (ra, rb) = await syncPair(a, b);
      expect(a.versions.snapshot(), b.versions.snapshot());
      expect(ra.conflicts + rb.conflicts, greaterThan(0));
    });

    test('连接期间的新改动会立刻推过去', () async {
      final [a, b] = await family(2);
      final (la, lb) = MemoryLink.pair(a.id, b.id);
      final sa = initiate(a, la), sb = respond(b, lb);
      final done = Future.wait([sa.run(), sb.run()]);
      await Future.wait([sa.synced, sb.synced]);
      b.versions.edit('n', '新的');
      sb.poke();
      await until(() => a.versions.value('n') == '新的');
      await done;
    });

    test('传到一半断线：已确认的不重传，接着传完', () async {
      final [a, b] = await family(2);
      for (var i = 0; i < 2000; i++) {
        a.versions.edit('r$i', '内容$i' * 10);
      }
      final (la, lb) = MemoryLink.pair(a.id, b.id);
      la.cutAfter = 25;
      final cut = await Future.wait([initiate(a, la).run(), respond(b, lb).run()]);
      expect(cut.map((r) => r.synced), everyElement(isFalse));
      expect(cut.first.error, P2pErrorCode.directUnavailable);
      final got = b.versions.rows.length;
      expect(got, inExclusiveRange(0, 2000));
      expect(b.versions.cursors[a.id.deviceId]!.receivedSeq, got);

      final (resumed, _) = await syncPair(a, b);
      expect(resumed.synced, isTrue);
      expect(resumed.sent, 2000 - got);
      expect(b.versions.snapshot(), a.versions.snapshot());
    });

    test('反复在随机位置断线，最终一致', () async {
      final [a, b] = await family(2);
      for (var i = 0; i < 700; i++) {
        (i.isEven ? a : b).versions.edit('r$i', '$i');
      }
      for (final cut in [1, 2, 3, 5, 8, 13]) {
        final (la, lb) = MemoryLink.pair(a.id, b.id);
        (cut.isEven ? la : lb).cutAfter = cut;
        await Future.wait([initiate(a, la).run(), respond(b, lb).run()]);
      }
      await syncPair(b, a);
      expect(a.versions.snapshot(), b.versions.snapshot());
    });

    test('重装后副本编号变了：从头对账，补回全部数据', () async {
      final [a, b] = await family(2);
      for (var i = 0; i < 10; i++) {
        a.versions.edit('a$i', '$i');
        b.versions.edit('b$i', '$i');
      }
      await syncPair(a, b);
      final fresh = FakeVersionStore(77);
      b.versions
        ..rows.clear()
        ..cursors.clear()
        ..seq = 0
        ..replica = fresh.replica;
      final (_, rb) = await syncPair(a, b);
      expect(rb.applied, 20);
      expect(b.versions.snapshot(), a.versions.snapshot());
      b.versions.edit('after', '1');
      await syncPair(a, b);
      expect(a.versions.value('after'), '1');
    });

    test('对方的库退回到旧的一份：两个方向都不漏', () async {
      final [a, b] = await family(2);
      for (var i = 0; i < 5; i++) {
        a.versions.edit('a$i', '$i');
      }
      await syncPair(a, b);
      a.versions
        ..rows.clear()
        ..cursors.clear()
        ..seq = 0;
      a.versions.edit('new', '1');
      await syncPair(a, b);
      expect(b.versions.value('new'), '1');
      expect(a.versions.value('a4'), '4');
      a.versions.edit('new2', '1');
      await syncPair(a, b);
      expect(b.versions.value('new2'), '1');
    });

    test('单批不超过 1 MiB', () async {
      final [a, b] = await family(2);
      for (var i = 0; i < 40; i++) {
        a.versions.edit('big$i', 'x' * 100000);
      }
      await syncPair(a, b);
      expect(b.versions.snapshot(), a.versions.snapshot());
      expect(b.versions.appliedSizes.where((n) => n > 0).every((n) => n <= 10), isTrue);
    });

    test('停止后不再写数据库', () async {
      final [a, b] = await family(2);
      for (var i = 0; i < 1000; i++) {
        a.versions.edit('r$i', '$i');
      }
      b.versions.applyDelay = const Duration(milliseconds: 100);
      final (la, lb) = MemoryLink.pair(a.id, b.id);
      final sa = initiate(a, la), sb = respond(b, lb);
      final ra = sa.run();
      sb.run();
      await sb.ready;
      await until(() => b.versions.applyCalls > 0);
      await sb.stop();
      b.versions.stopped = true;
      final calls = b.versions.applyCalls;
      await ra;
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(b.versions.applyCalls, calls);
    });

    test('本机数据库出错：不确认、不推进，标明是本机问题', () async {
      final [a, b] = await family(2);
      a.versions.edit('x', '1');
      b.versions.failApply = true;
      final (_, rb) = await syncPair(a, b);
      expect((rb.synced, rb.localFailure), (false, true));
      expect(a.versions.acked, isEmpty);
      b.versions.failApply = false;
      expect((await syncPair(a, b)).$2.synced, isTrue);
      expect(b.versions.value('x'), '1');
    });

    test('转到服务器的通知能送到；地址不对的不收', () async {
      final [a, b] = await family(2);
      MovedNotice? got;
      final (la, lb) = MemoryLink.pair(a.id, b.id);
      final sa = initiate(a, la);
      final sb = respond(b, lb,
          ledger: SessionLedger(
            ledgerUuid: testLedger,
            schemaVersion: 14,
            tables: testTables,
            versions: b.versions,
            members: b.members,
            onMoved: (notice, from) => got = notice,
          ));
      final done = Future.wait([sa.run(), sb.run()]);
      await sa.sendMoved(const MovedNotice(
          serverUrl: 'https://example.com', ledgerUuid: 'new-ledger', inviteCode: 'ABC123'));
      await done;
      expect(got!.inviteCode, 'ABC123');
      expect(
          () => MovedNotice.fromJson(
              {'server_url': 'javascript:1', 'ledger_uuid': 'x', 'invite_code': 'a'}),
          throwsFormatException);
    });
  });

  group('拒绝', () {
    /// 双方都不成功，且应答方一条数据都没收、也没发。
    Future<(SessionResult, SessionResult)> refused(
      TestDevice a,
      TestDevice b,
      P2pErrorCode code, {
      SessionLedger? aLedger,
    }) async {
      a.versions.edit('secret', '1');
      b.versions.edit('secret2', '1');
      final (la, lb) = MemoryLink.pair(a.id, b.id);
      final results =
          await Future.wait([initiate(a, la, ledger: aLedger).run(), respond(b, lb).run()]);
      expect(results[1].error, code);
      expect(results[0].error, code, reason: '对方要能知道原因');
      expect(results.map((r) => r.synced), everyElement(isFalse));
      expect(b.versions.applyCalls, 0);
      expect(a.versions.applyCalls, 0);
      return (results[0], results[1]);
    }

    test('被移除的设备', () async {
      final [a, b, c] = await family(3);
      await a.members.remove(a.id, c.id.deviceId);
      await refused(c, a, P2pErrorCode.notMember);
      // 没直接参与移除的 B，和 A 同步过之后也会拒绝它。
      await syncPair(a, b);
      c.versions.applyCalls = b.versions.applyCalls = 0;
      await refused(c, b, P2pErrorCode.notMember);
    });

    test('从来不在名单里的设备，自己伪造名单也不行', () async {
      final [a] = await family(1);
      final stranger = await TestDevice.create(8);
      await stranger.openMembers();
      await stranger.members.createRoot(stranger.id, name: 'x', memberUuid: 'x');
      final (la, lb) = MemoryLink.pair(stranger.id, a.id);
      final results = await Future.wait([initiate(stranger, la).run(), respond(a, lb).run()]);
      expect(results[1].error, P2pErrorCode.notMember);
      expect(a.versions.applyCalls, 0);
      // 应答方在确认对方身份之前，不能泄露自己的名单。
      expect(
          lb.sent.any((m) => utf8.decode(m, allowMalformed: true).contains('members')), isFalse);
    });

    test('第三台设备：对方还没听说过我，由我带去的名单证明', () async {
      final [a, b] = await family(2);
      final c = await TestDevice.create(3);
      await a.members.add(a.id, publicKey: c.id.publicKey, name: 'c', memberUuid: 'm3');
      await c.openMembers();
      await c.members.bootstrap(
          root: a.id.deviceId,
          remote: a.members.export(),
          inviter: a.id.deviceId,
          me: c.id);
      expect(b.members.roster.isActive(c.id.deviceId), isFalse);
      final (rc, _) = await syncPair(c, b);
      expect(rc.synced, isTrue);
      expect(b.members.roster.isActive(c.id.deviceId), isTrue);
    });

    test('结构版本不同', () async {
      final [a, b] = await family(2);
      await refused(a, b, P2pErrorCode.schemaMismatch, aLedger: a.ledger(schema: 15));
    });

    test('时间相差超过一天拒绝；相差几分钟只提示', () async {
      final [a, b] = await family(2);
      a.now = () => DateTime.now().add(const Duration(hours: 25));
      await refused(a, b, P2pErrorCode.clockSkew);
      a.now = () => DateTime.now().add(const Duration(minutes: 6));
      final (ra, rb) = await syncPair(a, b);
      expect((ra.synced, ra.clockWarning, rb.clockWarning), (true, true, true));
    });

    test('对方没有这本账', () async {
      final [a, b] = await family(2);
      final (la, lb) = MemoryLink.pair(a.id, b.id);
      final responder = P2pSession.respond(
        channel: MessageChannel(lb),
        identity: b.id,
        resolve: (_) => null,
        timings: fastSession,
      );
      final results = await Future.wait([initiate(a, la).run(), responder.run()]);
      expect(results[0].error, P2pErrorCode.wrongLedger);
    });

    test('两边是同一份数据库的拷贝', () async {
      final [a, b] = await family(2);
      b.versions.replica = a.versions.replica;
      await refused(a, b, P2pErrorCode.wrongLedger);
    });

    /// 拿一条真的 hello 来改，看应答方怎么处理。
    Future<SessionResult> tampered(
      TestDevice a,
      TestDevice b,
      Map<String, dynamic> Function(Map<String, dynamic> hello) change, {
      String tag = '1',
    }) async {
      final (la, lb) = MemoryLink.pair(a.id, b.id, tag: tag);
      final real = P2pSession.initiate(
        channel: MessageChannel(MemoryLink.pair(a.id, b.id).$1),
        identity: a.id,
        ledger: a.ledger(),
        timings: fastSession,
      );
      // 用一对没人应答的连接录下 hello。
      final (record, _) = MemoryLink.pair(a.id, b.id);
      final recorder = initiate(a, record);
      recorder.run().ignore();
      real.stop().ignore();
      while (record.sent.isEmpty) {
        await Future<void>.delayed(Duration.zero);
      }
      final assembler = JsonAssembler();
      Uint8List? whole;
      for (final m in record.sent) {
        whole ??= assembler.add(Frame.decode(m));
      }
      await recorder.stop();
      final responder = respond(b, lb).run();
      final hello = jsonDecode(utf8.decode(whole!)) as Map<String, dynamic>;
      await MessageChannel(la).sendJson(change(hello));
      return responder;
    }

    test('改过的、冒名的、换了连接重放的 hello', () async {
      final [a, b] = await family(2);
      expect((await tampered(a, b, (h) => {...h, 'schema': 13})).error, P2pErrorCode.badSignature);
      expect((await tampered(a, b, (h) => {...h}..remove('sig'))).error,
          P2pErrorCode.badSignature);
      final forged = await (await identity(9)).sign(SignPurpose.hello, {'type': 'hello'});
      expect((await tampered(a, b, (h) => {...h, 'sig': forged['sig']})).error,
          P2pErrorCode.badSignature);
      expect((await tampered(a, b, (h) => h, tag: '2')).error, P2pErrorCode.badSignature);
      expect(b.versions.applyCalls, 0);
    });

    test('协议版本不同时不写任何数据', () async {
      final [a, b] = await family(2);
      final before = b.members.export().length;
      expect((await tampered(a, b, (h) => {...h, 'proto': 2})).error, P2pErrorCode.protoMismatch);
      expect(b.versions.applyCalls, 0);
      expect(b.members.export(), hasLength(before));
    });

    test('对方不回应：到时间就放弃', () async {
      final [a, b] = await family(2);
      final (la, _) = MemoryLink.pair(a.id, b.id);
      final result = await initiate(a, la).run();
      expect(result.error, P2pErrorCode.directUnavailable);
    });
  });

  group('不守约定的对方', () {
    /// 正常握手后，用原始消息和应答方说话。
    Future<(SessionResult, FakeVersionStore)> after(
      List<Map<String, dynamic>> Function(TestDevice me) messages, {
      List<Uint8List> raw = const [],
    }) async {
      final [a, b] = await family(2);
      final (la, lb) = MemoryLink.pair(a.id, b.id);
      final channel = MessageChannel(la);
      final result = respond(b, lb).run();
      await channel.sendJson(await a.id.sign(SignPurpose.hello, {
        'type': 'hello',
        'proto': 1,
        'schema': 14,
        'ledger_uuid': testLedger,
        'replica_id': a.versions.replica,
        'now_ms': DateTime.now().millisecondsSinceEpoch,
        'members': a.members.export(),
        'received_seq': 0,
        'to': b.id.deviceId,
        'fingerprint': la.fingerprints.local,
      }));
      await channel.expect(const {'hello'}, timeout: const Duration(seconds: 2));
      for (final m in messages(a)) {
        await channel.sendJson(m);
      }
      raw.forEach(la.inject);
      return (await result, b.versions);
    }

    Map<String, dynamic> changes(List<Object?> records,
            {int from = 0, int to = 1, Object? more = false, int last = 1}) =>
        {
          'type': 'changes',
          'from_seq': from,
          'to_seq': to,
          'last_seq': last,
          'more': more,
          'records': records,
        };
    Map<String, dynamic> record(TestDevice d, {String table = 'bills'}) {
      d.versions.edit('x', '1', table: table);
      return d.versions.rows['$table/x']!.$1.toJson();
    }

    final cases = <String, List<Map<String, dynamic>> Function(TestDevice)>{
      '不允许的表': (d) => [
            changes([record(d, table: 'sync_meta')]),
          ],
      '记录缺字段': (d) => [
            changes([
              {'t': 'bills', 'u': 'x'},
            ]),
          ],
      '记录里的时钟格式不对': (d) => [
            changes([
              {...record(d), 'h': "1'; DROP TABLE bills"},
            ]),
          ],
      '跳过了一段': (d) => [
            changes([record(d)], from: 5, to: 6, last: 6),
          ],
      '范围倒退': (d) => [changes([], from: 0, to: 5, last: 3)],
      '超过 256 条': (d) => [changes(List.filled(257, record(d)))],
      '没请求过的图片': (d) => [
            {
              'type': 'blob_head',
              'msg_id': 9,
              'sha256': 'a' * 64,
              'part': 'thumb',
              'offset': 0,
              'size': 10,
            },
            {'type': 'ack', 'to_seq': 99},
          ],
      '多余的确认': (d) => [
            {'type': 'ack', 'to_seq': 0},
            {'type': 'ack', 'to_seq': 99},
          ],
    };
    for (final MapEntry(key: name, value: build) in cases.entries) {
      test('$name：断开且不写数据', () async {
        final (result, versions) = await after(build);
        expect(result.error, P2pErrorCode.protoMismatch);
        expect(versions.rows, isEmpty);
      });
    }

    test('没说明就来的图片分片：断开', () async {
      final (result, _) = await after((_) => [], raw: [
        Frame(kind: FrameKind.blob, last: false, msgId: 3, payload: Uint8List(10)).encode(),
      ]);
      expect(result.error, P2pErrorCode.protoMismatch);
    });

    test('不认识的消息类型忽略', () async {
      final (result, versions) = await after((d) => [
            {'type': 'future_feature', 'x': 1},
            changes([record(d)]),
            {'type': 'ack', 'to_seq': 0},
          ]);
      expect(versions.rows, hasLength(1));
      expect(result.applied, 1);
    });
  });

  test('会话层没有引用 WebRTC 和数据库', () {
    final sources = [
      for (final f in Directory('lib/p2p/session').listSync().whereType<File>())
        (f.path, f.readAsStringSync()),
    ];
    for (final (path, text) in sources) {
      expect(text, isNot(contains('flutter_webrtc')), reason: path);
      if (!path.endsWith('drift_blob_references.dart')) {
        expect(text, isNot(contains('data/database')), reason: path);
      }
    }
    for (final f in Directory('lib/p2p/net').listSync().whereType<File>()) {
      expect(f.readAsStringSync(), isNot(contains('data/database')), reason: f.path);
    }
  });
}
