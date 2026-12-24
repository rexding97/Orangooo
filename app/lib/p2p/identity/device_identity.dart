import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import 'p2p_codec.dart';

/// 保存私钥的地方；测试里换成内存实现。
abstract interface class SecretStore {
  Future<String?> read(String key);
  Future<void> write(String key, String value);
  Future<void> delete(String key);
}

/// 系统安全存储。
class SecureSecretStore implements SecretStore {
  /// 关掉「出错就清空」：读取偶尔失败时，清空等于让这台手机的配对全部作废。
  /// 单独的命名空间，方便在系统备份里整体排除（见 res/xml/backup_rules.xml）。
  const SecureSecretStore([
    this._storage = const FlutterSecureStorage(
      aOptions: AndroidOptions(resetOnError: false, storageNamespace: storageNamespace),
    ),
  ]);

  static const String storageNamespace = 'mikanoo_p2p';

  final FlutterSecureStorage _storage;

  @override
  Future<String?> read(String key) => _storage.read(key: key);
  @override
  Future<void> write(String key, String value) => _storage.write(key: key, value: value);
  @override
  Future<void> delete(String key) => _storage.delete(key: key);
}

/// 私钥读不出来。不能悄悄换一把新的：那样所有配对都会失效，用户却不知道原因。
class DeviceIdentityUnavailable implements Exception {
  const DeviceIdentityUnavailable();
  @override
  String toString() => '读取本机设备身份失败，请重启手机后再试。';
}

/// 本机设备身份。私钥只留在这个对象里，不提供读取方法。
class DeviceIdentity {
  DeviceIdentity._(this._keyPair, this.publicKey) : deviceId = deviceIdOf(publicKey);

  static Future<DeviceIdentity> fromSeed(List<int> seed) async {
    final pair = await Ed25519().newKeyPairFromSeed(seed);
    final publicKey = await pair.extractPublicKey();
    return DeviceIdentity._(pair, Uint8List.fromList(publicKey.bytes));
  }

  final SimpleKeyPair _keyPair;
  final Uint8List publicKey;
  final String deviceId;

  /// 返回带 `sig` 的新 Map。
  Future<Map<String, dynamic>> sign(SignPurpose purpose, Map<String, dynamic> fields) async {
    final signature = await Ed25519().sign(signingInput(purpose, fields), keyPair: _keyPair);
    return {...fields, 'sig': b64Encode(signature.bytes)};
  }

  @override
  String toString() => 'DeviceIdentity';
}

/// 验签；字段缺失、格式不对、签名不符一律返回 false。
Future<bool> verifySigned(
  SignPurpose purpose,
  Map<String, dynamic> fields, {
  required List<int> publicKey,
}) async {
  final sig = fields['sig'];
  if (sig is! String || publicKey.length != 32) return false;
  try {
    return await Ed25519().verify(
      signingInput(purpose, fields),
      signature: Signature(
        b64Decode(sig, length: 64),
        publicKey: SimplePublicKey(publicKey, type: KeyPairType.ed25519),
      ),
    );
  } on FormatException {
    return false;
  }
}

/// 读取或生成本机身份；全 App 共用一个。
class DeviceIdentityStore {
  DeviceIdentityStore(this._secrets, {this._random});

  static const String _seedKey = 'device_seed_v1';

  final SecretStore _secrets;
  final Random? _random;
  Future<DeviceIdentity>? _loading;

  /// 本机已有身份就返回它，没有返回 null，不会新建。
  Future<DeviceIdentity?> existing() async {
    final String? stored;
    try {
      stored = await _secrets.read(_seedKey);
    } catch (_) {
      throw const DeviceIdentityUnavailable();
    }
    if (stored == null) return null;
    try {
      return await DeviceIdentity.fromSeed(b64Decode(stored, length: 32));
    } on FormatException {
      throw const DeviceIdentityUnavailable();
    }
  }

  /// 首次使用设备直连时生成。同时调用多次也只会生成一把。
  Future<DeviceIdentity> loadOrCreate() {
    final running = _loading;
    if (running != null) return running;
    final loading = _loadOrCreate();
    _loading = loading;
    // 失败后允许重试，不把错误缓存下来。
    loading.then<void>((_) {}, onError: (_) => _loading = null);
    return loading;
  }

  Future<DeviceIdentity> _loadOrCreate() async {
    final found = await existing();
    if (found != null) return found;
    final seed = randomBytes(32, _random);
    try {
      await _secrets.write(_seedKey, b64Encode(seed));
    } catch (_) {
      throw const DeviceIdentityUnavailable();
    }
    // 写完再读一遍：没真正存下来的身份，配对后一重启就丢了。
    final saved = await existing();
    if (saved == null) throw const DeviceIdentityUnavailable();
    return saved;
  }

  /// 换一把新密钥。之后本机在所有账本里都要重新配对，只能在用户明确确认后调用。
  Future<void> reset() async {
    await _secrets.delete(_seedKey);
    _loading = null;
  }
}
