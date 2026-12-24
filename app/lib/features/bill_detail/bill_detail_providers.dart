import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/providers.dart';
import '../../data/repositories/models.dart';

/// 账单详情流：账单、附件、退款及净额都在这里汇总；任何表变化都会刷新。
final billDetailProvider =
    StreamProvider.family<BillDetail?, int>((ref, billId) {
  return ref.watch(billRepositoryProvider).watchBillDetail(billId);
});
