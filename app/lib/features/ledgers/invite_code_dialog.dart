import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/theme/app_colors.dart';
import '../../core/theme/app_tints.dart';
import '../../core/widgets/candy_widgets.dart';
import '../../sync/sync_providers.dart';
import 'ledger_widgets.dart';

/// 给界面正在显示的这本服务器账本生成邀请码。
Future<void> showInviteCode(BuildContext context, WidgetRef ref) async {
  final service = ref.read(syncServiceProvider);
  final String code;
  try {
    final result = await service.shareCurrentLedger();
    // 旧服务端分享的是账号的当前账本，可能不是这一本；对不上就不给邀请码。
    if (result.ledgerUuid.isNotEmpty && result.ledgerUuid != service.ledgerUuid) {
      if (context.mounted) showAppSnack(context, '服务器版本较旧，生成的是另一本账的邀请码，已拦下。请先升级服务器。');
      return;
    }
    code = result.code;
  } catch (e) {
    if (context.mounted) showAppSnack(context, friendlyError(e, '没能生成邀请码，请检查网络后重试。'));
    return;
  }
  if (!context.mounted) return;
  await showDialog<void>(
    context: context,
    builder: (ctx) {
      final c = ctx.colors;
      return AlertDialog(
        backgroundColor: c.surface,
        scrollable: true,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: Text('邀请家人', style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: c.text)),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const BodyText('把邀请码发给对方。对方登录自己的账号后，在「我的 › 我的账本 › 输入邀请码加入」里填上，就能一起记账。'),
            const SizedBox(height: 12),
            Container(
              key: const ValueKey('share-code-box'),
              padding: const EdgeInsets.symmetric(vertical: 14, horizontal: 12),
              decoration: BoxDecoration(
                color: c.pTint,
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: c.pLine),
              ),
              child: SelectableText(
                code,
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 24, fontWeight: FontWeight.w900, letterSpacing: 3, color: c.pInk),
              ),
            ),
            const SizedBox(height: 10),
            PageButton(
              key: const ValueKey('share-code-copy'),
              label: '复制邀请码',
              icon: Icons.copy_rounded,
              primary: true,
              onTap: () async {
                await Clipboard.setData(ClipboardData(text: code));
                if (ctx.mounted) showAppSnack(ctx, '已复制邀请码');
              },
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: Text('关闭', style: TextStyle(color: c.pInk, fontWeight: FontWeight.w800)),
          ),
        ],
      );
    },
  );
}
