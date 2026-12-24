import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

/// 签名用途；写进签名内容，防止把一处的签名拿到另一处用。
enum SignPurpose { auth, signal, member, hello }

const int maxCanonicalDepth = 16;

/// base64url，不带填充。
String b64Encode(List<int> bytes) => base64Url.encode(bytes).replaceAll('=', '');

final RegExp _b64Pattern = RegExp(r'^[A-Za-z0-9_-]*$');

/// 只接受唯一写法：否则同一个编号会有多种字符串形式，比较和去重都会失效。
Uint8List b64Decode(String text, {int? length}) {
  if (!_b64Pattern.hasMatch(text) || text.length % 4 == 1) {
    throw const FormatException('不是有效的 base64url');
  }
  final bytes = base64Url.decode(text.padRight((text.length + 3) ~/ 4 * 4, '='));
  if (b64Encode(bytes) != text || (length != null && bytes.length != length)) {
    throw const FormatException('base64url 内容不正确');
  }
  return bytes;
}

/// 32 字节摘要的文本形式：设备编号、口令摘要都是它。
bool isHashText(Object? value) {
  if (value is! String || value.length != 43) return false;
  try {
    return b64Decode(value).length == 32;
  } on FormatException {
    return false;
  }
}

String hashText(List<int> bytes) => b64Encode(sha256.convert(bytes).bytes);

String deviceIdOf(List<int> publicKey) => hashText(publicKey);

/// 规范 JSON：键按字典序、无空格、数字只用整数。签名两端必须算出完全一样的字节。
String canonicalJson(Object? value) {
  final out = StringBuffer();
  _writeCanonical(out, value, 0);
  return out.toString();
}

void _writeCanonical(StringBuffer out, Object? value, int depth) {
  if (depth > maxCanonicalDepth) throw const FormatException('嵌套太深');
  switch (value) {
    case null || bool() || int() || String():
      out.write(jsonEncode(value));
    case List():
      out.write('[');
      for (var i = 0; i < value.length; i++) {
        if (i > 0) out.write(',');
        _writeCanonical(out, value[i], depth + 1);
      }
      out.write(']');
    case Map():
      if (value.keys.any((k) => k is! String)) throw const FormatException('键必须是文本');
      final keys = value.keys.cast<String>().toList()..sort();
      out.write('{');
      for (var i = 0; i < keys.length; i++) {
        if (i > 0) out.write(',');
        out
          ..write(jsonEncode(keys[i]))
          ..write(':');
        _writeCanonical(out, value[keys[i]], depth + 1);
      }
      out.write('}');
    default:
      throw const FormatException('不支持的数据类型');
  }
}

/// 某用途下要签名的内容；[fields] 里的 `sig` 不参与。
Uint8List signingInput(SignPurpose purpose, Map<String, dynamic> fields) {
  final unsigned = {...fields}..remove('sig');
  return utf8.encode('mikanoo/${purpose.name}/v1\n${canonicalJson(unsigned)}');
}

Uint8List randomBytes(int length, [Random? random]) {
  final source = random ?? Random.secure();
  return Uint8List.fromList(List.generate(length, (_) => source.nextInt(256)));
}

/// 外来文本字段：类型和长度都对才返回。
String readText(Map<dynamic, dynamic> json, String key, {int max = 200, bool allowEmpty = false}) {
  final value = json[key];
  if (value is! String || value.length > max || (!allowEmpty && value.isEmpty)) {
    throw FormatException('字段不正确：$key');
  }
  return value;
}

/// 外来整数字段。
int readInt(Map<dynamic, dynamic> json, String key, {int min = 0, int max = 0x1fffffffffffff}) {
  final value = json[key];
  if (value is! int || value < min || value > max) throw FormatException('字段不正确：$key');
  return value;
}

final RegExp _uuidPattern = RegExp(r'^[0-9A-Za-z_-]{1,64}$');

String readLedgerUuid(Map<dynamic, dynamic> json, String key) {
  final value = readText(json, key, max: 64);
  if (!_uuidPattern.hasMatch(value)) throw FormatException('字段不正确：$key');
  return value;
}
