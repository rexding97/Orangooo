import 'package:flutter_webrtc/flutter_webrtc.dart';

import '../p2p_contracts.dart';

/// 从 getStats 的结果里找出实际在用的路径。
/// 查不到、信息不全、任一端是中转，都返回 null，调用方必须断开。
PathKind? resolvePath(List<StatsReport> stats) {
  final byId = {for (final report in stats) report.id: report};
  final pairs = <StatsReport>[];
  for (final report in stats) {
    if (report.type != 'transport') continue;
    final id = report.values['selectedCandidatePairId'];
    if (id is! String || id.isEmpty) continue;
    final pair = byId[id];
    if (pair == null || pair.type != 'candidate-pair') return null;
    pairs.add(pair);
  }
  if (pairs.isEmpty) {
    // 有的版本不给 transport 汇总，退回到「已选定且成功」的地址对。
    pairs.addAll(stats.where((r) =>
        r.type == 'candidate-pair' &&
        r.values['nominated'] == true &&
        r.values['state'] == 'succeeded'));
  }
  if (pairs.isEmpty) return null;
  var worst = PathKind.host;
  for (final pair in pairs) {
    for (final (key, type) in const [
      ('localCandidateId', 'local-candidate'),
      ('remoteCandidateId', 'remote-candidate'),
    ]) {
      final candidate = byId[pair.values[key]];
      if (candidate == null || candidate.type != type) return null;
      // 本机地址如果是经中转服务器取得的，会带这个字段。
      if (candidate.values['relayProtocol'] != null) return null;
      final kind = switch (candidate.values['candidateType']) {
        'host' => PathKind.host,
        'srflx' => PathKind.srflx,
        'prflx' => PathKind.prflx,
        _ => null,
      };
      if (kind == null) return null;
      if (kind.index > worst.index) worst = kind;
    }
  }
  return worst;
}
