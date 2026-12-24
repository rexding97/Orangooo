import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'p2p_codec.dart';

const Duration inviteLifetime = Duration(minutes: 10);

/// 扫码方时钟可能比邀请方快；真正的过期由邀请方判断，这里只挡掉明显过期的。
const Duration inviteClockTolerance = Duration(minutes: 5);

/// 二维码内容。不含任何长期密钥和账单内容。
@immutable
class InvitePayload {
  const InvitePayload({
    required this.ledgerUuid,
    required this.ledgerName,
    required this.inviterKey,
    required this.token,
    required this.expiresAt,
    this.signalUrl = '',
    this.accessKey = '',
    this.lanAddresses = const [],
  });

  static const String _prefix = 'MIKANOO1:';
  static const int _maxLength = 2048;

  final String ledgerUuid;
  final String ledgerName;
  final Uint8List inviterKey;

  /// 一次性口令，32 字节。
  final Uint8List token;
  final DateTime expiresAt;

  /// 发现服务地址和访问口令；没配置时为空，只能在同一 Wi-Fi 下配对。
  final String signalUrl;
  final String accessKey;

  /// `IPv4:端口`。
  final List<String> lanAddresses;

  String get inviterDeviceId => deviceIdOf(inviterKey);

  bool expired(DateTime now) => now.isAfter(expiresAt.add(inviteClockTolerance));

  String encode() => _prefix +
      b64Encode(utf8.encode(jsonEncode({
        'l': ledgerUuid,
        'n': ledgerName,
        'k': b64Encode(inviterKey),
        't': b64Encode(token),
        'e': expiresAt.millisecondsSinceEpoch,
        if (signalUrl.isNotEmpty) 's': signalUrl,
        if (accessKey.isNotEmpty) 'a': accessKey,
        if (lanAddresses.isNotEmpty) 'h': lanAddresses,
      })));

  /// 二维码可能是任何东西：内容不对抛 [FormatException]。
  factory InvitePayload.parse(String text) {
    final trimmed = text.trim();
    if (trimmed.length > _maxLength || !trimmed.startsWith(_prefix)) {
      throw const FormatException('这不是设备直连的配对二维码');
    }
    final Object? json;
    try {
      json = jsonDecode(utf8.decode(b64Decode(trimmed.substring(_prefix.length))));
    } on FormatException {
      throw const FormatException('配对二维码已损坏');
    }
    if (json is! Map) throw const FormatException('配对二维码已损坏');
    final hosts = json['h'] ?? const [];
    if (hosts is! List || hosts.length > 8 || !hosts.every(isLanAddress)) {
      throw const FormatException('配对二维码已损坏');
    }
    final signalUrl = json.containsKey('s') ? readText(json, 's', max: 300) : '';
    if (signalUrl.isNotEmpty && !isSignalUrl(signalUrl)) {
      throw const FormatException('配对二维码已损坏');
    }
    return InvitePayload(
      ledgerUuid: readLedgerUuid(json, 'l'),
      ledgerName: readText(json, 'n', allowEmpty: true),
      inviterKey: b64Decode(readText(json, 'k'), length: 32),
      token: b64Decode(readText(json, 't'), length: 32),
      expiresAt: DateTime.fromMillisecondsSinceEpoch(readInt(json, 'e', max: 8640000000000000)),
      signalUrl: signalUrl,
      accessKey: json.containsKey('a') ? readText(json, 'a', max: 300) : '',
      lanAddresses: hosts.cast<String>(),
    );
  }
}

bool isSignalUrl(String value) {
  final uri = Uri.tryParse(value);
  return uri != null &&
      const {'http', 'https', 'ws', 'wss'}.contains(uri.scheme) &&
      uri.host.isNotEmpty &&
      uri.userInfo.isEmpty;
}

/// 只接受内网 IPv4，不让二维码把手机引到公网上的任意地址。
bool isLanAddress(Object? value) {
  if (value is! String || value.length > 21) return false;
  final parts = value.split(':');
  if (parts.length != 2) return false;
  final port = int.tryParse(parts[1]);
  return port != null && port > 0 && port < 65536 && isPrivateIpv4(parts[0]);
}

bool isPrivateIpv4(String host) {
  final parts = host.split('.');
  if (parts.length != 4) return false;
  final bytes = [for (final p in parts) RegExp(r'^\d{1,3}$').hasMatch(p) ? int.parse(p) : -1];
  if (bytes.any((b) => b < 0 || b > 255)) return false;
  return bytes[0] == 10 ||
      (bytes[0] == 172 && bytes[1] >= 16 && bytes[1] < 32) ||
      (bytes[0] == 192 && bytes[1] == 168) ||
      (bytes[0] == 169 && bytes[1] == 254);
}
