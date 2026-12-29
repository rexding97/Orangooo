import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/media/media_store.dart';
import 'package:chengtuan_ledger/p2p/p2p_contracts.dart';
import 'package:chengtuan_ledger/p2p/session/blob_store.dart';
import 'package:chengtuan_ledger/p2p/session/drift_blob_references.dart';
import 'package:chengtuan_ledger/p2p/session/frames.dart';
import 'package:chengtuan_ledger/p2p/session/message_channel.dart';
import 'package:chengtuan_ledger/p2p/session/p2p_session.dart';
import 'package:chengtuan_ledger/p2p/session/sync_coordinator.dart';
import 'package:crypto/crypto.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

import 'p2p_test_helpers.dart';

Uint8List image(int seed, int size) {
  final random = Random(seed);
  return Uint8List.fromList(
      [0xFF, 0xD8, 0xFF, for (var i = 3; i < size; i++) random.nextInt(256)]);
}

String sha(List<int> bytes) => sha256.convert(bytes).toString();

/// 一台设备的图片目录和它引用的图片。
class Photos {
  Photos(String name, {this.lookup}) {
    dir = Directory.systemTemp.createTempSync('p2p_blob_$name');
    addTearDown(() => dir.deleteSync(recursive: true));
  }

  late final Directory dir;
  final Future<BlobReferences> Function(BlobKey)? lookup;
  final Map<String, String> attachments = {};
  final Set<String> icons = {};

  late final FileBlobStore store = FileBlobStore(
    MediaStore(dir),
    lookup: lookup,
    references: () async => BlobReferences(attachments: {...attachments}, icons: {...icons}),
  );

  File file(String path) => File('${dir.path}/$path');
  File original(String sha, [String ext = '.jpg']) =>
      file('media/originals/${sha.substring(0, 2)}/$sha$ext');
  File thumb(String sha) => file('media/thumbs/$sha.jpg');

  void put(File file, List<int> bytes) {
    file.parent.createSync(recursive: true);
    file.writeAsBytesSync(bytes);
  }

  /// 加一张附件，返回原图编号。
  String add(int seed, {int size = 200000, int thumbSize = 30000}) {
    final bytes = image(seed, size), id = sha(bytes);
    put(original(id), bytes);
    put(thumb(id), image(seed + 1000, thumbSize));
    attachments[id] = '.jpg';
    return id;
  }
}

void main() {
  SessionLedger withPhotos(TestDevice d, Photos photos, {bool originals = true}) => SessionLedger(
        ledgerUuid: testLedger,
        schemaVersion: 14,
        tables: testTables,
        versions: d.versions,
        members: d.members,
        blobs: photos.store,
        allowOriginals: () async => originals,
      );

  Future<(SessionResult, SessionResult)> run(
    TestDevice a,
    Photos pa,
    TestDevice b,
    Photos pb, {
    bool originals = true,
    void Function(MemoryLink a, MemoryLink b)? tweak,
  }) async {
    final (la, lb) = MemoryLink.pair(a.id, b.id);
    tweak?.call(la, lb);
    final results = await Future.wait([
      initiate(a, la, ledger: withPhotos(a, pa, originals: originals)).run(),
      respond(b, lb, ledger: withPhotos(b, pb, originals: originals)).run(),
    ]);
    return (results[0], results[1]);
  }

  test('两边互补缩略图、图标和原图', () async {
    final [a, b] = await family(2);
    final pa = Photos('a'), pb = Photos('b');
    final fromA = [for (var i = 0; i < 6; i++) pa.add(i)];
    final fromB = pb.add(50);
    final icon = image(70, 4000), iconSha = sha(icon);
    pa.put(pa.file('media/icons/$iconSha.png'), icon);
    pa.icons.add(iconSha);
    pb.icons.add(iconSha);
    pb.attachments.addAll(pa.attachments);
    pa.attachments[fromB] = '.png';
    final (ra, rb) = await run(a, pa, b, pb);
    expect((ra.synced, rb.synced, ra.error), (true, true, null));
    for (final id in fromA) {
      expect(pb.original(id).readAsBytesSync(), pa.original(id).readAsBytesSync());
      expect(pb.thumb(id).readAsBytesSync(), pa.thumb(id).readAsBytesSync());
    }
    expect(pa.original(fromB, '.png').readAsBytesSync(), pb.original(fromB).readAsBytesSync());
    expect(pb.file('media/icons/$iconSha.png').readAsBytesSync(), icon);
    expect(await pb.store.missing(originals: true), isEmpty);
    // 重复同步仍有握手消息，但两边都不应再发图片分片。
    late MemoryLink left, right;
    final (againA, againB) = await run(a, pa, b, pb, tweak: (la, lb) {
      left = la;
      right = lb;
    });
    expect((againA.synced, againB.synced), (true, true));
    expect([...left.sent, ...right.sent].where((m) => m.first == FrameKind.blob.index), isEmpty);
  });

  test('不是 Wi-Fi 时只传缩略图；点开时再取原图', () async {
    final [a, b] = await family(2);
    final pa = Photos('a'), pb = Photos('b');
    final id = pa.add(1);
    pb.attachments.addAll(pa.attachments);
    await run(a, pa, b, pb, originals: false);
    expect(pb.thumb(id).existsSync(), isTrue);
    expect(pb.original(id).existsSync(), isFalse);

    final (la, lb) = MemoryLink.pair(b.id, a.id);
    final session = initiate(b, la, ledger: withPhotos(b, pb, originals: false));
    final done = Future.wait([session.run(), respond(a, lb, ledger: withPhotos(a, pa)).run()]);
    final got = await session.fetchOriginal(id);
    expect(got!.readAsBytesSync(), pa.original(id).readAsBytesSync());
    expect(await session.fetchOriginal('b' * 64), isNull);
    await done;
  });

  test('传到一半断线：下次从断的地方接着传', () async {
    final [a, b] = await family(2);
    final pa = Photos('a'), pb = Photos('b');
    final id = pa.add(1, size: 1000000);
    pb.attachments.addAll(pa.attachments);
    pb.put(pb.thumb(id), image(1001, 100));
    await run(a, pa, b, pb, tweak: (la, _) => la.cutAfter = 40);
    final partial = pb.file('p2p_partial/original-$id.part');
    final have = partial.lengthSync();
    expect(have, inExclusiveRange(0, 1000000));
    expect(pb.original(id).existsSync(), isFalse, reason: '没传完的不能放到正式位置');
    late MemoryLink link;
    await run(a, pa, b, pb, tweak: (la, _) => link = la);
    expect(pb.original(id).readAsBytesSync(), pa.original(id).readAsBytesSync());
    expect(link.bytesSent, lessThan(1000000 - have + 20000));
    expect(partial.existsSync(), isFalse);
  });

  test('续传时对方回得比发送返回还快：照样接着传', () async {
    final [a, b] = await family(2);
    final pa = Photos('a'), pb = Photos('b');
    final id = pa.add(1);
    pb.attachments.addAll(pa.attachments);
    pb.put(pb.thumb(id), image(1001, 100));
    pb.put(pb.file('p2p_partial/original-$id.part'),
        pa.original(id).readAsBytesSync().sublist(0, 50000));
    pb.put(pb.file('p2p_partial/original-$id.digest'), id.codeUnits);
    final (_, rb) = await run(a, pa, b, pb,
        tweak: (_, lb) => lb.returnsLate = const Duration(milliseconds: 100));
    expect((rb.synced, rb.error), (true, null));
    expect(pb.original(id).readAsBytesSync(), pa.original(id).readAsBytesSync());
  });

  test('提供方慢读原图后仍留出完整空闲时间给对方校验和重试', () async {
    final [a, b] = await family(2);
    final afterLookup = Stopwatch();
    final pa = Photos('a', lookup: (key) async {
      await Future<void>.delayed(fastSession.idle ~/ 2);
      afterLookup.start();
      return BlobReferences(attachments: {key.sha256: '.jpg'});
    });
    final pb = Photos('b');
    final id = pa.add(1);
    pb.attachments.addAll(pa.attachments);
    pb.put(pb.thumb(id), image(1001, 100));

    await run(a, pa, b, pb);
    afterLookup.stop();
    expect(pb.original(id).readAsBytesSync(), pa.original(id).readAsBytesSync());
    expect(afterLookup.elapsed, greaterThanOrEqualTo(fastSession.idle));
  });

  test('残片坏了：发现摘要不对，丢掉重来一次', () async {
    final [a, b] = await family(2);
    final pa = Photos('a'), pb = Photos('b');
    final id = pa.add(1);
    pb.attachments.addAll(pa.attachments);
    pb.put(pb.file('p2p_partial/original-$id.part'), List.filled(50000, 7));
    pb.put(pb.file('p2p_partial/original-$id.digest'), id.codeUnits);
    await run(a, pa, b, pb);
    expect(pb.original(id).readAsBytesSync(), pa.original(id).readAsBytesSync());
  });

  test('对方的图内容与编号不符，或缩略图不是图片：不收', () async {
    final [a, b] = await family(2);
    final pa = Photos('a'), pb = Photos('b');
    final id = pa.add(1), other = pa.add(2);
    pa.put(pa.original(id), image(99, 200000));
    pa.put(pa.thumb(id), '<html>'.codeUnits);
    pb.attachments.addAll(pa.attachments);
    final (_, rb) = await run(a, pa, b, pb);
    expect(rb.synced, isTrue);
    expect(pb.original(id).existsSync(), isFalse);
    expect(pb.thumb(id).existsSync(), isFalse);
    expect(pb.original(other).existsSync(), isTrue, reason: '一张坏的不影响其他');
  });

  test('只给本账本引用到的图；对方没有时跳过', () async {
    final [a, b] = await family(2);
    final pa = Photos('a'), pb = Photos('b');
    final secret = pa.add(1);
    pa.attachments.clear();
    pb.attachments[secret] = '.jpg';
    final (ra, rb) = await run(a, pa, b, pb);
    expect((ra.synced, rb.synced), (true, true));
    expect(pb.original(secret).existsSync(), isFalse);
    expect(pb.thumb(secret).existsSync(), isFalse);
  });

  test('扩展名和编号不能拼出别的路径', () async {
    final p = Photos('a');
    final id = 'a' * 64;
    p.attachments[id] = '/../../x';
    p.attachments['../../../etc/passwd'] = '.jpg';
    final keys = await p.store.missing(originals: true);
    expect(keys.map((k) => k.sha256).toSet(), {id});
    expect(await p.store.open(const BlobKey('../../x', BlobPart.thumb)), isNull);
    await expectLater(
        p.store.partial(const BlobKey('../../x', BlobPart.thumb)), throwsFormatException);
    final partial = await p.store.partial(BlobKey(id, BlobPart.original));
    await partial.begin(id);
    await p.store.commit(BlobKey(id, BlobPart.original), partial);
    expect(p.original(id).existsSync(), isTrue);
  });

  test('声明过大、发的比声明的多、畸形请求：断开', () async {
    final id = 'a' * 64;
    Map<String, dynamic> head(int size, {String part = 'original'}) => {
          'type': 'blob_head',
          'msg_id': 1000,
          'sha256': id,
          'part': part,
          'offset': 0,
          'size': size,
          'digest': id,
        };
    Frame chunk(int size, {bool last = false}) =>
        Frame(kind: FrameKind.blob, last: last, msgId: 1000, payload: Uint8List(size));
    final cases = <String, (List<Object>, P2pErrorCode)>{
      '原图超过 30 MiB': ([head(maxBlobBytes + 1)], P2pErrorCode.tooLarge),
      '缩略图超过上限': ([head(11 * 1024 * 1024, part: 'thumb')], P2pErrorCode.tooLarge),
      '比声明的多': ([head(10), chunk(11)], P2pErrorCode.tooLarge),
      '提前说完了': ([head(10), chunk(5, last: true)], P2pErrorCode.protoMismatch),
      '编号不合法': (
        [
          {'type': 'blob_get', 'sha256': '../x', 'part': 'thumb', 'offset': 0},
        ],
        P2pErrorCode.protoMismatch
      ),
      '从负的位置开始': (
        [
          {'type': 'blob_get', 'sha256': id, 'part': 'thumb', 'offset': -1},
        ],
        P2pErrorCode.protoMismatch
      ),
      '一次要太多': (
        [
          for (var i = 0; i < 200; i++)
            {
              'type': 'blob_get',
              'sha256': i.toRadixString(16).padLeft(64, '0'),
              'part': 'thumb',
              'offset': 0,
            },
        ],
        P2pErrorCode.rateLimited
      ),
    };
    for (final MapEntry(key: name, value: (messages, code)) in cases.entries) {
      final [a, b] = await family(2);
      final pb = Photos('b')..attachments[id] = '.jpg';
      final (la, lb) = MemoryLink.pair(a.id, b.id);
      final attacker = initiate(a, la);
      final running = attacker.run();
      final result = respond(b, lb, ledger: withPhotos(b, pb)).run();
      await attacker.synced;
      final raw = <Uint8List>[];
      final recorder = MessageChannel(_Recorder(la, raw));
      for (final m in messages) {
        if (m is Frame) {
          raw.add(m.encode());
        } else {
          // 编号调到足够大，避开会话自己用过的。
          await recorder.sendJson(m as Map<String, dynamic>);
        }
      }
      for (var i = 0; i < raw.length; i++) {
        final bytes = Uint8List.fromList(raw[i]);
        if (bytes[0] == FrameKind.json.index) {
          ByteData.sublistView(bytes).setUint32(2, 5000 + i);
        }
        la.inject(bytes);
      }
      expect((await result).error, code, reason: name);
      expect(pb.original(id).existsSync(), isFalse);
      await running;
    }
  });

  test('从账本库列出引用：只含没删除的附件和自定义图标', () async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    await db.customSelect('SELECT 1').get();
    await db.customStatement('PRAGMA foreign_keys = OFF');
    Future<void> insert(String table, Map<String, Object?> values) async {
      // 按表结构把其余必填列补上占位值。
      final columns = await db.customSelect('PRAGMA table_info($table)').get();
      final row = <String, Object?>{
        for (final c in columns)
          if (c.data['notnull'] == 1 && c.data['dflt_value'] == null && c.data['pk'] == 0)
            c.data['name'] as String:
                (c.data['type'] as String).toUpperCase().contains('INT') ? 0 : 'x',
        ...values,
      };
      await db.customStatement(
        'INSERT INTO $table (${row.keys.join(',')}) VALUES (${row.keys.map((_) => '?').join(',')})',
        row.values.toList(),
      );
    }

    await insert('attachments',
        {'uuid': 'u1', 'sha256': 'a' * 64, 'original_path': 'media/originals/aa/a.png'});
    await insert('attachments', {
      'uuid': 'u2',
      'sha256': 'b' * 64,
      'original_path': 'x.jpg',
      'deleted_at': '2026-01-01T00:00:00Z',
    });
    await insert('categories', {
      'uuid': 'c1',
      'icon_type': 'custom',
      'icon_ref': 'media/icons/${'c' * 64}.png',
    });
    await insert('categories',
        {'uuid': 'c2', 'icon_type': 'custom', 'icon_ref': 'media/icons/../../x.png'});
    final refs = await loadBlobReferences(db);
    expect(refs.attachments, {'a' * 64: '.png'});
    expect(refs.icons, {'c' * 64});
    for (final part in [BlobPart.thumb, BlobPart.original]) {
      expect((await lookupBlobReference(db, BlobKey('a' * 64, part))).attachments, refs.attachments);
      expect((await lookupBlobReference(db, BlobKey('b' * 64, part))).attachments, isEmpty);
    }
    expect((await lookupBlobReference(db, BlobKey('c' * 64, BlobPart.icon))).icons, refs.icons);
    expect((await lookupBlobReference(db, BlobKey('a' * 64, BlobPart.icon))).icons, isEmpty);
  });

  group('调度', () {
    /// 两台设备各有一个调度器，按需互连。
    Future<(SyncCoordinator, SyncCoordinator, TestDevice, TestDevice, List<int>)> pair() async {
      final [a, b] = await family(2);
      final dials = <int>[];
      final toA = _Links(), toB = _Links();
      SyncCoordinator make(TestDevice me, TestDevice peer, _Links mine, _Links theirs) =>
          SyncCoordinator(
            identity: me.id,
            incoming: mine.stream,
            timings: fastSession,
            connect: (_) async {
              dials.add(1);
              await Future<void>.delayed(const Duration(milliseconds: 5));
              final (l, r) = MemoryLink.pair(me.id, peer.id);
              theirs.add(r);
              return l;
            },
          )..attach(me.ledger());
      final ca = make(a, b, toA, toB), cb = make(b, a, toB, toA);
      addTearDown(() async {
        await ca.close();
        await cb.close();
      });
      return (ca, cb, a, b, dials);
    }

    PeerDevice peer(TestDevice d) => PeerDevice(
        deviceId: d.id.deviceId, publicKey: d.id.publicKey, name: 'x', memberUuid: 'm');

    test('同时要求同步多次，只建一条连接；连着时直接推送', () async {
      final (ca, _, a, b, dials) = await pair();
      a.versions.edit('x', '1');
      await Future.wait([for (var i = 0; i < 4; i++) ca.sync(testLedger, peer(b))]);
      expect(dials, hasLength(1));
      expect(ca.isActive(testLedger, b.id.deviceId), isTrue);
      a.versions.edit('y', '2');
      ca.poke(testLedger);
      await until(() => b.versions.value('y') == '2');
      expect(dials, hasLength(1));
    });

    test('两边同时发起：两边都成功，最后只留一条', () async {
      final (ca, cb, a, b, _) = await pair();
      a.versions.edit('x', '1');
      b.versions.edit('y', '2');
      await Future.wait([ca.sync(testLedger, peer(b)), cb.sync(testLedger, peer(a))]);
      expect(a.versions.snapshot(), b.versions.snapshot());
      expect(ca.isActive(testLedger, b.id.deviceId), isTrue);
      expect(cb.isActive(testLedger, a.id.deviceId), isTrue);
      a.versions.edit('z', '3');
      ca.poke(testLedger);
      await until(() => b.versions.value('z') == '3');
    });

    test('卸下账本后不再写库，对方再连会被拒', () async {
      final (ca, cb, a, b, _) = await pair();
      for (var i = 0; i < 1000; i++) {
        a.versions.edit('r$i', '1');
      }
      b.versions.applyDelay = const Duration(milliseconds: 100);
      final syncing = ca.sync(testLedger, peer(b));
      final failed = expectLater(syncing, throwsA(isA<P2pException>()));
      await until(() => b.versions.applyCalls > 0);
      await cb.detach(testLedger);
      b.versions.stopped = true;
      await failed;
      await expectLater(ca.sync(testLedger, peer(b)), throwsP2p(P2pErrorCode.wrongLedger));
    });

    test('连不上时原样报错，之后还能再试', () async {
      final [a, b] = await family(2);
      var fail = true;
      final toB = _Links();
      final cb = SyncCoordinator(
          identity: b.id,
          connect: (_) => throw UnimplementedError(),
          incoming: toB.stream,
          timings: fastSession)
        ..attach(b.ledger());
      final results = <SessionResult>[];
      final ca = SyncCoordinator(
        identity: a.id,
        incoming: const Stream.empty(),
        timings: fastSession,
        onResult: (_, r) => results.add(r),
        connect: (_) async {
          if (fail) throw const P2pException(P2pErrorCode.peerOffline);
          final (l, r) = MemoryLink.pair(a.id, b.id);
          toB.add(r);
          return l;
        },
      )..attach(a.ledger());
      await expectLater(ca.sync(testLedger, peer(b)), throwsP2p(P2pErrorCode.peerOffline));
      fail = false;
      a.versions.edit('x', '1');
      await ca.sync(testLedger, peer(b));
      expect(b.versions.value('x'), '1');
      await ca.close();
      await cb.close();
      expect(results.single.synced, isTrue);
    });
  });
}

class _Links {
  final List<PeerLink> _early = [];
  void Function(PeerLink)? _sink;

  Stream<PeerLink> get stream => Stream.multi((c) {
        _sink = c.add;
        _early.forEach(c.add);
      });
  void add(PeerLink link) => _sink == null ? _early.add(link) : _sink!(link);
}

/// 只把要发的内容记下来，不真的发。
class _Recorder implements PeerLink {
  _Recorder(this._inner, this._out);
  final MemoryLink _inner;
  final List<Uint8List> _out;

  @override
  Future<void> send(Uint8List message) async => _out.add(message);
  @override
  Stream<Uint8List> get messages => const Stream.empty();
  @override
  Future<void> close([String? reason]) async {}
  @override
  ({String local, String remote}) get fingerprints => _inner.fingerprints;
  @override
  PathKind get path => _inner.path;
  @override
  String get remoteDeviceId => _inner.remoteDeviceId;
  @override
  Uint8List get remotePublicKey => _inner.remotePublicKey;
}
