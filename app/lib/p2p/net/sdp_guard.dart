import '../p2p_contracts.dart';

const int maxSdpBytes = 7000;

final RegExp _fingerprint = RegExp(r'^sha-256 ((?:[0-9A-F]{2}:){31}[0-9A-F]{2})$');
const Set<String> _directTypes = {'host', 'srflx', 'prflx'};

/// 检查一份 SDP 并返回其中的加密指纹。
///
/// 采用白名单：只允许数据通道、只允许直连地址。出现中转地址或任何不认识的
/// 地址类型都拒绝，抛 [P2pErrorCode.directUnavailable]。
String checkSdp(String sdp) {
  if (sdp.length > maxSdpBytes) throw const P2pException(P2pErrorCode.tooLarge, 'sdp');
  final fingerprints = <String>{};
  var media = 0;
  for (final raw in sdp.split(RegExp(r'[\r\n]+'))) {
    final line = raw.trim();
    final lower = line.toLowerCase();
    if (lower.startsWith('m=')) {
      media++;
      if (!lower.startsWith('m=application ')) throw _rejected;
    } else if (lower.startsWith('a=fingerprint:')) {
      final match =
          _fingerprint.firstMatch('sha-256 ${line.substring(line.indexOf(' ') + 1).toUpperCase()}');
      if (!lower.startsWith('a=fingerprint:sha-256 ') || match == null) throw _rejected;
      fingerprints.add(match.group(1)!);
    } else if (lower.contains('candidate:')) {
      final words = lower.split(RegExp(r'\s+'));
      final at = words.indexOf('typ');
      if (at < 0 ||
          at + 1 >= words.length ||
          words.lastIndexOf('typ') != at ||
          !_directTypes.contains(words[at + 1])) {
        throw _rejected;
      }
    }
    // 不管写在哪一行，只要出现中转字样就不接受。
    if (RegExp(r'\btyp\s+relay\b').hasMatch(lower)) throw _rejected;
  }
  if (media != 1 || fingerprints.length != 1) throw _rejected;
  return fingerprints.single;
}

const P2pException _rejected = P2pException(P2pErrorCode.directUnavailable, 'sdp_rejected');
