import '../data/database/tables.dart';
import 'agent_actions.dart';
import 'ai_import_job.dart';
import 'assistant_api.dart';
import 'assistant_bill_set.dart';

enum AssistantMsgStatus { pending, done, error }

/// 草稿上「以后定期记」的安排，从草稿那天算第一期。
class DraftRecurring {
  const DraftRecurring({required this.frequency, this.everyN = 1, this.endDate});

  final RecurringFrequency frequency;
  final int everyN;
  final DateTime? endDate;

  String get label {
    final unit = switch (frequency) {
      RecurringFrequency.daily => '天',
      RecurringFrequency.weekly => '周',
      RecurringFrequency.monthly => '个月',
      RecurringFrequency.yearly => '年',
    };
    final every = everyN == 1 ? '每${unit == '个月' ? '月' : unit}' : '每 $everyN $unit';
    final end = endDate;
    return end == null ? '$every自动记' : '$every自动记，到 ${end.year}-${end.month}-${end.day}';
  }

  Map<String, dynamic> toJson() => {
    'frequency': frequency.name,
    'every_n': everyN,
    'end_date': endDate?.toIso8601String(),
  };

  /// 写得不对就当没有周期，草稿照常给用户看。
  static DraftRecurring? parse(Object? raw) {
    if (raw is! Map) return null;
    final frequency = RecurringFrequency.values.where((f) => f.name == raw['frequency']).firstOrNull;
    if (frequency == null) return null;
    final n = raw['every_n'];
    return DraftRecurring(
      frequency: frequency,
      everyN: n is num && n >= 1 ? n.toInt() : 1,
      endDate: DateTime.tryParse('${raw['end_date'] ?? ''}'),
    );
  }
}

/// 助手生成的一条记账草稿及其保存状态。
class AssistantDraft {
  AssistantDraft(this.draft, {this.reimburse = ReimburseStatus.none, this.recurring});

  final AiDraftState draft;
  final ReimburseStatus reimburse;
  final DraftRecurring? recurring;
  int? savedBillId;
  bool discarded = false;
  bool saving = false;

  Map<String, dynamic> toJson() => {
    // 记账靠它认出记过没有，重启后要还是同一个。
    'id': draft.id,
    'type': draft.type,
    'amount': draft.amountCents,
    if (draft.discountCents > 0) ...{
      'original_amount': draft.originalAmountCents,
      'discount': draft.discountCents,
    },
    if (draft.refundedCents > 0) ...{
      'refunded': draft.refundedCents,
      'refunded_at': draft.refundedAt?.millisecondsSinceEpoch,
    },
    if (reimburse != ReimburseStatus.none) 'reimburse': reimburse.name,
    if (recurring != null) 'recurring': recurring!.toJson(),
    'at': draft.occurredAt?.millisecondsSinceEpoch,
    'merchant': draft.merchant,
    'note': draft.note,
    'title': draft.title,
    'category_id': draft.categoryId,
    'category': draft.categoryPath,
    'tag_ids': draft.tagIds,
    'tags': draft.tagNames,
    'account_id': draft.accountId,
    'account': draft.accountName,
    'member_id': draft.memberId,
    'member': draft.memberName,
    'original': draft.original,
    'saved': savedBillId,
    'discarded': discarded,
  };

  /// 旧对话里没存编号的用 [fallbackId]。
  factory AssistantDraft.fromJson(Map<String, dynamic> j, {required String fallbackId}) =>
      AssistantDraft(
          AiDraftState(
            type: j['type'] as String,
            amountCents: j['amount'] as int,
            originalAmountCents: j['original_amount'] as int? ?? 0,
            discountCents: j['discount'] as int? ?? 0,
            refundedCents: j['refunded'] as int? ?? 0,
            refundedAt: _time(j['refunded_at']),
            occurredAt: _time(j['at']),
            merchant: j['merchant'] as String,
            note: j['note'] as String,
            title: j['title'] as String,
            categoryId: j['category_id'] as int?,
            categoryPath: j['category'] as String?,
            tagIds: (j['tag_ids'] as List).cast<int>(),
            tagNames: (j['tags'] as List).cast<String>(),
            accountId: j['account_id'] as int?,
            accountName: j['account'] as String?,
            memberId: j['member_id'] as int?,
            memberName: j['member'] as String?,
            original: Map<String, String>.from(j['original'] as Map),
          )..id = j['id'] as String? ?? fallbackId,
          reimburse: ReimburseStatus.values.byName(j['reimburse'] as String? ?? 'none'),
          recurring: DraftRecurring.parse(j['recurring']),
        )
        ..savedBillId = j['saved'] as int?
        ..discarded = j['discarded'] as bool;
}

DateTime? _time(Object? ms) =>
    ms is int ? DateTime.fromMillisecondsSinceEpoch(ms) : null;

enum AgentCardStatus { pending, executing, done, failed, undone, cancelled }

/// 一条待确认/已执行的 Agent 动作卡。
class AssistantAction {
  AssistantAction(this.preview) : candidates = preview.billIds;

  AgentPreparedAction preview;
  AgentAction get action => preview.action;

  /// 批量动作最初找到的全部账单；用户可以从里面去掉几笔，也能再加回来。
  List<int> candidates;
  AgentCardStatus status = AgentCardStatus.pending;
  int? logId;
  String error = '';
  String resultText = '';
  Map<String, dynamic>? undo;

  bool get canUndo =>
      status == AgentCardStatus.done &&
      preview.canUndo &&
      undo != null &&
      logId != null;

  /// 告诉模型这张卡后来怎么样了。
  String get outcome => switch (status) {
    AgentCardStatus.done => '已完成',
    AgentCardStatus.undone => '已撤销',
    AgentCardStatus.cancelled => '用户取消了',
    AgentCardStatus.failed => '失败：$error',
    _ => '等用户确认',
  };

  Map<String, dynamic> toJson() => {
    'id': action.id,
    'name': action.name,
    'args': action.arguments,
    'preview': preview.toPreviewJson(),
    'candidates': candidates,
    'status': status.name,
    'log': logId,
    'error': error,
    'result': resultText,
  };

  /// 撤销快照留在操作日志里，恢复时由控制器补上。
  factory AssistantAction.fromJson(Map<String, dynamic> j) {
    final p = Map<String, dynamic>.from(j['preview'] as Map);
    final name = j['name'] as String;
    return AssistantAction(
        AgentPreparedAction(
          action: AgentAction(
            id: j['id'] as String,
            name: name,
            risk: agentActionRisk(name),
            arguments: Map<String, dynamic>.from(j['args'] as Map),
          ),
          summary: p['summary'] as String,
          preview: p['preview'] as String,
          diff: [
            for (final d in p['diff'] as List)
              AgentDiffLine(
                (d as Map)['label'] as String,
                d['before'] as String,
                d['after'] as String,
              ),
          ],
          normalized: const {},
          warning: p['warning'] as String,
          canUndo: p['can_undo'] as bool,
          location: p['location'] as String? ?? '',
        ),
      )
      ..candidates = (j['candidates'] as List).cast<int>()
      ..status = AgentCardStatus.values.byName(j['status'] as String)
      ..logId = j['log'] as int?
      ..error = j['error'] as String
      ..resultText = j['result'] as String;
  }
}

class AssistantMessage {
  AssistantMessage({
    required this.id,
    required this.fromUser,
    required this.text,
    this.status = AssistantMsgStatus.done,
    DateTime? createdAt,
  }) : createdAt = createdAt ?? DateTime.now();

  final int id;
  final bool fromUser;
  final DateTime createdAt;

  /// 显示给用户看的文字，不含链接标记。
  String text;

  /// 模型原话（带 `[[文字|s1]]`），发给模型的对话记录用它。
  String rawText = '';
  AssistantMsgStatus status;

  /// 等待中的提示（「正在思考…」「正在查账…」）。
  String pendingHint = '';

  /// 出错时要重发的那句用户原话。
  String retryText = '';

  /// 出错时的错误码（如 `not_logged_in`），界面据此给出「去登录」之类的入口。
  String errorCode = '';

  List<AssistantDraft> drafts = const [];
  List<AssistantAction> actions = const [];

  /// 回答这句话时查到的账单组。
  List<AssistantBillSet> sets = const [];
  List<AssistantLink> links = const [];

  /// 显示成卡片的组。
  List<String> cardSetIds = const [];
  List<String> suggestions = const [];

  /// 用户这句话带的账单文件：编号（`f1`）和文件名。文件只在本次打开 App 时有效。
  String fileId = '';
  String fileName = '';

  /// 操作日志里的编号：清空对话后 [id] 会从头再来，带上时间才不会认错。
  /// 助手的回复：这些操作确认完以后还有下一步，手机会自动让助手接着做。
  /// 用户的消息：这句是手机替用户发的「继续」。
  bool more = false;

  String get logKey => 'msg_${createdAt.millisecondsSinceEpoch}_$id';

  Map<String, dynamic> toJson() => {
    'user': fromUser,
    'at': createdAt.millisecondsSinceEpoch,
    'text': text,
    if (rawText.isNotEmpty && rawText != text) 'raw': rawText,
    'status': status.name,
    if (retryText.isNotEmpty) 'retry': retryText,
    if (errorCode.isNotEmpty) 'code': errorCode,
    if (drafts.isNotEmpty) 'drafts': [for (final d in drafts) d.toJson()],
    if (actions.isNotEmpty) 'actions': [for (final a in actions) a.toJson()],
    if (sets.isNotEmpty) 'sets': [for (final s in sets) s.toJson()],
    if (links.isNotEmpty) 'links': [for (final l in links) l.toJson()],
    if (cardSetIds.isNotEmpty) 'cards': cardSetIds,
    if (suggestions.isNotEmpty) 'suggestions': suggestions,
    if (fileName.isNotEmpty) ...{'file': fileId, 'file_name': fileName},
    if (more) 'more': true,
  };

  factory AssistantMessage.fromJson(int id, Map<String, dynamic> j) {
    List<T> list<T>(String key, T Function(Map<String, dynamic>) of) => [
      for (final v in (j[key] as List? ?? const [])) of(Map<String, dynamic>.from(v as Map)),
    ];
    final text = j['text'] as String;
    final message = AssistantMessage(
        id: id,
        fromUser: j['user'] as bool,
        text: text,
        status: AssistantMsgStatus.values.byName(j['status'] as String),
        createdAt: _time(j['at']),
      );
    var draft = 0;
    return message
      ..rawText = j['raw'] as String? ?? text
      ..retryText = j['retry'] as String? ?? ''
      ..errorCode = j['code'] as String? ?? ''
      // 消息的编号和时间都存着，加上第几条，每次读回来都一样。
      ..drafts = list('drafts', (d) => AssistantDraft.fromJson(d, fallbackId: '${message.logKey}_${draft++}'))
      ..actions = list('actions', AssistantAction.fromJson)
      ..sets = list('sets', AssistantBillSet.fromJson)
      ..links = list('links', AssistantLink.fromJson)
      ..cardSetIds = (j['cards'] as List? ?? const []).cast<String>()
      ..suggestions = (j['suggestions'] as List? ?? const []).cast<String>()
      ..fileId = j['file'] as String? ?? ''
      ..fileName = j['file_name'] as String? ?? ''
      ..more = j['more'] == true;
  }
}
