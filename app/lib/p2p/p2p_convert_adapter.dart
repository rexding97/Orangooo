import '../data/ledgers/ledger_contracts.dart';
import '../sync/convert/p2p_convert_port.dart';
import 'p2p_backend.dart';
import 'session/p2p_session.dart' show MovedNotice;

/// 转化时要直连配合的几件事，交给那本账正在运行的后端。
class P2pConvertAdapter implements P2pConvertPort {
  P2pConvertAdapter(this.manager);

  final LedgerManager manager;

  Future<P2pBackend> _backend(String localId) async =>
      (await manager.open(localId)).backend as P2pBackend;

  @override
  Future<List<String>> syncAll(String localId) async => (await _backend(localId)).syncAll();

  @override
  Future<void> notifyMoved(
    String localId, {
    required String serverUrl,
    required String ledgerUuid,
    required String inviteCode,
  }) async => (await _backend(localId)).notifyMoved(
    MovedNotice(serverUrl: serverUrl, ledgerUuid: ledgerUuid, inviteCode: inviteCode),
  );

  @override
  Future<void> leave(String localId) async => (await _backend(localId)).leave();
}
