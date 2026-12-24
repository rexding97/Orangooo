import 'dart:convert';

import 'package:chengtuan_ledger/p2p/identity/device_identity.dart';
import 'package:chengtuan_ledger/p2p/identity/invite_code.dart';
import 'package:chengtuan_ledger/p2p/identity/p2p_codec.dart';
import 'package:chengtuan_ledger/p2p/identity/pairing_code.dart';
import 'package:flutter_test/flutter_test.dart';

import 'p2p_test_helpers.dart';

void main() {
  group('编码与签名', () {
    // 与发现服务的固定样例逐字节一致；它变了就说明两端签名对不上。
    const seed = 'AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8';
    const message = <String, dynamic>{
      'device_id': 'Vkdap1RjR0wChd9dvyvKtz2mUTWIOem3dIGy6rEHcIw',
      'nonce': '__79_Pv6-fj39vX08_Lx8O_u7ezr6uno5-bl5OPi4eA',
      'pubkey': 'A6EHv_POEL4dcN0Y50vAmWfk1jCbpQ1fHdyGZBJVMbg',
      'ts_ms': 1798000000000,
      'type': 'auth',
      'watch': [
        'NHUPmL1Z_PyUbaRaqr6TO-FUpLUJThxKv0KGZQXzyX4',
        'ajgD1fBZkCocba-8m6RykhL3yqwIY0zDrnaydSnwOCc',
      ],
    };
    const signature =
        'sGI6LdrIXuIuUnHn1lAfLMyMUOFYGAi2X5UPUEoJ8zLPxVRssWVHAdjarl4xv35PPK8EGb6u6cAGMSilXfSFCQ';

    test('与发现服务的签名样例一致', () async {
      final me = await DeviceIdentity.fromSeed(b64Decode(seed));
      expect(b64Encode(me.publicKey), message['pubkey']);
      expect(me.deviceId, message['device_id']);
      final shuffled = Map.fromEntries(message.entries.toList().reversed);
      expect(utf8.decode(signingInput(SignPurpose.auth, shuffled)),
          startsWith('mikanoo/auth/v1\n{"device_id":"Vkdap1'));
      expect((await me.sign(SignPurpose.auth, shuffled))['sig'], signature);
      expect(
          await verifySigned(SignPurpose.auth, {...message, 'sig': signature},
              publicKey: me.publicKey),
          isTrue);
    });

    test('规范 JSON 的写法固定', () {
      expect(
          canonicalJson({
            'b': 1,
            'a': {
              'd': [true, false, null],
              'c': -5,
            },
            'B': 0,
          }),
          '{"B":0,"a":{"c":-5,"d":[true,false,null]},"b":1}');
      expect(canonicalJson({'t': '橙团 😀 <a>&\'/ " \\ \b\f\n\r\t\u0001\u001f\u2028'}),
          '{"t":"橙团 😀 <a>&\'/ \\" \\\\ \\b\\f\\n\\r\\t\\u0001\\u001f\u2028"}');
      expect(canonicalJson({'z': [], 'y': {}, 'x': '', 'n': 9007199254740993}),
          '{"n":9007199254740993,"x":"","y":{},"z":[]}');
      expect(() => canonicalJson({'a': 1.5}), throwsFormatException);
    });

    test('base64url 只接受唯一写法', () {
      expect(b64Decode('AA'), [0]);
      for (final bad in ['AB', 'AA==', 'A', 'A+', 'A/', 'AA\n', '中文']) {
        expect(() => b64Decode(bad), throwsFormatException, reason: bad);
      }
      expect(() => b64Decode('AA', length: 2), throwsFormatException);
    });

    test('改内容、换用途、换密钥、缺签名都验不过', () async {
      final me = await identity(1), other = await identity(2);
      final signed = await me.sign(SignPurpose.member, {'a': 1});
      Future<bool> check(Map<String, dynamic> fields,
              {SignPurpose purpose = SignPurpose.member, List<int>? key}) =>
          verifySigned(purpose, fields, publicKey: key ?? me.publicKey);
      expect(await check(signed), isTrue);
      expect(await check({...signed, 'a': 2}), isFalse);
      expect(await check({...signed, 'b': 1}), isFalse);
      expect(await check(signed, purpose: SignPurpose.hello), isFalse);
      expect(await check(signed, key: other.publicKey), isFalse);
      expect(await check({'a': 1}), isFalse);
      expect(await check({...signed, 'sig': 'AAAA'}), isFalse);
      expect(await check({...signed, 'sig': 5}), isFalse);
    });
  });

  group('设备身份', () {
    test('同时读取只生成一把，重启后还是同一把', () async {
      final secrets = MemorySecretStore();
      final store = DeviceIdentityStore(secrets);
      expect(await store.existing(), isNull);
      final all = await Future.wait([for (var i = 0; i < 5; i++) store.loadOrCreate()]);
      expect(all.map((e) => e.deviceId).toSet(), hasLength(1));
      expect(secrets.writes, 1);
      expect((await DeviceIdentityStore(secrets).loadOrCreate()).deviceId, all.first.deviceId);
    });

    test('读不出来时报错，不会悄悄换一把', () async {
      final secrets = MemorySecretStore();
      final id = (await DeviceIdentityStore(secrets).loadOrCreate()).deviceId;
      final store = DeviceIdentityStore(secrets);
      secrets.failReads = true;
      await expectLater(store.loadOrCreate(), throwsA(isA<DeviceIdentityUnavailable>()));
      secrets.failReads = false;
      expect((await store.loadOrCreate()).deviceId, id);
      expect(secrets.writes, 1);
      secrets.values.updateAll((_, _) => '坏数据');
      await expectLater(DeviceIdentityStore(secrets).loadOrCreate(),
          throwsA(isA<DeviceIdentityUnavailable>()));
      expect(secrets.writes, 1);
    });

    test('没真正存下来就不能用', () async {
      final secrets = MemorySecretStore()..dropWrites = true;
      await expectLater(DeviceIdentityStore(secrets).loadOrCreate(),
          throwsA(isA<DeviceIdentityUnavailable>()));
    });

    test('主动重置后换新身份；转成文本不带任何密钥内容', () async {
      final store = DeviceIdentityStore(MemorySecretStore());
      final before = await store.loadOrCreate();
      await store.reset();
      expect((await store.loadOrCreate()).deviceId, isNot(before.deviceId));
      expect('$before', 'DeviceIdentity');
    });
  });

  group('配对二维码', () {
    final now = DateTime.utc(2026, 12, 23);
    Future<InvitePayload> sample({List<String> lan = const ['192.168.1.5:40000']}) async =>
        InvitePayload(
          ledgerUuid: testLedger,
          ledgerName: '家庭账本',
          inviterKey: (await identity(1)).publicKey,
          token: b64Decode(b64Encode(List.filled(32, 7))),
          expiresAt: now.add(inviteLifetime),
          signalUrl: 'https://signal.example.com',
          accessKey: 'k',
          lanAddresses: lan,
        );

    test('编码后能原样读回', () async {
      final source = await sample();
      final parsed = InvitePayload.parse('  ${source.encode()}\n');
      expect(parsed.encode(), source.encode());
      expect(parsed.ledgerName, '家庭账本');
      expect(parsed.inviterDeviceId, (await identity(1)).deviceId);
      expect(parsed.expired(now), isFalse);
      expect(parsed.expired(now.add(const Duration(minutes: 16))), isTrue);
    });

    test('不是配对码、被截断、字段不对都报格式错误', () async {
      final good = (await sample()).encode();
      for (final bad in [
        '',
        'https://example.com',
        good.substring(0, good.length - 5),
        'MIKANOO1:${b64Encode(utf8.encode('[]'))}',
        'MIKANOO1:${b64Encode(utf8.encode('{}'))}',
        'MIKANOO1:${'A' * 3000}',
      ]) {
        expect(() => InvitePayload.parse(bad), throwsFormatException, reason: bad);
      }
      final json =
          jsonDecode(utf8.decode(b64Decode(good.substring('MIKANOO1:'.length)))) as Map;
      void rejects(String key, Object? value) => expect(
          () => InvitePayload.parse(
              'MIKANOO1:${b64Encode(utf8.encode(jsonEncode({...json, key: value})))}'),
          throwsFormatException,
          reason: '$key=$value');
      rejects('k', 'AAAA');
      rejects('t', 'AAAA');
      rejects('e', '明天');
      rejects('l', '../x');
      rejects('s', 'file:///etc');
      rejects('s', 'https://u:p@example.com');
      rejects('h', ['8.8.8.8:80']);
      rejects('h', ['192.168.1.5']);
      rejects('h', ['192.168.1.5:99999']);
      rejects('h', ['127.0.0.1:80']);
    });
  });

  test('校验码：固定值，任何一项变化都不同', () {
    String code({
      String ledger = testLedger,
      List<int>? inviter,
      String joinerNonce = 'n2',
      String joinerFp = 'BB',
    }) =>
        pairingCode(
          ledgerUuid: ledger,
          inviterKey: inviter ?? List.filled(32, 1),
          joinerKey: List.filled(32, 2),
          inviterNonce: 'n1',
          joinerNonce: joinerNonce,
          inviterFingerprint: 'AA',
          joinerFingerprint: joinerFp,
        );
    final base = code();
    // 用另一种语言独立算出的值。
    expect(base, '294970');
    expect(code(), base);
    expect(code(ledger: 'x'), isNot(base));
    expect(code(inviter: List.filled(32, 3)), isNot(base));
    expect(code(joinerNonce: 'n3'), isNot(base));
    expect(code(joinerFp: 'CC'), isNot(base));
  });
}
