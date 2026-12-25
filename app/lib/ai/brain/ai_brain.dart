import '../ai_import_models.dart';
import '../assistant_api.dart';
import 'ai_model.dart';
import 'model_output.dart';
import 'privacy_mask.dart';
import 'system_prompts.dart';
import 'user_prompts.dart';

/// 所有 AI 能力的入口。用家里的服务器还是自己的渠道，只是换一个 [AiModel]。

/// App 会发出去的全部系统提示词。免费试用时服务器只认这些，改了要更新 `server/trial_prompts.txt`。
final Set<String> shippedSystemPrompts = {
  for (final base in const [
    recognizeSystemPrompt,
    ruleProposeSystemPrompt,
    reflectSystemPrompt,
    assistantSystemPrompt,
    '$assistantSystemPrompt$importSystemPrompt',
  ]) ...[base, '$base$privacyPromptNote'],
};

/// 所有发给 AI 的内容都从这里出去：遮住身份信息，回答一到手就换回原文，后面的代码只见到真名。
Future<({Map<String, dynamic> out, String sent})> _ask(
  AiModel model,
  Map<String, dynamic> context,
  String system,
  String Function(PrivacyMask mask) buildPrompt,
) async {
  final mask = PrivacyMask.of(context);
  final user = buildPrompt(mask);
  final sentSystem = mask.used ? '$system$privacyPromptNote' : system;
  assert(shippedSystemPrompts.contains(sentSystem), '新的系统提示词要加进 shippedSystemPrompts');
  final raw = await model.complete(sentSystem, user);
  return (out: mask.restore(decodeModelJson(raw)) as Map<String, dynamic>, sent: user);
}

/// 识别截图文字。模型答不好时把文字带在错误里，用户可以查看原文。
Future<AiRecognizeResponse> recognizeTexts(
  AiModel model, {
  required Map<String, dynamic> context,
  required List<String> texts,
}) async {
  if (texts.isEmpty) throw const AiImportException('没有可识别的文字', code: 'no_text');
  try {
    final (:out, :sent) = await _ask(
      model,
      context,
      recognizeSystemPrompt,
      (mask) => buildRecognizePrompt(context, texts, privacy: mask));
    return AiRecognizeResponse.fromJson({
      ...validateRecognizeOutput(out, context, texts),
      'model': model.name,
      'sent': sentScreenshotTexts(sent),
    });
  } on AiImportException catch (e) {
    if (e.code != 'llm_failed') rethrow;
    throw AiImportException(
      'AI 识别失败，可以查看 OCR 原文后重试',
      code: e.code,
      statusCode: e.statusCode,
      ocrImages: [
        for (var i = 0; i < texts.length; i++)
          AiOcrImageInfo(
            index: i,
            kind: 'other',
            ocrChars: texts[i].runes.length,
            ocrText: texts[i],
          ),
      ],
    );
  }
}

/// 一句话教规则；输出还要经 `sanitizeAiRules` 清洗。
Future<Map<String, dynamic>> proposeRules(
  AiModel model, {
  required Map<String, dynamic> context,
  required String message,
}) async => (
  await _ask(
  model,
  context,
  ruleProposeSystemPrompt,
  (mask) => buildRuleProposePrompt(context, message, privacy: mask),
)).out;

/// 每日总结；输出还要经 `sanitizeAiRules` 清洗。
Future<Map<String, dynamic>> reflectOnChanges(
  AiModel model, {
  required Map<String, dynamic> context,
  required List<Map<String, dynamic>> changes,
  required List<String> forgotten,
}) async {
  final (:out, sent: _) = await _ask(
    model,
    context,
    reflectSystemPrompt,
    (mask) => buildReflectPrompt(context, changes, forgotten, privacy: mask),
  );
  // 只允许删自动总结的经验，用户自己教的规则不能动。
  final ai = context['ai'];
  final learned = {
    for (final r in (ai is Map ? ai['rules'] as List? : null) ?? const [])
      if (r is Map && r['source'] == 'learned') '${r['id']}',
  };
  final remove = out['remove'];
  out['remove'] = [
    for (final id in remove is List ? remove : const [])
      if (learned.contains('$id'.trim())) '$id'.trim(),
  ];
  return out;
}

/// 助手对话的一步：给出回答，或者下一步动作。[withFile]：对话里有账单文件。
Future<AgentTurn> assistantTurn(
  AiModel model, {
  required Map<String, dynamic> context,
  required List<Map<String, String>> messages,
  required List<Map<String, dynamic>> observations,
  bool withFile = false,
}) async {
  final system = withFile ? '$assistantSystemPrompt$importSystemPrompt' : assistantSystemPrompt;
  Future<Map<String, dynamic>> ask() async => (await _ask(
    model,
    context,
    system,
    (mask) => buildAssistantPrompt(context, messages, observations, privacy: mask))).out;
  Map<String, dynamic> out;
  try {
    out = await ask();
  } on AiImportException catch (e) {
    // 一件事要问好几次，偶尔一次没答好（格式坏了、上游抖动）再问一遍，免得前功尽弃。
    if (e.code != 'llm_failed') rethrow;
    out = await ask();
  }
  final actions = <AgentAction>[];
  final ids = <String>{};
  var writes = 0;
  final raw = out['actions'];
  for (final a in raw is List ? raw.whereType<Map>() : const <Map>[]) {
    if (actions.length >= 5) break;
    final action = AgentAction.fromJson(Map<String, dynamic>.from(a));
    if (!isAllowedAgentAction(action.name)) continue;
    if (action.risk != 'L0' && action.name != 'bill.create' && ++writes > 3) continue;
    var id = action.id;
    if (id.isEmpty || !ids.add(id)) ids.add(id = 'act_${actions.length + 1}_${ids.length}');
    actions.add(
      AgentAction(
        id: id,
        name: action.name,
        risk: action.risk,
        summary: clipRunes(action.summary, 120),
        // 账本、用户、权限由手机自己决定，不接受模型指定。
        arguments: {
          for (final e in action.arguments.entries)
            if (!const {'ledger_id', 'user_id', 'owner', 'role'}.contains(e.key.toLowerCase()) &&
                !e.key.startsWith('__'))
              e.key: e.value,
        },
      ),
    );
  }
  final turn = AgentTurn.fromJson({...out, 'actions': const <Object>[]});
  return AgentTurn(
    reply: clipRunes(turn.reply.trim(), 3000),
    actions: actions,
    finalTurn: turn.finalTurn && actions.isEmpty,
    model: model.name,
    suggestions: turn.suggestions,
    more: turn.more,
  );
}
