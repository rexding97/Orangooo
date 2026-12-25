import 'dart:convert';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as hash;
import 'package:cryptography/cryptography.dart';

/// 恢复码不对，或者网盘上的文件被改过、传坏了。
class BackupCryptoException implements Exception {
  const BackupCryptoException();
  @override
  String toString() => '解不开：恢复码不对，或者文件已损坏';
}

/// 网盘备份的密钥。只由恢复码算出来，恢复码丢了就解不开。
class BackupKey {
  BackupKey._(this.code, this._key);

  /// 20 个字符，去掉了容易看错的 I、O、0、1；约 100 位随机数。
  static const alphabet = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
  static const length = 20;

  final String code;
  final Uint8List _key;

  factory BackupKey.generate([Random? random]) {
    final r = random ?? Random.secure();
    return BackupKey.parse([for (var i = 0; i < length; i++) alphabet[r.nextInt(32)]].join())!;
  }

  /// 用户抄的时候可能带空格、横线、小写；位数或字符不对返回 null。
  static BackupKey? parse(String input) {
    final code = input.toUpperCase().replaceAll(RegExp(r'[\s\-_·]'), '');
    if (code.length != length || code.split('').any((c) => !alphabet.contains(c))) return null;
    // HKDF-SHA256，只要一块。恢复码本身够随机，不需要慢哈希。
    final prk = hash.Hmac(hash.sha256, utf8.encode('orangooo-backup')).convert(utf8.encode(code));
    final key = hash.Hmac(hash.sha256, prk.bytes).convert([...utf8.encode('v1'), 1]);
    return BackupKey._(code, Uint8List.fromList(key.bytes));
  }

  /// 分成四个一组，方便抄写。
  String get shown => [for (var i = 0; i < length; i += 4) code.substring(i, i + 4)].join('-');

  /// 网盘上的文件名：看不出是哪张图，同一张图每次算出来都一样。
  String name(String kind, String id) =>
      hash.Hmac(hash.sha256, _key).convert(utf8.encode('name:$kind:$id')).toString().substring(0, 32);

  /// 加密后比原来多出的字节数：开头 4、随机数 12、校验 16。
  static const overhead = 32;

  static const _magic = [0x4f, 0x47, 0x42, 0x31]; // OGB1

  /// 加密一个文件的内容。[kind] 一起参与校验，文件被挪到别的位置也解不开。
  /// 放到另一个线程算，大图片不会让界面卡住。
  Future<Uint8List> seal(List<int> clear, String kind) {
    final key = _key;
    return Isolate.run(() async {
      final box = await AesGcm.with256bits().encrypt(
        clear,
        secretKey: SecretKey(key),
        aad: utf8.encode(kind),
      );
      return Uint8List.fromList([..._magic, ...box.nonce, ...box.cipherText, ...box.mac.bytes]);
    });
  }

  Future<Uint8List> open(List<int> sealed, String kind) {
    final key = _key;
    return Isolate.run(() async {
      if (sealed.length < 32 || !_startsWith(sealed, _magic)) throw const BackupCryptoException();
      try {
        final clear = await AesGcm.with256bits().decrypt(
          SecretBox(
            sealed.sublist(16, sealed.length - 16),
            nonce: sealed.sublist(4, 16),
            mac: Mac(sealed.sublist(sealed.length - 16)),
          ),
          secretKey: SecretKey(key),
          aad: utf8.encode(kind),
        );
        return Uint8List.fromList(clear);
      } on SecretBoxAuthenticationError {
        throw const BackupCryptoException();
      }
    });
  }

  static bool _startsWith(List<int> a, List<int> b) {
    for (var i = 0; i < b.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
}
