import 'package:drift/drift.dart' show BooleanExpressionOperators;

import '../core/router/app_router.dart';
import '../data/database/app_database.dart';
import 'agent_actions.dart';
import 'agent_config_actions.dart';
import 'agent_icon_actions.dart';
import 'agent_ledger_actions.dart';
import 'agent_look_actions.dart';
import 'agent_pending_actions.dart';
import 'assistant_api.dart';
import 'assistant_app.dart';
import 'assistant_pages.dart';

/// 和 App 本身有关的动作：看状态、改设置、立即执行、打开页面。
extension AgentAppActions on AgentActionExecutor {
  AssistantApp get _app => app ?? (throw const AgentActionException('现在不能改 App 设置'));

  Future<AgentObservation> runAppGet(AgentAction action) async {
    final raw = action.arguments['about'];
    final about = [for (final a in raw is List ? raw : [?raw]) '$a'.trim()];
    if (about.isEmpty) about.add('settings');
    final data = <String, dynamic>{};
    for (final a in about) {
      data[a] = switch (a) {
        'settings' => await _app.settings(),
        'sync' => await _app.sync(),
        'capture' => await _app.capture(),
        'backup' => await _app.backup(),
        'account' => await _app.account(),
        'look' => await _app.look(),
        'icons' => await icons(),
        'pending' => await pendingBills(),
        _ => throw AgentActionException('没有「$a」，about 只能是 settings、pending、look、icons、sync、capture、backup、account'),
      };
    }
    return AgentObservation(action: action.name, summary: 'App 现在的情况', data: data);
  }

  Future<AgentPreparedAction> prepareSettings(AgentAction action) async {
    final raw = action.arguments['changes'];
    if (raw is! List || raw.isEmpty) throw const AgentActionException('changes 必须是数组，至少一项');
    final diff = <AgentDiffLine>[];
    final changes = <Map<String, dynamic>>[];
    final notes = <String>[];
    var direct = true;
    var canUndo = true;
    for (final item in raw) {
      if (item is! Map) throw const AgentActionException('每一项要写成 {"key","value"}');
      final setting = assistantSetting(item['key']);
      if (setting.unavailable?.call(_app.ref) case final why?) throw AgentActionException(why);
      final value = setting.parse(item['value'], _app.ref);
      final now = await setting.read(_app.ref);
      if (now == value) throw AgentActionException('「${setting.name}」已经是「${AssistantSetting.show(value)}」了');
      if (!setting.direct) {
        direct = false;
        if (setting.note.isNotEmpty) notes.add('${setting.name}：${setting.note}');
      }
      // 自己填的地址这类改掉就回不来，先说清楚，不给「撤销」。
      if (setting.options(_app.ref) case final list? when !list.contains(now)) {
        canUndo = false;
        notes.add('「${setting.name}」原来是「$now」，改了以后要在设置里重新填');
      }
      diff.add(AgentDiffLine(setting.name, AssistantSetting.show(now), AssistantSetting.show(value)));
      changes.add({'key': setting.key, 'value': value, 'old': now});
    }
    return AgentPreparedAction(
      action: action,
      summary: changes.length == 1 ? '修改设置' : '修改设置（${changes.length} 项）',
      preview: notes.join('\n'),
      diff: diff,
      normalized: {'changes': changes},
      direct: direct && canUndo,
      canUndo: canUndo,
    );
  }

  Future<AgentExecution> executeSettings(AgentPreparedAction prep) async {
    final done = <Map<String, dynamic>>[];
    final notes = <String>[];
    for (final c in (prep.normalized['changes'] as List).cast<Map<String, dynamic>>()) {
      try {
        final note = await assistantSetting(c['key']).write(_app.ref, c['value'] as Object);
        if (note != null) notes.add(note);
        done.add(c);
      } catch (_) {
        // 有一项没成就都不改，免得用户以为全改好了。
        await _writeBack(done);
        rethrow;
      }
    }
    return AgentExecution(
      cardSummary: ['已改好', ...notes].join('。'),
      observationSummary: ['已改好', ...notes].join('。'),
      undo: {'action': 'settings.update', 'changes': done},
    );
  }

  Future<void> _writeBack(List<Map<String, dynamic>> changes) async {
    for (final c in changes.reversed) {
      final old = c['old'];
      // 原来是「自己填的」之类选不回去的值，跳过。
      final setting = assistantSetting(c['key']);
      if (old == null || (setting.options(_app.ref)?.contains(old) == false)) continue;
      await setting.write(_app.ref, old as Object);
    }
  }

  Future<String> undoSettings(Map<String, dynamic> undo) async {
    final changes = [for (final c in undo['changes'] as List) Map<String, dynamic>.from(c as Map)];
    final mine = <Map<String, dynamic>>[];
    for (final c in changes) {
      // 后来又手动改过的，不盖掉。
      if (await _app.value(assistantSetting(c['key'])) == c['value']) mine.add(c);
    }
    await _writeBack(mine);
    final kept = changes.length - mine.length;
    return kept == 0 ? '已改回原来的设置' : '已改回 ${mine.length} 项，$kept 项后来又改过，没有动';
  }

  Future<AgentPreparedAction> prepareTask(AgentAction action) async {
    final task = '${action.arguments['do'] ?? ''}'.trim();
    if (assistantSteps.contains(task)) return _app.prepareStep(action, task);
    if (assistantLooks.contains(task)) return _app.prepareLook(action, task);
    if (assistantPending.contains(task)) return preparePending(action, task);
    if (task == assistantIconTask) return prepareIcons(action);
    final name = assistantTasks[task];
    if (name == null) throw AgentActionException('do 只能是 ${[...assistantTasks.keys, ...assistantSteps, ...assistantLooks, ...assistantPending, assistantIconTask].join('、')}');
    return AgentPreparedAction(
      action: action,
      summary: name,
      preview: '',
      diff: const [],
      normalized: {'do': task},
      direct: true,
      canUndo: false,
    );
  }

  Future<AgentExecution> executeTask(AgentPreparedAction prep) async {
    if (assistantSteps.contains(prep.normalized['do'])) return _app.executeStep(prep.normalized);
    if (assistantLooks.contains(prep.normalized['do'])) return _app.executeLook(prep.normalized);
    if (assistantPending.contains(prep.normalized['do'])) return executePending(prep.normalized);
    if (prep.normalized['do'] == assistantIconTask) return executeIcons(_app, prep.normalized);
    final result = await _app.run(prep.normalized['do'] as String);
    return AgentExecution(cardSummary: result, observationSummary: result, undo: const {});
  }

  Future<String> undoTask(Map<String, dynamic> undo) => undo['pending'] != null
      ? undoPending(undo)
      : undo['look'] == null
      ? _app.undoStep(undo)
      : _app.undoLook(undo);

  /// 把页面名和条件变成地址；名字对不上就让 AI 重说。
  Future<AgentPreparedAction> preparePage(AgentAction action) async {
    final args = action.arguments;
    final page = '${args['page'] ?? ''}'.trim();
    final path = assistantPages[page];
    if (path == null) throw AgentActionException('没有「$page」页面，只能是：${assistantPages.keys.join('、')}');
    String text(String key) => '${args[key] ?? ''}'.trim();
    Never missing(String what, String name) => throw AgentActionException('找不到$what「$name」');

    Future<int?> member() async {
      final name = text('member');
      if (name.isEmpty) return null;
      final all = await (db.select(db.members)..where((m) => m.deletedAt.isNull())).get();
      return (all.where((m) => m.name == name).firstOrNull ?? missing('成员', name)).id;
    }

    Future<int?> tag() async {
      final name = text('tag');
      return name.isEmpty ? null : (await findTagByName(name) ?? missing('标签', name)).id;
    }

    Future<int?> account() async {
      final name = text('account');
      return name.isEmpty ? null : (await findAccountByName(name) ?? missing('账户', name)).id;
    }

    Future<Bill> bill(String key) async {
      final id = int.tryParse(text(key));
      final row = id == null
          ? null
          : await (db.select(db.bills)..where((b) => b.id.equals(id) & b.deletedAt.isNull())).getSingleOrNull();
      return row ?? (throw AgentActionException('$key 要写查到过的账单 id'));
    }

    var label = page;
    String location;
    switch (page) {
      case '统计':
        final month = text('month'), year = text('year');
        if (month.isNotEmpty && !RegExp(r'^\d{4}-(0[1-9]|1[0-2])$').hasMatch(month)) {
          throw const AgentActionException('month 写成 YYYY-MM');
        }
        if (year.isNotEmpty && !RegExp(r'^\d{4}$').hasMatch(year)) throw const AgentActionException('year 写成 YYYY');
        final memberId = await member(), tagId = await tag(), accountId = await account();
        location = Uri(
          path: path,
          queryParameters: {
            if (month.isNotEmpty) 'month': month else if (year.isNotEmpty) 'year': year,
            if (text('kind') == 'income') 'kind': 'income',
            if (memberId != null) 'member': '$memberId',
            if (tagId != null) 'tag': '$tagId',
            if (accountId != null) 'account': '$accountId',
          },
        ).toString();
        label = [
          page,
          if (month.isNotEmpty) month else if (year.isNotEmpty) '$year 年',
          if (text('kind') == 'income') '收入',
          for (final k in ['member', 'tag', 'account'])
            if (text(k).isNotEmpty) text(k),
        ].join(' · ');
      case '搜索':
        final keyword = text('keyword');
        location = Uri(path: path, queryParameters: {if (keyword.isNotEmpty) 'q': keyword}).toString();
        if (keyword.isNotEmpty) label = '搜索「$keyword」';
      case '分类':
        location = AppRoutes.settingsCategoriesPath(kind: text('kind') == 'income' ? 'income' : 'expense');
      case '账户':
        final id = await account();
        location = id == null ? path : AppRoutes.accountDetailPath(id);
        if (id != null) label = '账户「${text('account')}」';
      case '标签':
        final id = await tag();
        location = id == null ? path : AppRoutes.tagDetailPath(id);
        if (id != null) label = '标签「${text('tag')}」';
      case '物品':
        final name = text('item');
        location = path;
        if (name.isNotEmpty) {
          final item = (await (db.select(db.items)..where((i) => i.deletedAt.isNull())).get())
              .where((i) => i.name == name)
              .firstOrNull;
          location = AppRoutes.itemDetailPath((item ?? missing('物品', name)).id);
          label = '物品「$name」';
        }
      case '账单':
        final found = await bill('bill_id');
        location = AppRoutes.billDetailPath(found.id);
        label = found.title.isEmpty ? '这笔账单' : '「${found.title}」这笔账单';
      case '记一笔' when text('copy').isNotEmpty:
        final found = await bill('copy');
        location = AppRoutes.billCopyPath(found.id);
        label = found.title.isEmpty ? '记一笔，照原来那笔填好' : '记一笔，照「${found.title}」填好';
      default:
        location = path;
    }
    return AgentPreparedAction(
      action: action,
      summary: '打开$label',
      preview: '',
      diff: const [],
      normalized: const {},
      direct: true,
      canUndo: false,
      location: location,
    );
  }
}
