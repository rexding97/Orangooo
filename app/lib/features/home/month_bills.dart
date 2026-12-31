import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/providers.dart';
import '../../data/repositories/models.dart';

typedef MonthBillsArg = ({
  DateTime start,
  DateTime end,
  int? memberId,
  int? tagId,
});

final monthBillsProvider =
    StreamProvider.autoDispose.family<List<BillListItem>, MonthBillsArg>((ref, arg) {
      return ref
          .watch(billRepositoryProvider)
          .watchBillList(
            start: arg.start,
            end: arg.end,
            memberId: arg.memberId,
            tagId: arg.tagId,
          );
    });
