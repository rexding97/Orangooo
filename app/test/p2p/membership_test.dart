import 'dart:math';

import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/p2p/identity/device_identity.dart';
import 'package:chengtuan_ledger/p2p/identity/drift_membership_store.dart';
import 'package:chengtuan_ledger/p2p/identity/membership.dart';
import 'package:chengtuan_ledger/p2p/identity/p2p_codec.dart';
import 'package:chengtuan_ledger/p2p/p2p_contracts.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

import 'p2p_test_helpers.dart';

void main() {
  Set<String> activeOf(MembershipBook book) => {for (final e in book.roster.active) e.deviceId};

  /// 不经过名单类，直接签一条操作，用来模拟不守规矩的设备。
  Future<Map<String, dynamic>> forge(
    DeviceIdentity by, {
    required DeviceIdentity device,
    String op = 'add',
    int ts = 5000000000000,
    List<String> survivors = const [],
    String ledger = testLedger,
  }) =>
      by.sign(SignPurpose.member, {
        'op': op,
        'ledger_uuid': ledger,
        'device': device.deviceId,
        if (op == 'add') ...{
          'pubkey': b64Encode(device.publicKey),
          'member_uuid': 'mx',
          'name': 'x',
        } else
          'survivors': survivors,
        'by': by.deviceId,
        'ts': ts,
      });

  int nowMs([int offset = 0]) => DateTime.now().millisecondsSinceEpoch + offset;

  test('添加、改名、移除；移除后不能再加回来', () async {
    final [a, b, c] = await family(3);
    expect(activeOf(a.members), {a.id.deviceId, b.id.deviceId, c.id.deviceId});
    expect(a.members.roster.entries[b.id.deviceId]!.memberUuid, 'm2');

    await b.members.rename(b.id, '厨房平板');
    expect(await a.members.merge(b.members.export()), isTrue);
    expect(a.members.roster.entries[b.id.deviceId]!.name, '厨房平板');
    expect(a.members.roster.entries[b.id.deviceId]!.memberUuid, 'm2');

    await a.members.remove(a.id, c.id.deviceId);
    expect(a.members.roster.isRemoved(c.id.deviceId), isTrue);
    await b.members.merge(a.members.export());
    expect(b.members.roster.isActive(c.id.deviceId), isFalse);
    await expectLater(
        a.members.add(a.id, publicKey: c.id.publicKey, name: 'c', memberUuid: 'm3'),
        throwsP2p(P2pErrorCode.notMember));
    // 再合并一次旧名单也回不来。
    expect(await a.members.merge(c.members.export()), isFalse);
    expect(a.members.roster.isActive(c.id.deviceId), isFalse);
  });

  test('被移除的设备不能再操作名单，它私下加的设备一并失效', () async {
    final [a, b, c] = await family(3);
    final friend = await identity(9);
    await c.members.add(c.id, publicKey: friend.publicKey, name: '私加', memberUuid: 'm9');
    await a.members.remove(a.id, c.id.deviceId);
    await a.members.merge(c.members.export());
    expect(activeOf(a.members), {a.id.deviceId, b.id.deviceId});

    // 移除之后再签的，时间写得再早也不行。
    await a.members.merge([
      await forge(c.id, device: await identity(10), ts: 1),
      await forge(c.id, device: a.id, op: 'remove', ts: nowMs(60000)),
    ]);
    expect(activeOf(a.members), {a.id.deviceId, b.id.deviceId});

    await c.members.merge(a.members.export());
    await expectLater(c.members.remove(c.id, a.id.deviceId), throwsP2p(P2pErrorCode.notMember));
  });

  test('移除时保留的设备继续有效，包括由被移除者加进来的和移除创建者本人', () async {
    final [a, b] = await family(2);
    final d = await identity(4);
    await b.members.add(b.id, publicKey: d.publicKey, name: 'd', memberUuid: 'm4');
    await b.members.remove(b.id, a.id.deviceId);
    expect(activeOf(b.members), {b.id.deviceId, d.deviceId});
    // 私加失效的设备可以由在用设备重新加入。
    final e = await identity(5);
    await b.members.merge([await forge(a.id, device: e, ts: nowMs())]);
    expect(b.members.roster.isActive(e.deviceId), isFalse);
    await b.members.add(b.id, publicKey: e.publicKey, name: 'e', memberUuid: 'm5');
    expect(b.members.roster.isActive(e.deviceId), isTrue);
  });

  test('伪造的操作全部丢弃', () async {
    final [a, b] = await family(2);
    final stranger = await identity(8), other = await identity(7);
    final before = activeOf(a.members), size = a.members.export().length;
    final good = await forge(b.id, device: other);
    final selfAdd = await forge(stranger, device: stranger);
    final bad = <Object?>[
      selfAdd, // 自己加自己
      await forge(stranger, device: other), // 陌生人加人
      await forge(stranger, device: a.id, op: 'remove'),
      {...good, 'name': '改过'}, // 签名对不上
      {...good, 'by': a.id.deviceId}, // 冒名
      {...good, 'pubkey': b64Encode(stranger.publicKey)}, // 公钥与编号不符
      await forge(b.id, device: other, ledger: 'another-ledger', ts: nowMs()), // 别的账本
      await forge(b.id, device: other, ts: nowMs(48 * 3600 * 1000)), // 时间在未来
      {...good}..remove('sig'),
      '不是对象',
      null,
      {'op': 'add'},
    ];
    expect(await a.members.merge(bad), isFalse);
    expect(activeOf(a.members), before);
    expect(a.members.export(), hasLength(size));
    // 混在一起时，好的照收。
    expect(await a.members.merge([...bad, await forge(b.id, device: other, ts: nowMs())]), isTrue);
    expect(a.members.roster.isActive(other.deviceId), isTrue);
  });

  test('加入时名单里必须有邀请方和自己，且能连到创建者', () async {
    final [a, b] = await family(2);
    final joiner = await identity(6);
    final book = await MembershipBook.open(MemoryMembershipStore(), testLedger);
    Future<void> join({String? root, DeviceIdentity? inviter}) => book.bootstrap(
          root: root ?? a.id.deviceId,
          remote: a.members.export(),
          inviter: (inviter ?? a.id).deviceId,
          me: joiner,
        );
    await expectLater(join(), throwsP2p(P2pErrorCode.badSignature));
    await a.members.add(a.id, publicKey: joiner.publicKey, name: 'j', memberUuid: 'm6');
    await expectLater(join(root: b.id.deviceId), throwsP2p(P2pErrorCode.badSignature));
    await expectLater(
        join(inviter: await identity(9)), throwsP2p(P2pErrorCode.badSignature));
    expect(book.root, isNull);
    await join();
    expect(activeOf(book), activeOf(a.members));
    await join(); // 重复执行没有影响
    expect(activeOf(book), activeOf(a.members));
  });

  test('不管以什么顺序收到，结果都一样', () async {
    final [a, b, c, d] = await family(4);
    // 各自离线操作，互不知情。
    await b.members.remove(b.id, d.id.deviceId);
    await c.members.add(c.id,
        publicKey: (await identity(11)).publicKey, name: 'n', memberUuid: 'm11');
    await d.members.add(d.id,
        publicKey: (await identity(12)).publicKey, name: 'n', memberUuid: 'm12');
    await a.members.remove(a.id, c.id.deviceId);
    final ops = {
      for (final device in [a, b, c, d])
        for (final op in device.members.export()) canonicalJson(op): op,
    }.values.toList();
    final random = Random(1);
    final results = <String>{};
    for (var i = 0; i < 20; i++) {
      final book = await MembershipBook.open(MemoryMembershipStore(), testLedger);
      final first = [...a.members.export()];
      await book.bootstrap(
          root: a.id.deviceId, remote: first, inviter: a.id.deviceId, me: b.id);
      final shuffled = [...ops]..shuffle(random);
      for (var at = 0; at < shuffled.length; at += 2) {
        await book.merge(shuffled.sublist(at, min(at + 2, shuffled.length)));
      }
      // 每次都会带上完整名单，前面因缺少上下文丢掉的会补回来。
      await book.merge(ops);
      results.add((activeOf(book).toList()..sort()).join(','));
    }
    expect(results, hasLength(1));
  });

  test('写库失败时内存里的名单不变', () async {
    final a = await identity(1);
    final store = MemoryMembershipStore();
    final book = await MembershipBook.open(store, testLedger);
    await book.createRoot(a, name: 'a', memberUuid: 'm1');
    store.failSaves = true;
    await expectLater(
        book.add(a, publicKey: (await identity(2)).publicKey, name: 'b', memberUuid: 'm2'),
        throwsStateError);
    expect(activeOf(book), {a.deviceId});
    store.failSaves = false;
    await book.add(a, publicKey: (await identity(2)).publicKey, name: 'b', memberUuid: 'm2');
    expect(activeOf(book), hasLength(2));
    await expectLater(book.createRoot(a, name: 'a', memberUuid: 'm1'), throwsStateError);
  });

  test('设备名去掉控制字符并截断，不切坏表情', () {
    expect(cleanDeviceName(' 我的\n手机\u0000 '), '我的 手机');
    expect(cleanDeviceName('\n'), '未命名设备');
    final long = cleanDeviceName('😀' * 100);
    expect(long.length, 64);
    expect(long.runes.every((r) => r == '😀'.runes.first), isTrue);
  });

  test('存进账本库：重新打开后一致，重复保存不丢最后同步时间', () async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    final a = await identity(1), b = await identity(2);
    final store = DriftMembershipStore(db);
    final book = await MembershipBook.open(store, testLedger);
    await book.createRoot(a, name: 'A', memberUuid: 'm1');
    await book.add(a, publicKey: b.publicKey, name: 'B', memberUuid: 'm2');
    await store.recordResult(b.deviceId, DateTime.fromMillisecondsSinceEpoch(1234));
    await book.remove(a, b.deviceId);

    final again = await MembershipBook.open(DriftMembershipStore(db), testLedger);
    expect(again.root, a.deviceId);
    expect(activeOf(again), {a.deviceId});
    expect(again.export(), book.export());
    final rows = {for (final r in await db.select(db.p2pDevices).get()) r.deviceId: r};
    expect(rows[a.deviceId]!.status, 'active');
    expect(rows[b.deviceId]!.status, 'removed');
    expect(rows[b.deviceId]!.lastSyncMs, 1234);
    await store.recordResult(b.deviceId, DateTime.fromMillisecondsSinceEpoch(9),
        error: P2pErrorCode.notMember);
    final row = await (db.select(db.p2pDevices)..where((t) => t.deviceId.equals(b.deviceId)))
        .getSingle();
    expect((row.lastSyncMs, row.lastError), (1234, 'not_member'));
  });
}
