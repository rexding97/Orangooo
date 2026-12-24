import '../p2p_contracts.dart';

/// 一条可用的找人途径。
class ConnectRoute {
  const ConnectRoute(this.channel, {required this.isLan, required this.timeout});
  final SignalChannel channel;
  final bool isLan;
  final Duration timeout;
}

/// 依次尝试各条途径：先局域网，再发现服务；每次结果记下来给连接诊断用。
class PeerConnector {
  PeerConnector({
    required this._transport,
    required this._routes,
    this._onAttempt,
    this._now = DateTime.now,
  });

  final PeerTransport _transport;

  /// 每次连接时取，发现服务可能刚连上或刚断开。
  final List<ConnectRoute> Function() _routes;
  final void Function(ConnectAttempt attempt)? _onAttempt;
  final DateTime Function() _now;

  Future<PeerLink> connect(PeerDevice peer) async {
    var failure = const P2pException(P2pErrorCode.signalUnavailable, 'no_route');
    var ranked = -1;
    for (final route in _routes()) {
      final at = _now();
      final elapsed = Stopwatch()..start();
      void report({PathKind? path, P2pErrorCode? error}) => _onAttempt?.call(ConnectAttempt(
            at: at,
            peerName: peer.name,
            viaLan: route.isLan,
            elapsed: elapsed.elapsed,
            path: path,
            error: error,
          ));
      try {
        final link = await _transport.connect(peer, via: route.channel, timeout: route.timeout);
        report(path: link.path);
        return link;
      } on P2pException catch (e) {
        // 局域网里没有它是常态，不算一次失败的尝试。
        if (!(route.isLan && e.code == P2pErrorCode.peerOffline)) report(error: e.code);
        final rank = _rank(e.code, route.isLan);
        if (rank > ranked) {
          ranked = rank;
          failure = e;
        }
      }
    }
    throw failure;
  }

  /// 都失败时报最能说明问题的那个。
  static int _rank(P2pErrorCode code, bool isLan) => switch (code) {
        P2pErrorCode.peerOffline => isLan ? 0 : 2,
        P2pErrorCode.signalUnavailable => 1,
        P2pErrorCode.directUnavailable => 3,
        _ => 4,
      };
}
