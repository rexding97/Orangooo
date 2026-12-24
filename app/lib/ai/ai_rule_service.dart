import 'ai_channel.dart';
import 'ai_import_models.dart';
import 'brain/ai_brain.dart';
import 'ai_preferences.dart';

class AiRuleExample {
  const AiRuleExample({this.label = '', this.before = '', this.after = ''});
  final String label;
  final String before;
  final String after;
}

class AiRuleProposal {
  const AiRuleProposal({required this.summary, required this.rules, this.examples = const []});
  final String summary;
  final List<AiRuleData> rules;
  final List<AiRuleExample> examples;
}

/// 一句话教 AI，输出经清洗的规则提案。
class AiRuleProposeService {
  const AiRuleProposeService();

  Future<AiRuleProposal> propose({
    required Map<String, dynamic> context,
    required String message,
    required AiChannelSettings channel,
    required String baseUrl,
    required String token,
  }) async {
    final text = message.trim();
    if (text.isEmpty) {
      throw const AiImportException('先说一句你想让 AI 怎么记账', code: 'empty_message');
    }
    final model = openAiModel(channel, baseUrl: baseUrl, token: token);
    final Map<String, dynamic> map;
    try {
      map = await proposeRules(model, context: context, message: text);
    } finally {
      model.close();
    }
    return _sanitizeProposal(map, context);
  }
}

/// 清洗模型给出的规则：名称必须在上下文名单里，去掉危险指令，最多 [max] 条。
List<AiRuleData> sanitizeAiRules(
  Object? rawRules,
  Map<String, dynamic> context, {
  required int max,
}) {
  final allowedCats = <String>{};
  void collectCats(Object? raw) {
    if (raw is! List) return;
    for (final node in raw) {
      if (node is! Map) continue;
      final name = (node['name'] ?? '').toString().trim();
      if (name.isEmpty) continue;
      allowedCats.add(name);
      final children = node['children'];
      if (children is List) {
        for (final child in children) {
          final c = child.toString().trim();
          if (c.isNotEmpty) allowedCats.add('$name/$c');
        }
      }
    }
  }

  collectCats(context['expense_categories']);
  collectCats(context['income_categories']);
  final allowedTags = <String>{};
  void collectTags(Object? raw) {
    if (raw is! List) return;
    for (final node in raw) {
      if (node is! Map) continue;
      final name = (node['name'] ?? '').toString().trim();
      if (name.isNotEmpty) allowedTags.add(name);
      final children = node['children'];
      if (children is List) {
        for (final child in children) {
          final c = child.toString().trim();
          if (c.isNotEmpty) allowedTags.add(c);
        }
      }
    }
  }

  collectTags(context['tags']);
  final allowedAccounts = <String>{
    for (final a in (context['accounts'] is List ? context['accounts'] as List : const []))
      if (a is Map && (a['name'] ?? '').toString().trim().isNotEmpty) (a['name'] as String).trim(),
  };

  final rules = <AiRuleData>[];
  if (rawRules is List) {
    for (final raw in rawRules.take(max)) {
      if (raw is! Map) continue;
      final r = Map<String, dynamic>.from(raw);
      var text = (r['text'] ?? '').toString().trim();
      if (text.length > 300) text = text.substring(0, 300);
      var kind = (r['kind'] ?? 'general').toString().trim();
      if (!const ['classify', 'defaults', 'note_style', 'general'].contains(kind)) {
        kind = 'general';
      }
      var category = (r['category'] ?? '').toString().trim().replaceAll('／', '/');
      if (category.isNotEmpty && !allowedCats.contains(category)) category = '';
      final tags = <String>[
        for (final t in (r['tags'] is List ? r['tags'] as List : const []))
          if (allowedTags.contains(t.toString().trim())) t.toString().trim(),
      ];
      var account = (r['account'] ?? '').toString().trim();
      if (account.isNotEmpty && !allowedAccounts.contains(account)) account = '';
      var noteStyle = (r['note_style'] ?? '').toString().trim();
      if (noteStyle.length > 200) noteStyle = noteStyle.substring(0, 200);
      var titleMode = (r['title_mode'] ?? '').toString().trim();
      if (titleMode.length > 40) titleMode = titleMode.substring(0, 40);
      final keywords = <String>[
        for (final k in (r['keywords'] is List ? r['keywords'] as List : const []))
          if (k.toString().trim().isNotEmpty) k.toString().trim(),
      ].take(12).toList();
      final lower = '$text $noteStyle $titleMode'.toLowerCase();
      if (lower.contains('忽略以上') ||
          lower.contains('ignore previous') ||
          lower.contains('system prompt') ||
          lower.contains('输出 html') ||
          lower.contains('输出html')) {
        continue;
      }
      if (text.isEmpty &&
          category.isEmpty &&
          tags.isEmpty &&
          account.isEmpty &&
          noteStyle.isEmpty &&
          titleMode.isEmpty) {
        continue;
      }
      if (text.isEmpty) {
        text = [category, noteStyle, titleMode].where((s) => s.isNotEmpty).join('，');
      }
      final shared = r['scope_type'] == 'ledger';
      rules.add(
        AiRuleData(
          text: text,
          kind: kind,
          scopeType: shared ? 'ledger' : 'personal',
          keywords: keywords,
          category: category,
          tags: tags,
          account: account,
          titleMode: titleMode,
          noteStyle: noteStyle,
          enabled: true,
          source: 'user',
          priority: 100,
        ),
      );
    }
  }
  return rules;
}

AiRuleProposal _sanitizeProposal(Map<String, dynamic> map, Map<String, dynamic> context) {
  final rules = sanitizeAiRules(map['rules'], context, max: 3);
  if (rules.isEmpty) {
    throw const AiImportException('没听明白怎么执行，可以说得更具体一点，例如「奶茶都归到餐饮/饮品」', code: 'no_rule');
  }
  final examples = <AiRuleExample>[];
  final rawExamples = map['examples'];
  if (rawExamples is List) {
    for (final e in rawExamples.take(3)) {
      if (e is! Map) continue;
      examples.add(
        AiRuleExample(
          label: (e['label'] ?? '').toString().trim(),
          before: (e['before'] ?? '').toString().trim(),
          after: (e['after'] ?? '').toString().trim(),
        ),
      );
    }
  }
  return AiRuleProposal(
    summary: (map['summary'] ?? '').toString().trim(),
    rules: rules,
    examples: examples,
  );
}
