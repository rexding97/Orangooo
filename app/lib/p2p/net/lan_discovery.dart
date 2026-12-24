import 'dart:io';

import '../identity/invite_code.dart';

/// 同一 Wi-Fi 里发现的一个服务；[serviceId] 是对方每次启动更换的随机标识。
sealed class LanServiceEvent {
  const LanServiceEvent(this.serviceId);
  final String serviceId;
}

class LanServiceFound extends LanServiceEvent {
  const LanServiceFound(super.serviceId, {required this.hosts, required this.port});
  final List<String> hosts;
  final int port;
}

class LanServiceLost extends LanServiceEvent {
  const LanServiceLost(super.serviceId);
}

/// 系统的局域网服务发现。
abstract interface class LanDiscovery {
  Stream<LanServiceEvent> get events;
  Future<void> start({required String serviceId, required int port});
  Future<void> stop();
}

/// 本机在局域网里的 IPv4 地址，写进配对二维码用。
Future<List<String>> localLanHosts() async {
  final interfaces = await NetworkInterface.list(type: InternetAddressType.IPv4);
  return [
    for (final i in interfaces)
      // 移动网络和 VPN 的内网地址别的手机连不上。
      if (!RegExp(r'^(rmnet|ccmni|tun|ppp|utun|dummy)').hasMatch(i.name))
        for (final a in i.addresses)
          if (isPrivateIpv4(a.address)) a.address,
  ].take(4).toList();
}
