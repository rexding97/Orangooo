import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'p2p_codec.dart';

/// 两边屏幕上显示的 6 位数字。任何一项被人换掉，两边就对不上。
String pairingCode({
  required String ledgerUuid,
  required List<int> inviterKey,
  required List<int> joinerKey,
  required String inviterNonce,
  required String joinerNonce,
  required String inviterFingerprint,
  required String joinerFingerprint,
}) {
  final text = canonicalJson({
    'ledger_uuid': ledgerUuid,
    'inviter_pubkey': b64Encode(inviterKey),
    'joiner_pubkey': b64Encode(joinerKey),
    'inviter_nonce': inviterNonce,
    'joiner_nonce': joinerNonce,
    'inviter_fingerprint': inviterFingerprint,
    'joiner_fingerprint': joinerFingerprint,
  });
  final digest = sha256.convert(utf8.encode('mikanoo/sas/v1\n$text')).bytes;
  final value = (digest[0] << 24) | (digest[1] << 16) | (digest[2] << 8) | digest[3];
  return (value % 1000000).toString().padLeft(6, '0');
}
