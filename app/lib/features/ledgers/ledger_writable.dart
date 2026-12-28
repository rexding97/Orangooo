import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/ledgers/ledger_contracts.dart';
import '../../data/ledgers/ledger_providers.dart';

/// 当前账本为什么不能记账；能记账时为 null。
/// 数据层会拦住写入，这里只负责提前告诉用户。
final ledgerReadOnlyReasonProvider = Provider<String?>((ref) {
  final LedgerManager manager;
  try {
    manager = ref.watch(ledgerManagerProvider);
  } catch (_) {
    // 没有接入多账本（比如单独打开某个页面的测试），按可写处理。
    return null;
  }
  void refresh() => ref.invalidateSelf();
  manager.addListener(refresh);
  ref.onDispose(() => manager.removeListener(refresh));
  final activeId = manager.active.localId;
  final ledger = manager.ledgers.where((l) => l.localId == activeId).firstOrNull;
  return switch (ledger?.state) {
    null || LedgerState.ready => null,
    LedgerState.joining => '这本账还没传完，暂时不能记账。',
    LedgerState.converting => '这本账的转化还没完成，暂时不能记账。到这本账的设置里处理。',
    LedgerState.handoff => '这本账正在等待恢复同步，暂时只读。请到这本账的设置里处理。',
    LedgerState.archived => '这本账只能查看，不能记账。要记账请到「我的账本」切换。',
  };
});
