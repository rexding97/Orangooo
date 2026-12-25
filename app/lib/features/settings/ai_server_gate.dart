import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../ai/ai_import_models.dart';
import '../../ai/ai_server.dart';
import '../../core/router/app_router.dart';
import '../ledgers/ledger_widgets.dart';

/// 问用户同不同意把不在服务器上的账本内容发给服务器识别；同意后不再问。
Future<bool> askAiServerConsent(BuildContext context, WidgetRef ref) async {
  final server = ref.read(aiServerProvider);
  if (!server.needsConsent) return true;
  final ok = await confirmAction(
    context,
    title: server.consentTitle,
    message: server.consentText,
    confirmLabel: '同意并继续',
    danger: false,
  );
  if (ok) await server.allow();
  return ok;
}

/// 免费试用用不了时的两条出路，识别页和助手共用。
bool isTrialEnded(String? code) =>
    const {'trial_used_up', 'trial_busy', 'trial_unknown_app'}.contains(code);

/// 用服务器 AI 之前调用：没登录、又没有免费试用就带去登录，需要同意就先问。用不了返回 null。
Future<({String baseUrl, String token})?> openAiServer(BuildContext context, WidgetRef ref) async {
  final server = ref.read(aiServerProvider);
  await server.ledger.init();
  if (!context.mounted) return null;
  if (!server.signedIn && !server.onTrial) {
    final go = await confirmAction(
      context,
      title: '先登录账号',
      message: '服务器的 AI 要登录账号才能用，登录不会改动这本账。不想登录，可以到「我的 › AI 渠道」改用自己的 AI。',
      confirmLabel: '去登录',
      danger: false,
    );
    if (!go || !context.mounted) return null;
    await context.push(AppRoutes.account);
    if (!context.mounted || !server.signedIn) return null;
  }
  if (!await askAiServerConsent(context, ref)) return null;
  try {
    return await server.open();
  } on AiImportException {
    return null;
  }
}
