import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/theme/theme_controller.dart';
import '../../core/widgets/candy_widgets.dart';
import '../../data/demo_cleanup.dart';
import '../../data/demo_seed.dart';
import '../../data/providers.dart';
import 'ledger_widgets.dart';

/// 数一数、问过用户，再清空这本账里的演示数据。
Future<void> clearDemoData(BuildContext context, WidgetRef ref) async {
  final cleanup = DemoDataCleanup(
    db: ref.read(appDatabaseProvider),
    mediaStore: ref.read(mediaStoreProvider),
    prefs: ref.read(sharedPreferencesProvider),
  );
  try {
    final stats = await cleanup.inspect();
    if (!context.mounted) return;
    if (stats.isEmpty) return showAppSnack(context, '没有需要清理的演示数据');
    final ok = await confirmAction(
      context,
      title: '清空演示数据？',
      message:
          '将删除 ${stats.billCount} 笔演示账单、${stats.refundCount} 条退款记录和 '
          '${stats.attachmentCount} 张图片附件（共 ${stats.uniqueImageCount} 张不同图片），'
          '并清理它们独占的图片文件。\n\n'
          '你自己记的账不会受影响；与其他账单共用的图片会保留。',
      confirmLabel: '清空',
    );
    if (!ok) return;
    final result = await cleanup.clear();
    if (!context.mounted) return;
    showAppSnack(
      context,
      '已清空 ${result.deletedBillCount} 笔演示账单，删除 ${result.deletedImageCount} 张独占图片',
    );
  } catch (_) {
    if (context.mounted) showAppSnack(context, '没能清空演示数据，请重试');
  }
}

/// 只在开发版里有。
Future<void> seedDemo(BuildContext context, WidgetRef ref) async {
  try {
    final result = await seedDemoData(
      ref.read(appDatabaseProvider),
      mediaStore: ref.read(mediaStoreProvider),
      extraBills: 100,
      attachmentsPerExtraBill: 5,
    );
    if (context.mounted) showAppSnack(context, '已写入 ${result.billCount} 条演示账单');
  } catch (e) {
    if (context.mounted) showAppSnack(context, '写入演示数据失败：$e');
  }
}
