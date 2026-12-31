import 'ai_import_models.dart';
import 'brain/ai_brain.dart';
import 'brain/ai_model.dart';

/// 助手第一步返回的查询条件（时间段 + 筛选），由手机在本地执行。
class AssistantRange {
  const AssistantRange({
    required this.label,
    required this.start,
    required this.end,
  });

  final String label;

  /// 当天 0 点。
  final DateTime start;

  /// 含当天（结束日的 0 点）。
  final DateTime end;

  /// 不限时间。
  factory AssistantRange.all() => AssistantRange(
    label: '全部时间',
    start: DateTime(2000),
    // 终点要覆盖之后的账单；用能写成 4 位年份 JSON 的最大日期。
    end: DateTime(9999, 12, 31),
  );

  bool get isAll => start.year <= 2000 && end.year >= 2100;

  Map<String, dynamic> toJson() => {
    'label': label,
    'start': _dayText(start),
    'end': _dayText(end),
  };

  static String _dayText(DateTime d) =>
      '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

  /// 严格的 `YYYY-MM-DD` 日期；不存在的日期（如 2026-02-29）返回 null，不自动往后滚。
  static DateTime? parseDay(Object? raw) {
    final m = RegExp(r'^(\d{4})-(\d{2})-(\d{2})$')
        .firstMatch((raw ?? '').toString().trim());
    if (m == null) return null;
    final year = int.parse(m.group(1)!);
    final month = int.parse(m.group(2)!);
    final day = int.parse(m.group(3)!);
    final d = DateTime(year, month, day);
    if (d.year != year || d.month != month || d.day != day) return null;
    return d;
  }

  static AssistantRange? fromJson(Map<String, dynamic> json) {
    final start = parseDay(json['start']);
    final end = parseDay(json['end']);
    if (start == null || end == null || start.isAfter(end)) return null;
    return AssistantRange(
      label: (json['label'] ?? '').toString(),
      start: start,
      end: end,
    );
  }
}

/// 除名称以外的筛选条件：没填的内容、退款和报销状态。
const Map<String, String> assistantFlagLabels = {
  'no_category': '没有分类',
  'no_tag': '没有标签',
  'no_account': '没有账户',
  'refunded': '有退款',
  'discounted': '有优惠',
  'reimburse_pending': '待报销',
  'reimbursed': '已报销',
  'excluded': '不计入收支',
};

class AssistantQuery {
  const AssistantQuery({
    required this.ranges,
    this.type = 'expense',
    this.categories = const [],
    this.tags = const [],
    this.members = const [],
    this.accounts = const [],
    this.keywords = const [],
    this.excludeKeywords = const [],
    this.flags = const [],
    this.minCents,
    this.maxCents,
  });

  final List<AssistantRange> ranges;

  /// expense / income / all
  final String type;
  final List<String> categories;
  final List<String> tags;
  final List<String> members;
  final List<String> accounts;

  /// 命中任意一个就算。
  final List<String> keywords;
  final List<String> excludeKeywords;

  /// 见 [assistantFlagLabels]，要同时满足。
  final List<String> flags;
  final int? minCents;
  final int? maxCents;

  AssistantQuery copyWith({
    List<AssistantRange>? ranges,
    String? type,
    List<String>? categories,
    List<String>? tags,
    List<String>? members,
    List<String>? accounts,
    List<String>? keywords,
    List<String>? excludeKeywords,
    List<String>? flags,
    bool clearAmount = false,
  }) => AssistantQuery(
    ranges: ranges ?? this.ranges,
    type: type ?? this.type,
    categories: categories ?? this.categories,
    tags: tags ?? this.tags,
    members: members ?? this.members,
    accounts: accounts ?? this.accounts,
    keywords: keywords ?? this.keywords,
    excludeKeywords: excludeKeywords ?? this.excludeKeywords,
    flags: flags ?? this.flags,
    minCents: clearAmount ? null : minCents,
    maxCents: clearAmount ? null : maxCents,
  );

  Map<String, dynamic> toJson() => {
    'ranges': [for (final r in ranges) r.toJson()],
    'type': type,
    if (categories.isNotEmpty) 'categories': categories,
    if (tags.isNotEmpty) 'tags': tags,
    if (members.isNotEmpty) 'members': members,
    if (accounts.isNotEmpty) 'accounts': accounts,
    if (keywords.isNotEmpty) 'keywords': keywords,
    if (excludeKeywords.isNotEmpty) 'exclude_keywords': excludeKeywords,
    if (flags.isNotEmpty) 'flags': flags,
    if (minCents != null) 'min_amount_cents': minCents,
    if (maxCents != null) 'max_amount_cents': maxCents,
  };

  static List<String> _strings(Object? raw) => [
    for (final v in (raw is List ? raw : [?raw]))
      if (v.toString().trim().isNotEmpty) v.toString().trim(),
  ];

  static int? _cents(Object? raw) {
    final v = raw is num ? raw.toInt() : int.tryParse('$raw');
    return v == null || v <= 0 ? null : v;
  }

  factory AssistantQuery.fromJson(Map<String, dynamic> json) {
    final ranges = <AssistantRange>[];
    for (final r in (json['ranges'] is List ? json['ranges'] as List : [])) {
      if (r is Map) {
        final parsed = AssistantRange.fromJson(Map<String, dynamic>.from(r));
        if (parsed != null) ranges.add(parsed);
      }
    }
    final type = (json['type'] ?? 'expense').toString();
    return AssistantQuery(
      ranges: ranges,
      type: const ['expense', 'income', 'all'].contains(type)
          ? type
          : 'expense',
      categories: _strings(json['categories'] ?? json['category']),
      tags: _strings(json['tags'] ?? json['tag']),
      members: _strings(json['members'] ?? json['member']),
      accounts: _strings(json['accounts'] ?? json['account']),
      keywords: {
        ..._strings(json['keywords']),
        ..._strings(json['keyword']),
      }.toList(),
      excludeKeywords: _strings(json['exclude_keywords']),
      flags: [
        for (final f in _strings(json['flags']))
          if (assistantFlagLabels.containsKey(f)) f,
      ],
      minCents: _cents(json['min_amount_cents']),
      maxCents: _cents(json['max_amount_cents']),
    );
  }
}

class AssistantReply {
  const AssistantReply({
    required this.intent,
    required this.reply,
    this.drafts = const [],
    this.query,
  });

  /// record / query / chat / answer
  final String intent;
  final String reply;
  final List<AiRecognizeDraft> drafts;
  final AssistantQuery? query;

  factory AssistantReply.fromJson(Map<String, dynamic> json) {
    final q = json['query'];
    return AssistantReply(
      intent: (json['intent'] ?? 'chat').toString(),
      reply: (json['reply'] ?? '').toString(),
      drafts: [
        for (final d in (json['drafts'] is List ? json['drafts'] as List : []))
          if (d is Map) AiRecognizeDraft.fromJson(Map<String, dynamic>.from(d)),
      ],
      query: q is Map
          ? AssistantQuery.fromJson(Map<String, dynamic>.from(q))
          : null,
    );
  }
}


/// Agent 提出的一个动作（服务端/模型返回，执行前必须经本地 Action Registry 校验）。
class AgentAction {
  const AgentAction({
    required this.id,
    required this.name,
    required this.risk,
    required this.arguments,
    this.summary = '',
  });

  final String id;
  final String name;
  final String risk;
  final Map<String, dynamic> arguments;
  final String summary;

  factory AgentAction.fromJson(Map<String, dynamic> json) {
    final name = (json['name'] ?? '').toString().trim();
    final argsRaw = json['arguments'];
    return AgentAction(
      id: (json['id'] ?? '').toString().trim(),
      name: name,
      risk: agentActionRisk(name),
      arguments: argsRaw is Map
          ? Map<String, dynamic>.from(argsRaw)
          : <String, dynamic>{},
      summary: (json['summary'] ?? '').toString().trim(),
    );
  }
}

/// 助手能做的动作。L0 是只读；其他的要不要先确认，由手机在 `prepare` 时按内容定。
const _agentRiskByName = <String, String>{
  'bill.find': 'L0',
  'bill.query': 'L0',
  'bill.get': 'L0',
  'bill.update': 'L1',
  'bill.batch_update': 'L3',
  'bill.delete': 'L2',
  'refund.create': 'L2',
  'refund.update': 'L2',
  'refund.delete': 'L2',
  'bill.images': 'L2',
  'reimburse.update': 'L1',
  'budget.set': 'L2',
  'settings.default_account': 'L2',
  'bill.create': 'L1',
  // 只改导入草稿，不碰账本。
  'import.run': 'L0',
  'import.preview': 'L2',
  'memory.add': 'L1',
  'memory.remove': 'L1',
  'prompt.set': 'L1',
  'config.get': 'L0',
  'config.update': 'L2',
  'app.get': 'L0',
  'settings.update': 'L1',
  'app.run': 'L1',
  'page.open': 'L1',
};

String agentActionRisk(String name) => _agentRiskByName[name] ?? 'unknown';
bool isAllowedAgentAction(String name) => _agentRiskByName.containsKey(name);

class AgentTurn {
  const AgentTurn({
    required this.reply,
    this.actions = const [],
    this.finalTurn = false,
    this.model = '',
    this.suggestions = const [],
    this.more = false,
  });

  final String reply;
  final List<AgentAction> actions;
  final bool finalTurn;

  /// 这一步的写动作确认之后，后面还有事要做。
  final bool more;
  final String model;

  /// 接下来可以问的话，点一下就发送。
  final List<String> suggestions;

  factory AgentTurn.fromJson(Map<String, dynamic> json) => AgentTurn(
        reply: (json['reply'] ?? '').toString(),
        actions: [
          for (final a in (json['actions'] is List ? json['actions'] as List : const []))
            if (a is Map) AgentAction.fromJson(Map<String, dynamic>.from(a)),
        ],
        finalTurn: json['final'] == true,
        model: (json['model'] ?? '').toString(),
        suggestions: AssistantQuery._strings(json['suggestions'] ?? const []).take(3).toList(),
        more: json['more'] == true,
      );
}

/// `POST /v1/ai/chat` 契约；测试注入假实现。
abstract class AssistantApi {
  Future<AssistantReply> chat(Map<String, dynamic> body);

  void close();
}

/// 账本 Agent 的一步。只实现了旧 chat 的假实现回退旧流程。
abstract class AgentAssistantApi {
  Future<AgentTurn> agent(Map<String, dynamic> body);
}

abstract class AssistantApiFactory {
  AssistantApi create({required String baseUrl, required String token});
}

class HttpAssistantApiFactory implements AssistantApiFactory {
  const HttpAssistantApiFactory();

  @override
  AssistantApi create({required String baseUrl, required String token}) =>
      HttpAssistantApi(baseUrl: baseUrl, token: token);
}

/// 用任意模型（家里的服务器或自己的渠道）跑助手。
class ModelAssistantApi implements AssistantApi, AgentAssistantApi {
  ModelAssistantApi(this._model);

  final AiModel _model;

  @override
  void close() => _model.close();

  @override
  Future<AssistantReply> chat(Map<String, dynamic> body) =>
      throw UnsupportedError('已改用 agent');

  @override
  Future<AgentTurn> agent(Map<String, dynamic> body) => assistantTurn(
    _model,
    context: body['context'] as Map<String, dynamic>,
    messages: body['messages'] as List<Map<String, String>>,
    observations: body['observations'] as List<Map<String, dynamic>>,
    withFile: body['with_file'] == true,
  );
}

class HttpAssistantApi extends ModelAssistantApi {
  HttpAssistantApi({required String baseUrl, required String token})
    : super(ServerAiModel(baseUrl: baseUrl, token: token));
}
