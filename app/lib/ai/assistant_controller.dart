import 'dart:async';
import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:flutter/foundation.dart' show ValueNotifier;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/theme/theme_controller.dart';
import '../core/utils/money.dart';
import '../data/database/app_database.dart';
import '../data/database/tables.dart';
import '../data/ledgers/ledger_providers.dart';
import '../data/providers.dart';
import '../data/recurring/recurring_schedule.dart';
import '../sync/sync_providers.dart';
import 'agent_actions.dart';
import 'agent_icon_actions.dart';
import 'ai_channel.dart';
import 'ai_context_builder.dart';
import 'ai_draft_resolver.dart';
import 'ai_duplicate_checker.dart';
import 'ai_import_job.dart';
import 'ai_import_models.dart';
import 'ai_server.dart';
import 'ai_reflection.dart';
import 'assistant_api.dart';
import 'assistant_app.dart';
import 'assistant_bill_set.dart';
import 'assistant_messages.dart';
import 'import/import_file.dart';
import 'import/import_file_picker.dart';
import 'import/import_privacy.dart';
import 'import/import_workspace.dart';
import 'assistant_query_runner.dart';
import 'brain/privacy_mask.dart';

export 'assistant_messages.dart';

final assistantApiFactoryProvider = Provider<AssistantApiFactory>(
  (ref) => const HttpAssistantApiFactory(),
);

/// AI 助手对话。请求在这里后台进行：离开页面不影响，回来能看到结果。
/// 对话存在本机数据库里，重启后还在；不同步，换账本或恢复备份时清掉。
class AssistantController extends Notifier<List<AssistantMessage>> {
  int _nextId = 1;
  int _nextSetId = 1;
  bool _disposed = false;
  int _generation = 0;
  AssistantApi? _api;

  /// 输入框里还没发出去的文字：离开页面再回来不丢。
  String inputDraft = '';

  /// 已经写进数据库的内容，用来判断哪些消息变了。
  final Map<int, String> _stored = {};
  Future<void> _ready = Future.value();
  Future<void> _saving = Future.value();

  static const _maxMessages = 200;

  @override
  List<AssistantMessage> build() {
    _disposed = false;
    _stored.clear();
    ref.onDispose(() {
      _disposed = true;
      _api?.close();
    });
    _ready = _load();
    return const [];
  }

  AppDatabase get _db => ref.read(appDatabaseProvider);

  AgentActionExecutor _executor([AssistantMessage? reply]) => AgentActionExecutor(
    _db,
    prefs: ref.read(sharedPreferencesProvider),
    owner: ref.read(ledgerIdentityProvider).ownerKey,
    registerSet: reply == null
        ? null
        : (query, range) {
            final set = AssistantBillSet(
              id: 's${_nextSetId++}',
              query: query.copyWith(ranges: [range.range]),
              billIds: [for (final it in range.items) it.bill.id],
              expenseNet: range.expenseNet,
              income: range.income,
            );
            reply.sets = [...reply.sets, set];
            return set.id;
          },
    app: AssistantApp(ref),
    resolveSet: (id) => _setById(id)?.billIds,
    fileOf: (id) => _files[id],
    saveImport: (file) => file.commit(
      mediaStore: ref.read(mediaStoreProvider),
      shrink: ref.read(importFilePickerProvider).shrinkImage,
      onImages: (done, total) {
        importProgress.value = done < total ? '正在存图片 $done / $total，请不要关闭 App' : '';
      },
    ),
  );

  /// 助手要打开的页面；助手页面在最前面时才跳过去，跳完清空。
  final ValueNotifier<String> openPage = ValueNotifier('');

  /// 导入图片的进度；空表示没有在存。
  final ValueNotifier<String> importProgress = ValueNotifier('');

  AssistantBillSet? _setById(String id) {
    for (final m in state.reversed) {
      for (final s in m.sets) {
        if (s.id == id) return s;
      }
    }
    return null;
  }

  Future<void> _load() async {
    final db = _db;
    final rows = await (db.select(
      db.assistantMessages,
    )..orderBy([(t) => OrderingTerm.asc(t.id)])).get();
    if (_disposed || rows.isEmpty) return;
    final loaded = <AssistantMessage>[];
    for (final row in rows) {
      _stored[row.id] = row.bodyJson;
      try {
        loaded.add(AssistantMessage.fromJson(row.id, _decodeMap(row.bodyJson)));
      } catch (_) {
        // 读不出来的旧消息跳过，不影响其他的。
      }
    }
    final executor = _executor();
    for (final m in loaded) {
      for (final d in m.drafts) {
        if (d.savedBillId == null && !d.discarded) await _checkDuplicate(d.draft);
      }
      for (final a in m.actions) {
        await _reconcile(executor, m, a);
      }
    }
    if (_disposed) return;
    _nextId = rows.last.id + 1;
    _nextSetId = [
      1,
      for (final m in loaded)
        for (final s in m.sets) (int.tryParse(s.id.substring(1)) ?? 0) + 1,
    ].reduce((a, b) => a > b ? a : b);
    state = loaded;
  }

  /// 卡片可能没存上最后的结果：账本改没改以操作日志为准。
  Future<void> _reconcile(AgentActionExecutor executor, AssistantMessage m, AssistantAction a) async {
    final open = a.status == AgentCardStatus.pending || a.status == AgentCardStatus.executing;
    if (!open && a.status != AgentCardStatus.done) return;
    final log = !open && a.logId != null
        ? await executor.getLog(a.logId!)
        : await executor.findActionLog(messageId: m.logKey, actionId: a.action.id);
    if (log?.status == 'undone') {
      a
        ..status = AgentCardStatus.undone
        ..logId = log!.id
        ..error = ''
        ..resultText = '已撤销';
      return;
    }
    if (log?.status == 'done') {
      if (open) {
        a
          ..status = AgentCardStatus.done
          ..logId = log!.id
          ..error = ''
          ..resultText = '这笔操作已经执行过了。';
      }
      a.undo = executor.undoOf(log!);
      return;
    }
    if (!open) return;
    // 和账本一起提交的动作，日志还是 pending 说明整个回滚了，可以重新确认。
    final rolledBack = log != null && log.status == 'pending' && !executor.isUnfinished(log);
    if (a.status == AgentCardStatus.executing && !rolledBack) {
      a
        ..status = AgentCardStatus.failed
        ..error = 'App 中途关闭了，请看看账单有没有改好';
      return;
    }
    if (log != null && executor.isUnfinished(log)) {
      a
        ..status = AgentCardStatus.failed
        ..error = AgentActionExecutor.unfinishedText;
      return;
    }
    // 还没确认的按现在的账单重新算一遍；已经对不上了就作废。
    a.status = AgentCardStatus.pending;
    try {
      a.preview = await executor.prepare(a.action);
    } catch (e) {
      a
        ..status = AgentCardStatus.cancelled
        ..resultText = '已失效：$e';
    }
  }

  /// 换账本、恢复备份会清掉本机数据，内存里的对话也要跟着清。
  Future<void> syncWithStorage() async {
    await _ready;
    await _saving;
    if (_disposed || state.isEmpty || busy) return;
    final db = _db;
    final any = await (db.select(db.assistantMessages)..limit(1)).get();
    if (any.isEmpty && !_disposed && !busy) {
      _stored.clear();
      state = const [];
    }
  }

  void _save() {
    final rows = <int, String>{};
    for (final m in state) {
      if (m.fromUser || m.status != AssistantMsgStatus.pending) {
        rows[m.id] = jsonEncode(m.toJson());
      } else {
        // 回答到一半 App 被关掉：下次打开能重试。
        rows[m.id] = jsonEncode(
          (AssistantMessage(
                id: m.id,
                fromUser: false,
                text: '上次没回答完，点重试再来一次',
                status: AssistantMsgStatus.error,
                createdAt: m.createdAt,
              )..retryText = m.retryText)
              .toJson(),
        );
      }
    }
    final changed = {
      for (final e in rows.entries)
        if (_stored[e.key] != e.value) e.key: e.value,
    };
    if (changed.isEmpty) return;
    _stored.addAll(changed);
    final db = _db;
    _saving = _saving.then((_) async {
      try {
        await db.batch((b) {
          for (final e in changed.entries) {
            b.insert(
              db.assistantMessages,
              AssistantMessagesCompanion.insert(id: Value(e.key), bodyJson: e.value),
              mode: InsertMode.insertOrReplace,
            );
          }
          b.deleteWhere(
            db.assistantMessages,
            (t) => t.id.isSmallerOrEqualValue(rows.keys.last - _maxMessages),
          );
        });
      } catch (_) {
        // 对话没存上不影响使用。
      }
    });
  }

  bool get busy => state.any((m) => m.status == AssistantMsgStatus.pending);

  void _touch() {
    if (_disposed) return;
    state = List<AssistantMessage>.of(state);
    _save();
  }

  AssistantMessage? byId(int id) {
    for (final m in state) {
      if (m.id == id) return m;
    }
    return null;
  }

  /// 清空对话（会丢弃正在进行的请求）。
  void clear() {
    _generation++;
    _api?.close();
    _api = null;
    state = const [];
    for (final f in _files.values) {
      if (!f.committed) f.file.close();
    }
    _files.clear();
    _stored.clear();
    final db = _db;
    _saving = _saving.then((_) => db.delete(db.assistantMessages).go());
  }

  /// 不等了：停下正在进行的回答。
  void stop() {
    final msg = state.where((m) => m.status == AssistantMsgStatus.pending).firstOrNull;
    if (msg == null) return;
    _generation++;
    _api?.close();
    _api = null;
    msg
      ..status = AssistantMsgStatus.error
      ..errorCode = 'stopped'
      ..text = '已停止';
    _touch();
  }

  /// 本次打开 App 期间用户发来的账单文件。
  final Map<String, ImportWorkspace> _files = {};

  ImportWorkspace? fileById(String id) => _files[id];

  /// 发送一句话，可以带一份账单文件。
  Future<void> send(String text, {ImportFile? file}) => _send(text, file: file);

  Future<void> _send(String text, {ImportFile? file, bool auto = false}) async {
    final content = text.trim().isEmpty && file != null ? '帮我导入这个文件' : text.trim();
    await _ready;
    if (content.isEmpty || busy || _disposed) return;
    final user = AssistantMessage(id: _nextId++, fromUser: true, text: content)..more = auto;
    if (file != null) {
      final id = 'f${user.id}';
      _files[id] = ImportWorkspace(
        id: id,
        file: file,
        db: _db,
        defaultMemberId: await _myMemberId(),
      );
      user
        ..fileId = id
        ..fileName = file.name;
    }
    final reply = AssistantMessage(
      id: _nextId++,
      fromUser: false,
      text: '',
      status: AssistantMsgStatus.pending,
    )..pendingHint = '正在思考…';
    reply.retryText = content;
    state = [...state, user, reply];
    _save();
    await _run(reply, content);
  }

  Future<int?> _myMemberId() async {
    final uuid = ref.read(ledgerIdentityProvider).memberUuid;
    final members = await (_db.select(_db.members)..where((m) => m.deletedAt.isNull())).get();
    return (members.where((m) => m.uuid == uuid).firstOrNull ??
            members.where((m) => m.isDefault).firstOrNull)
        ?.id;
  }

  /// 出错后重试。
  Future<void> retry(int messageId) async {
    final msg = byId(messageId);
    if (msg == null || msg.status != AssistantMsgStatus.error || busy) return;
    msg
      ..status = AssistantMsgStatus.pending
      ..pendingHint = '正在思考…'
      ..errorCode = ''
      ..text = ''
      ..rawText = ''
      ..sets = const []
      ..cardSetIds = const [];
    _touch();
    await _run(msg, msg.retryText);
  }

  /// 发给模型的对话历史：最后一条是当前用户这句话。
  /// 助手的话后面带上当时查到的账单组和操作结果，用户说「把这些改掉」才知道指什么。
  List<Map<String, String>> _history(AssistantMessage upTo) {
    final out = <Map<String, String>>[];
    for (final m in state) {
      if (m.id == upTo.id) break;
      if (m.status != AssistantMsgStatus.done || m.text.trim().isEmpty) {
        continue;
      }
      if (m.fromUser) {
        out.add({
          'role': 'user',
          'content': m.fileName.isEmpty
              ? m.text
              : '〔发来文件 ${m.fileId}：${safeFileName(m.fileName)}${_files.containsKey(m.fileId) ? '' : '（已经不在了，要用得重新发）'}〕\n${m.text}',
        });
        continue;
      }
      final notes = [
        for (final s in m.sets.take(8))
          '查到的账单 ${s.id}：${s.label} · ${s.filtersText}，${s.billIds.length} 笔，'
              '${s.query.type == 'income' ? '收入 ${formatCents(s.income)}' : '支出 ${formatCents(s.expenseNet)}'} 元',
        for (final a in m.actions) '操作：${a.preview.summary}（${a.outcome}）',
        for (final d in m.drafts)
          '记账草稿：${d.draft.title.isEmpty ? '未命名' : d.draft.title} ${formatCents(d.draft.amountCents)} 元'
              '（${d.savedBillId != null ? '已保存，bill_id=${d.savedBillId}' : (d.discarded ? '用户不要了' : '等用户保存')}）',
      ];
      out.add({
        'role': 'assistant',
        'content': [
          if (notes.isNotEmpty) '〔${notes.join('；')}〕',
          m.rawText.isEmpty ? m.text : m.rawText,
        ].join('\n'),
      });
    }
    return out.length > 12 ? out.sublist(out.length - 12) : out;
  }

  /// 最近几句用户的话，用来找相似的历史账单。
  String _recentUserText(AssistantMessage upTo, String latest) {
    final texts = [
      for (final m in state)
        if (m.fromUser && m.id < upTo.id) m.text,
    ];
    return [...texts.skip(texts.length > 3 ? texts.length - 3 : 0), latest].join('\n');
  }

  Future<void> _run(AssistantMessage reply, String userText) async {
    final gen = ++_generation;
    bool stale() => _disposed || gen != _generation || byId(reply.id) == null;
    reply.retryText = userText;
    final channel = AiChannelSettings.load(ref.read(sharedPreferencesProvider));
    ({String baseUrl, String token})? server;
    try {
      await ref.read(syncServiceProvider).init();
      if (stale()) return;
      if (channel.isCustom) {
        if (!channel.customConfigured) {
          throw const AiImportException(
            '请先到「我的 › AI 渠道」填好自己的 AI（Base URL / API Key / 模型）',
            code: 'ai_not_configured',
          );
        }
      } else {
        server = await ref.read(aiServerProvider).open();
        if (stale()) return;
      }
      final db = ref.read(appDatabaseProvider);
      final identity = ref.read(ledgerIdentityProvider);
      final context = await buildAiImportContext(
        db,
        myMemberUuid: identity.memberUuid,
        ownerUsername: identity.ownerKey,
        relevantTo: _recentUserText(reply, userText),
        forAssistant: true,
      );
      context['pending'] = [
        for (final job in ref.read(aiJobsProvider))
          if (job.reviewable) ...job.drafts!,
      ].length;
      final messages = _history(reply);
      if (messages.isEmpty || messages.last['role'] != 'user') {
        messages.add({'role': 'user', 'content': userText});
      }
      if (stale()) return;

      final api = channel.isCustom
          ? ModelAssistantApi(DirectAiClient(channel))
          : ref
                .read(assistantApiFactoryProvider)
                .create(baseUrl: server!.baseUrl, token: server.token);
      _api = api;
      try {
        if (api is AgentAssistantApi) {
          await _runAgentLoop(
            reply: reply,
            messages: messages,
            context: context,
            stale: stale,
            api: api as AgentAssistantApi,
          );
        } else {
          await _runLegacyChat(
            reply: reply,
            messages: messages,
            context: context,
            api: api,
            stale: stale,
          );
        }
      } finally {
        api.close();
        if (_api == api) _api = null;
      }
    } on AiImportException catch (e) {
      if (stale()) return;
      if (await _offerPreset(reply, e)) return;
      reply
        ..status = AssistantMsgStatus.error
        ..errorCode = e.code
        ..text = e.message;
      _touch();
    } catch (e) {
      if (stale()) return;
      reply
        ..status = AssistantMsgStatus.error
        ..text = '出错了：$e';
      _touch();
    }
  }

  static const _importLater = '想让 AI 接着整理，先别导入，过会儿发一句「继续」。';

  /// AI 用不了，但文件是认得的格式：底稿已经打好，照样可以预览导入。
  Future<bool> _offerPreset(AssistantMessage reply, AiImportException e) async {
    final file = _files.values.where((f) => !f.committed).lastOrNull;
    if (file == null) return false;
    if (file.report.isEmpty) await file.open();
    if (file.preset.isEmpty) return false;
    return _offerImport(
      reply,
      file,
      'AI 没能答完（${e.message}）。账单已经按「${file.preset}」的格式整理好，可以直接导入。$_importLater',
    );
  }

  /// 不再问 AI，把整理到现在的草稿直接拿出来确认；草稿还不能导入时返回 false。
  Future<bool> _offerImport(AssistantMessage reply, ImportWorkspace file, String text) async {
    final AssistantAction card;
    try {
      card = AssistantAction(
        await _executor(reply).prepare(
          AgentAction(
            id: 'preset',
            name: 'import.preview',
            risk: agentActionRisk('import.preview'),
            arguments: {'file': file.id},
          ),
        ),
      );
    } on AgentActionException {
      return false;
    }
    _retireImportCards(reply);
    reply
      ..actions = [...reply.actions, card]
      ..text = text
      ..rawText = text
      ..status = AssistantMsgStatus.done;
    _touch();
    return true;
  }

  /// AI 在同一处打转：别再花次数问，整理到哪儿就从哪儿确认，还差什么就直说。
  Future<void> _giveUpImport(AssistantMessage reply, ImportWorkspace file) async {
    if (await _offerImport(reply, file, '整理好了，核对一下再导入。要改的地方直接告诉我。')) return;
    final problems = (file.report['problems'] as Map?)?.keys.join('；') ?? '';
    final text = problems.isEmpty
        ? '这份文件我没看懂。说说每一列是什么意思，我再试一次。'
        : '这份文件还有几处没弄明白：$problems。告诉我怎么处理，我接着整理。';
    reply
      ..text = text
      ..rawText = text
      ..status = AssistantMsgStatus.done;
    _touch();
  }

  /// 多步账本 Agent 循环：只读动作本地执行并回传 observations；写动作生成确认卡停止。
  Future<void> _runAgentLoop({
    required AssistantMessage reply,
    required List<Map<String, String>> messages,
    required Map<String, dynamic> context,
    required bool Function() stale,
    required AgentAssistantApi api,
  }) async {
    final executor = _executor(reply);
    final observations = <Map<String, dynamic>>[];
    final files = [for (final f in _files.values) if (!f.committed) f];
    if (files.isNotEmpty) {
      final file = files.last;
      final first = file.report.isEmpty;
      if (first) {
        reply.pendingHint = '正在看文件…';
        _touch();
      }
      observations.add({
        'action': first ? 'import.open' : 'import.status',
        'data': first ? await file.open() : file.describe(),
      });
      if (stale()) return;
    }
    // 导入完了，之前的对话里仍会提到文件里的人。
    final people = {for (final f in _files.values) ...f.people};
    if (people.isNotEmpty) context = {...context, PrivacyMask.privatePeopleKey: people.toList()};
    final asked = <String>{};
    final printed = <String>{};
    var stuck = 0;
    final suggestions = <String>[];
    var lastReply = '';
    var writeFailures = 0;

    Future<void> finish(String text) async {
      final resolved = await resolveAssistantLinks(_db, text, _setById);
      if (stale()) return;
      reply
        ..rawText = text
        ..text = resolved.text
        ..links = resolved.links
        ..suggestions = suggestions
        ..cardSetIds = reply.actions.isEmpty && reply.drafts.isEmpty
            ? _cardSets(reply, text)
            : const []
        ..status = AssistantMsgStatus.done;
      _touch();
      final page = reply.actions.where((a) => a.status == AgentCardStatus.done && a.preview.location.isNotEmpty);
      if (page.isNotEmpty) openPage.value = page.last.preview.location;
    }

    // 处理文件要来回改好几遍，多给些步数。
    final maxRounds = files.isEmpty ? 8 : 24;
    for (var round = 0; round < maxRounds; round++) {
      if (stale()) return;
      if (round == 0) reply.pendingHint = '正在思考…';
      _touch();
      final turn = await api.agent({
        'context': context,
        'messages': messages,
        'observations': observations,
        'with_file': files.isNotEmpty,
      });
      if (stale()) return;
      if (turn.reply.trim().isNotEmpty) lastReply = turn.reply.trim();
      suggestions
        ..clear()
        ..addAll(turn.suggestions);

      final writes = <AgentAction>[];
      final reads = <AgentAction>[];
      final creates = <AgentAction>[];
      for (final action in turn.actions) {
        if (!isAllowedAgentAction(action.name)) continue;
        if (action.name == 'bill.create') {
          creates.add(action);
          continue;
        }
        if (agentActionRisk(action.name) == 'L0') {
          reads.add(action);
        } else {
          writes.add(action);
        }
      }

      if (creates.isNotEmpty) {
        final asked = [
          for (final a in creates)
            if (((a.arguments['amount_cents'] as Object?) is num) &&
                (a.arguments['amount_cents'] as num) > 0)
              a.arguments,
        ];
        final drafts = await _resolveDrafts([for (final a in asked) AiRecognizeDraft.fromJson(a)]);
        if (stale()) return;
        if (drafts.isEmpty && writes.isEmpty) {
          await finish('没听出金额呢，可以说得具体一点，比如「中午吃面 25 微信」。');
          return;
        }
        reply.drafts = [
          for (final (i, d) in drafts.indexed)
            AssistantDraft(
              d,
              reimburse: d.type == 'income' || drafts.length != asked.length
                  ? ReimburseStatus.none
                  : ReimburseStatus.values.where((s) => s.name == asked[i]['reimburse_status']).firstOrNull ??
                        ReimburseStatus.none,
              recurring: drafts.length == asked.length ? DraftRecurring.parse(asked[i]['recurring']) : null,
            ),
        ];
        if (writes.isEmpty) {
          await finish(
            lastReply.isNotEmpty ? lastReply : '帮你生成了 ${drafts.length} 条草稿，确认一下就能保存～',
          );
          return;
        }
      }

      if (writes.isNotEmpty) {
        final cards = <AssistantAction>[];
        final failures = <String>[];
        for (final raw in writes.take(3)) {
          try {
            final card = AssistantAction(await _prepareUnique(executor, reply, raw, cards));
            if (stale()) return;
            // 前面有要确认的，后面的可能靠它，就一起等确认。
            if (card.preview.direct && cards.every((c) => c.status == AgentCardStatus.done)) {
              reply.pendingHint = '${card.preview.summary}…';
              _touch();
              await _perform(reply, card);
              if (card.status == AgentCardStatus.failed) throw AgentActionException(card.error);
              observations.add({'action': raw.name, 'done': card.preview.summary, 'result': card.resultText});
            }
            cards.add(card);
          } on AgentActionException catch (e) {
            failures.add(e.message);
            observations.add({'action': raw.name, 'error': e.message});
          }
        }
        if (stale()) return;
        // 一个都没成：把原因告诉模型，让它改对了再来。
        if (cards.isEmpty && ++writeFailures < 3 && round < maxRounds - 1) {
          reply.pendingHint = '换个办法再试…';
          continue;
        }
        if (cards.any((c) => c.action.name == 'import.preview')) _retireImportCards(reply);
        reply.actions = [...reply.actions, ...cards];
        final waiting = cards.any((c) => c.status == AgentCardStatus.pending);
        // 直接做完了、后面还有事：不用等用户，接着问下一步。
        if (!waiting && turn.more && round < maxRounds - 1) {
          reply.pendingHint = '继续下一步…';
          continue;
        }
        reply.more = turn.more && waiting;
        await finish(
          [
            // 直接做的没做成时，AI 说的「已经改好」不能给用户看。
            if (lastReply.isNotEmpty && (failures.isEmpty || waiting)) lastReply,
            if (failures.isNotEmpty) '没能做到：${failures.join('；')}',
            // 挑图标、记下待核对的，按钮上自己说清了。
            if (waiting &&
                !lastReply.contains('确认') &&
                cards.any(
                  (c) =>
                      c.status == AgentCardStatus.pending &&
                      !const {assistantIconTask, 'pending.save', 'pending.drop'}.contains(c.action.arguments['do']),
                ))
              '请确认下面的操作，确认后才会生效。',
            if (reply.more) '确认后我会接着做下一步。',
          ].join('\n'),
        );
        return;
      }

      if (reads.isNotEmpty) {
        final before = observations.length;
        for (final action in reads.take(2)) {
          reply.pendingHint = action.summary.isNotEmpty
              ? '${action.summary}…'
              : action.name == 'config.get'
                  ? '正在看现在的配置…'
                  : '正在查账…';
          _touch();
          if (!asked.add('${action.name}${jsonEncode(action.arguments)}')) {
            observations.add({
              'action': action.name,
              'error': action.name == 'import.run'
                  ? '这段程序刚跑过，再跑也一样。最近一份 report 就是草稿现在的样子：没有 problems 就用 import.preview，分不出类的留空'
                  : '这个查询刚刚查过了，结果在前面；请直接回答，或者换条件',
            });
            continue;
          }
          if (action.name == 'import.run') {
            observations.add(await _runImport(action));
            continue;
          }
          try {
            final obs = await executor.runRead(action);
            observations.add(obs.toJson());
          } on AgentActionException catch (e) {
            observations.add({
              'action': action.name,
              'error': e.message,
            });
          } catch (e) {
            observations.add({
              'action': action.name,
              'error': '执行失败：$e',
            });
          }
        }
        if (stale()) return;
        if (files.isNotEmpty) {
          final news = observations.skip(before).any((o) {
            if (o['action'] != 'import.run') return o['error'] == null;
            final data = o['data'];
            return data is Map &&
                (data.containsKey('report') || (data['printed'] is String && printed.add(data['printed'] as String)));
          });
          stuck = news ? 0 : stuck + 1;
          if (stuck >= 4) return _giveUpImport(reply, files.last);
        }
        // 步骤多了以后，前面几次的明细不再重复发，只留合计；文件的检查报告留最近一份。
        final report = observations.lastIndexWhere((o) => o['data'] is Map && (o['data'] as Map).containsKey('report'));
        for (var i = 0; i < observations.length; i++) {
          if (observations[i]['data'] case final Map data when i < report) data.remove('report');
          if (i < observations.length - 2) _dropBillDetails(observations[i], people);
        }
        reply.pendingHint = '正在整理结果…';
        continue;
      }

      // 没有动作 → 最终回答。
      await finish(lastReply.isNotEmpty ? lastReply : '没太听明白，换个说法再试试？');
      return;
    }
    if (stale()) return;
    if (files.isNotEmpty) return _giveUpImport(reply, files.last);
    await finish(lastReply.isNotEmpty ? lastReply : '这个操作有点复杂，可以换个说法再试试。');
  }

  Future<Map<String, dynamic>> _runImport(AgentAction action) async {
    final raw = action.arguments['code'];
    final code = raw is List ? raw.join('\n') : '${raw ?? ''}';
    final file = _files['${action.arguments['file'] ?? ''}'] ?? _files.values.lastOrNull;
    if (file == null || file.committed || code.trim().isEmpty) {
      return {
        'action': action.name,
        'error': code.trim().isEmpty ? 'code 是空的' : '没有这份文件，请用户重新发一次',
      };
    }
    return {
      'action': action.name,
      'data': {
        'code': clipPrivate(code, 4000, file.people),
        ...await file.run(code),
      },
    };
  }

  /// 有了新的预览，之前没确认的就作废。
  void _retireImportCards(AssistantMessage except) {
    for (final m in state) {
      if (identical(m, except)) continue;
      for (final a in m.actions) {
        if (a.action.name == 'import.preview' && a.status == AgentCardStatus.pending) {
          a
            ..status = AgentCardStatus.cancelled
            ..resultText = '已经改过了，看下面新的预览';
        }
      }
    }
  }

  /// 用户在预览页里改了勾选或分类：刷新确认卡上的数字。
  Future<void> refreshAction(int messageId, String actionId) async {
    final card = byId(messageId)?.actions.where((a) => a.action.id == actionId).firstOrNull;
    if (card == null || card.status != AgentCardStatus.pending) return;
    card.preview = await _executor().prepare(card.action);
    _touch();
  }

  static void _dropBillDetails(Map<String, dynamic> observation, Set<String> people) {
    final data = observation['data'];
    if (data is! Map) return;
    if (observation['action'] == 'import.run') {
      final printed = data['printed'];
      if (printed is String && printed.length > 600) data['printed'] = clipPrivate(printed, 600, people, suffix: '…（略）');
      return;
    }
    for (final holder in [data, ...(data['ranges'] as List? ?? const [])]) {
      if (holder is Map && holder.remove('bills') != null) {
        holder['bills_note'] = '明细已略去，需要时重新查';
      }
    }
  }

  /// 回答下面显示哪几组账单：回答里链接到的；没有链接就用最后查的几组。
  List<String> _cardSets(AssistantMessage reply, String raw) {
    final sets = [for (final s in reply.sets) if (s.billIds.isNotEmpty) s.id];
    final linked = [for (final id in sets) if (raw.contains('|$id]]') || raw.contains('|$id|')) id];
    final shown = linked.isNotEmpty ? linked : sets;
    return shown.length > 4 ? shown.sublist(shown.length - 4) : shown;
  }

  /// AI 给的草稿对应到本地分类 / 账户，并查重。
  Future<List<AiDraftState>> _resolveDrafts(List<AiRecognizeDraft> raw) async {
    final db = ref.read(appDatabaseProvider);
    final drafts = await resolveAiDrafts(
      db,
      raw,
      myMemberUuid: ref.read(ledgerIdentityProvider).memberUuid,
    );
    for (final d in drafts) {
      await _checkDuplicate(d);
    }
    return drafts;
  }

  Future<void> _checkDuplicate(AiDraftState d) async {
    d.duplicates = await findDuplicateBills(
      _db,
      type: d.type == 'income' ? BillType.income : BillType.expense,
      amountCents: d.amountCents,
      occurredAt: d.occurredAt ?? DateTime.now(),
    );
  }

  /// 旧 `/v1/ai/chat` 流程，兼容尚未实现 Agent 的客户端/测试假实现。
  Future<void> _runLegacyChat({
    required AssistantMessage reply,
    required List<Map<String, String>> messages,
    required Map<String, dynamic> context,
    required AssistantApi api,
    required bool Function() stale,
  }) async {
    final db = ref.read(appDatabaseProvider);
    final plan = await api.chat({
      'stage': 'plan',
      'context': context,
      'messages': messages,
    });
    if (stale()) return;

    if (plan.intent == 'record' && plan.drafts.isNotEmpty) {
      final drafts = await _resolveDrafts(plan.drafts);
      if (stale()) return;
      reply
        ..drafts = [for (final d in drafts) AssistantDraft(d)]
        ..text = plan.reply.trim().isEmpty
            ? '帮你生成了 ${drafts.length} 条草稿，确认一下就能保存～'
            : plan.reply.trim()
        ..status = AssistantMsgStatus.done;
      _touch();
      return;
    }

    if (plan.intent == 'query' && plan.query != null) {
      reply.pendingHint = '正在查账…';
      _touch();
      final AssistantQueryResult result;
      try {
        final register = _executor(reply).registerSet!;
        result = await runAssistantQuery(
          db,
          plan.query!,
          setIdOf: (range) => register(plan.query!, range),
        );
      } on AssistantQueryException catch (e) {
        throw AiImportException(e.message, code: 'bad_query');
      }
      if (stale()) return;
      reply.pendingHint = '正在分析…';
      _touch();
      final answer = await api.chat({
        'stage': 'answer',
        'context': context,
        'messages': messages,
        'data': result.payload,
      });
      if (stale()) return;
      reply
        ..text = answer.reply.trim()
        ..cardSetIds = _cardSets(reply, '')
        ..status = AssistantMsgStatus.done;
      _touch();
      return;
    }

    reply
      ..text = plan.reply.trim().isEmpty ? '嗯嗯，我在～' : plan.reply.trim()
      ..status = AssistantMsgStatus.done;
    _touch();
  }

  /// 用户确认写动作：幂等检查 → 本地执行 → 记录 undo 快照和日志。
  Future<void> confirmAction(int messageId, String actionId) async {
    final msg = byId(messageId);
    if (msg == null) return;
    final card = msg.actions.where((a) => a.action.id == actionId).firstOrNull;
    if (card == null || card.status != AgentCardStatus.pending) return;
    await _perform(msg, card);
    // 切换账本后这个对话就关了，不接着做。
    if (card.status == AgentCardStatus.done && card.preview.normalized['leaves'] != true) await _continueAfter(msg);
  }

  /// 同一条回复里可能分几步做，每一步 AI 都从 act_1 编起。
  static AgentAction _uniqueAction(AgentAction a, Set<String> used) {
    var id = a.id;
    for (var n = 2; used.contains(id); n++) {
      id = '${a.id}_$n';
    }
    return id == a.id
        ? a
        : AgentAction(id: id, name: a.name, risk: a.risk, arguments: a.arguments, summary: a.summary);
  }

  /// 编号要避开这条回复里的卡片；卡片没存上、重试同一条消息时，日志里用过的也要避开。
  Future<AgentPreparedAction> _prepareUnique(
    AgentActionExecutor executor,
    AssistantMessage reply,
    AgentAction raw,
    List<AssistantAction> cards,
  ) async {
    final used = {for (final a in [...reply.actions, ...cards]) a.action.id};
    final action = _uniqueAction(raw, used);
    final prep = await executor.prepare(action);
    // 按归一化后的参数比，和日志里的一致。
    final taken = await executor.takenActionIds(reply.logKey, prep.action);
    if (!taken.contains(action.id)) return prep;
    return executor.prepare(_uniqueAction(raw, {...used, ...taken}));
  }

  Future<void> _perform(AssistantMessage msg, AssistantAction card) async {
    card
      ..status = AgentCardStatus.executing
      ..error = '';
    _touch();
    final executor = _executor();
    try {
      final run = await executor.executeLogged(card.preview, messageId: msg.logKey);
      card
        ..status = AgentCardStatus.done
        ..logId = run.logId
        ..undo = run.undo
        ..resultText = run.resultText;
      if (!run.duplicate && msg.text.endsWith(_importLater)) {
        msg.text = msg.rawText = msg.text.substring(0, msg.text.length - _importLater.length);
      }
      _touch();
    } on AgentActionException catch (e) {
      card
        ..status = AgentCardStatus.failed
        ..error = e.message;
      _touch();
    } catch (e) {
      card
        ..status = AgentCardStatus.failed
        ..error = '执行失败：$e';
      _touch();
    }
  }

  /// 撤销已执行的写动作。没撤成账本就没变，卡片还是「已完成」，只带上原因。
  Future<void> undoAction(int messageId, String actionId) async {
    final msg = byId(messageId);
    if (msg == null) return;
    final card = msg.actions.where((a) => a.action.id == actionId).firstOrNull;
    if (card == null || !card.canUndo) return;
    try {
      final result = await _executor().undoLogged(card.logId!);
      card
        ..status = AgentCardStatus.undone
        ..error = ''
        ..resultText = result;
    } catch (e) {
      if (e is AgentUndoExpired) card.undo = null;
      card.error = '撤销失败：$e';
    }
    _touch();
  }

  /// 批量动作里只留 [keep] 这些账单，重新生成确认卡。
  Future<void> pickActionBills(int messageId, String actionId, Set<int> keep) async {
    final card = byId(messageId)?.actions.where((a) => a.action.id == actionId).firstOrNull;
    if (card == null || card.status != AgentCardStatus.pending) return;
    if (keep.isEmpty) return cancelAction(messageId, actionId);
    await _prepareAgain(card, {
      'bill_ids': [for (final id in card.candidates) if (keep.contains(id)) id],
    });
  }

  /// 换图标时挑哪个；[picked] 按分类排，空表示那个分类不换。
  Future<void> pickIcons(int messageId, String actionId, List<int?> picked) async {
    final card = byId(messageId)?.actions.where((a) => a.action.id == actionId).firstOrNull;
    if (card == null || card.status != AgentCardStatus.pending) return;
    await _prepareAgain(card, {'picked': picked});
  }

  Future<void> _prepareAgain(AssistantAction card, Map<String, dynamic> change) async {
    final old = card.action;
    card.preview = await _executor().prepare(
      AgentAction(
        id: old.id,
        name: old.name,
        risk: old.risk,
        summary: old.summary,
        arguments: {...old.arguments, ...change},
      ),
    );
    _touch();
  }

  void cancelAction(int messageId, String actionId) {
    final msg = byId(messageId);
    if (msg == null) return;
    final card = msg.actions.where((a) => a.action.id == actionId).firstOrNull;
    if (card == null || card.status != AgentCardStatus.pending) return;
    card.status = AgentCardStatus.cancelled;
    _touch();
    unawaited(_continueAfter(msg));
  }

  /// 最多自动接着做几步，免得助手没完没了。
  static const int maxAutoSteps = 4;

  /// 助手说过「确认后还有下一步」：这条回复的操作都有了结果，就替用户说一声继续。
  ///
  /// 有失败的不接，让用户先看是怎么回事；一个都没确认（全取消了）也不接。
  Future<void> _continueAfter(AssistantMessage msg) async {
    if (!msg.more || busy || _disposed || state.lastOrNull?.id != msg.id) return;
    bool any(AgentCardStatus status) => msg.actions.any((a) => a.status == status);
    if (any(AgentCardStatus.pending) || any(AgentCardStatus.executing)) return;
    if (any(AgentCardStatus.failed) || !any(AgentCardStatus.done)) return;
    var steps = 0;
    for (final m in state.reversed) {
      if (!m.fromUser) continue;
      if (!m.more) break;
      steps++;
    }
    if (steps >= maxAutoSteps) return;
    msg.more = false;
    await _send('已确认，继续', auto: true);
  }

  Map<String, dynamic> _decodeMap(String raw) {
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) return Map<String, dynamic>.from(decoded);
    } catch (_) {}
    return const {};
  }

  /// 留一份 AI 原始草稿，用户以后改了这笔账，每日总结能对比出来。
  Future<void> _recordDraft(int billId, AiDraftState draft) async {
    try {
      await AiBillDraftRepository(ref.read(appDatabaseProvider))
          .record(billId: billId, draft: draft.original);
    } catch (_) {}
  }

  /// 保存草稿为账单，返回账单 id。
  Future<int?> saveDraft(int messageId, int index) async {
    final msg = byId(messageId);
    if (msg == null || index < 0 || index >= msg.drafts.length) return null;
    final item = msg.drafts[index];
    if (item.savedBillId != null || item.discarded || item.saving) {
      return item.savedBillId;
    }
    item.saving = true;
    _touch();
    try {
      final d = item.draft;
      final ledger = await ref
          .read(ledgerRepositoryProvider)
          .getDefaultLedger();
      final type = d.type == 'income' ? BillType.income : BillType.expense;
      final at = d.occurredAt ?? DateTime.now();
      // 草稿编号先落盘，再记账。
      await _saving;
      final db = ref.read(appDatabaseProvider);
      var asRefund = false;
      // 账单、周期、报销、退款要么都记上，要么都不记。
      final id = await db.transaction(() async {
        // 记完没来得及写回对话就被关了的，不再记一遍。
        final record = await draftRecord(db, d.id);
        if (record.id case final id?) return id;
        if (await draftRefundedBill(db, d.id) case final id?) {
          asRefund = true;
          return id;
        }
        for (final stale in record.staleRules) {
          await ref.read(recurringRepositoryProvider).softDeleteRule(stale);
        }
        final day = DateTime(at.year, at.month, at.day);
        final rule = item.recurring == null
            ? null
            : await ref
                  .read(recurringRepositoryProvider)
                  .createRule(
                    uuid: record.ruleUuid,
                    ledgerId: ledger.id,
                    frequency: item.recurring!.frequency,
                    everyN: item.recurring!.everyN,
                    startDate: day,
                    endDate: item.recurring!.endDate,
                    type: type,
                    amountCents: d.amountCents,
                    categoryId: d.categoryId,
                    accountId: d.accountId,
                    account: d.accountName ?? '',
                    note: d.note.trim(),
                    merchant: d.merchant.trim(),
                    title: d.title.trim(),
                    memberId: d.memberId,
                    tagIds: d.tagIds,
                  );
        final id = await ref
            .read(billRepositoryProvider)
            .createBill(
              ledgerId: ledger.id,
              type: type,
              amountCents: d.amountCents,
              originalAmountCents: d.originalAmountCents,
              discountAmountCents: d.discountCents,
              categoryId: d.categoryId,
              accountId: d.accountId,
              account: d.accountName ?? '',
              occurredAt: at,
              note: d.note.trim(),
              merchant: d.merchant.trim(),
              title: d.title.trim(),
              memberId: d.memberId,
              tagIds: d.tagIds,
              // 这一笔就是第一期，编号按规则算，另一台手机生成时会合成同一笔。
              uuid: rule == null ? record.uuid : recurringBillUuid(rule.uuid, occurrenceDateKey(day)),
              recurringRuleId: rule?.id,
              recurringOccurrence: rule == null ? null : occurrenceDateKey(day),
            );
        if (d.refundedCents > 0) {
          await ref
              .read(refundRepositoryProvider)
              .addRefund(
                billId: id,
                amountCents: d.refundedCents,
                occurredAt: d.refundedAt ?? DateTime.now(),
                reason: '记账时已退款',
              );
        }
        if (item.reimburse != ReimburseStatus.none) {
          await ref
              .read(billRepositoryProvider)
              .updateReimbursement(
                billId: id,
                status: item.reimburse,
                reimbursedCents: item.reimburse == ReimburseStatus.done ? d.amountCents - d.refundedCents : null,
              );
        }
        return id;
      });
      item.savedBillId = id;
      // 按退款记的，原账单不是照这条草稿填的。
      if (!asRefund) await _recordDraft(id, d);
      return id;
    } finally {
      item.saving = false;
      _touch();
    }
  }

  /// 草稿在「记一笔」页面里改过并保存了：标成已保存。
  void markSaved(int messageId, int index, int billId) {
    final msg = byId(messageId);
    if (msg == null || index < 0 || index >= msg.drafts.length) return;
    msg.drafts[index].savedBillId = billId;
    _touch();
    unawaited(_recordDraft(billId, msg.drafts[index].draft));
  }

  void discardDraft(int messageId, int index) {
    final msg = byId(messageId);
    if (msg == null || index < 0 || index >= msg.drafts.length) return;
    msg.drafts[index].discarded = true;
    _touch();
  }

  /// 撤销「不要了」。
  void restoreDraft(int messageId, int index) {
    final msg = byId(messageId);
    if (msg == null || index < 0 || index >= msg.drafts.length) return;
    msg.drafts[index].discarded = false;
    _touch();
  }

  /// 草稿被编辑后调用：重新查重并刷新界面。
  Future<void> draftEdited(int messageId, int index) async {
    final msg = byId(messageId);
    if (msg == null || index < 0 || index >= msg.drafts.length) return;
    await _checkDuplicate(msg.drafts[index].draft);
    _touch();
  }
}

final assistantProvider =
    NotifierProvider<AssistantController, List<AssistantMessage>>(
      AssistantController.new,
    );

/// 便于测试等待：当前是否有请求在进行。
bool assistantBusy(List<AssistantMessage> messages) =>
    messages.any((m) => m.status == AssistantMsgStatus.pending);
