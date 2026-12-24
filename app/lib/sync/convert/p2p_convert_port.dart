/// 转化时要设备直连那一侧配合的几件事，由直连模块实现；转化不直接依赖它。
///
/// 除 [syncAll] 外都在切换**已经成功**之后调用：此时账本库的同步方式已经变了，
/// 旧的直连后端还没停，名单仍在它的内存里。抛异常不会让转化失败。
abstract interface class P2pConvertPort {
  /// 和名单里每台其他设备各同步一次，全部收完并处理好冲突才返回。
  /// 返回没能同步完的设备名；都同步好了返回空列表。
  Future<List<String>> syncAll(String localId);

  /// 告诉其他设备这本账已经转到服务器。
  Future<void> notifyMoved(
    String localId, {
    required String serverUrl,
    required String ledgerUuid,
    required String inviteCode,
  });

  /// 把本机移出名单，并尽量告诉其他设备。
  Future<void> leave(String localId);
}
