import 'dart:async';

import '../core/services/screenshot_capture_service.dart';
import '../data/ledgers/ledger_contracts.dart';
import '../data/ledgers/ledger_providers.dart';
import '../p2p/conflict_fields.dart';
import '../p2p/p2p_contracts.dart';
import 'agent_actions.dart';
import 'assistant_api.dart';
import 'assistant_app.dart';

/// `app.run` 里要先确认的事：账本、冲突、截屏记账的触发页。
const Set<String> assistantSteps = {
  'ledger.create',
  'ledger.rename',
  'ledger.switch',
  'conflict.restore',
  'trigger.add',
  'trigger.remove',
  'samples.clear',
  'taken.clear',
};

/// 写法跟着 `app.get` 的结果一起给 AI，平时不占提示词。
const Map<String, String> assistantStepHow = {
  'sync': '都用 app.run，用户确认后才做：{"do":"ledger.create","name":"装修"} 新建只在这台手机上的账本并切过去'
      '（要和家人一起用的，打开「新建账本」）；{"do":"ledger.rename","ledger":"旧名","name":"新名"}；{"do":"ledger.switch","ledger":"…"}；'
      '{"do":"conflict.restore","id":1} 换回被盖掉的那一版',
  'capture': '都用 app.run，用户确认后才做：{"do":"trigger.add","page_id":1} 以后到这个页面就弹出悬浮球，taken_pages（用户自己截过的，优先从这里找）用 page_id，recent_pages 用 sample_id；{"do":"trigger.remove","rule_id":1} 删掉一条，trigger_pages（会弹）和 never_pages（用户说过不弹）里的都行；'
      '{"do":"samples.clear"} 清空最近打开的页面；{"do":"taken.clear"} 清空自己截过的页面。不用确认：{"do":"capture_tile"} 把「截屏记账」放进下拉快捷开关，没弹出来的页面也能马上截。'
      '想让某类页面不弹：在那类页面把悬浮球拖到屏幕底部两次，会问要不要以后都不弹。页面只有应用名和时间，拿不准是哪个就问用户，或打开「截屏记账」让用户自己挑。没有想要的页面时，先打开设置 capture_sampling，让用户去那个页面停一下再回来',
};

/// 切换账本前留一会儿，让这张卡先存成「已完成」。
const _switchDelay = Duration(milliseconds: 600);

int _number(Object? raw, String what) =>
    (raw is num ? raw.toInt() : int.tryParse('$raw')) ?? (throw AgentActionException('要给 $what'));

LocalLedger _ledger(LedgerManager manager, Object? raw) {
  final name = '${raw ?? ''}'.trim();
  final found = [for (final l in manager.ledgers) if (l.name == name) l];
  if (found.isEmpty) {
    throw AgentActionException('没有「$name」这本账，现在有：${[for (final l in manager.ledgers) l.name].join('、')}');
  }
  if (found.length > 1) throw AgentActionException('有 ${found.length} 本账都叫「$name」，请用户到「我的账本」里选');
  return found.single;
}

String _ledgerName(Object? raw) {
  final name = '${raw ?? ''}'.trim();
  if (name.isEmpty || name.length > 30) throw const AgentActionException('账本名要 1 到 30 个字');
  return name;
}

ConflictEntry _conflict(P2pLedgerService? p2p, Object? raw) {
  if (p2p == null) throw const AgentActionException('这本账没有用设备直连，没有冲突记录');
  final id = _number(raw, 'id');
  final entry = p2p.conflicts.where((c) => c.id == id).firstOrNull;
  if (entry == null) throw AgentActionException('没有 $id 这条冲突，先用 app.get 看 sync');
  if (entry.state == ConflictState.restored) throw const AgentActionException('这一条已经换回来了');
  return entry;
}

/// 截到过的页面叫什么。含屏幕上的文字，只显示在确认卡上，不发给 AI。
String captureSampleName(Map<String, dynamic> sample) {
  final title = '${sample['title'] ?? ''}'.trim();
  final words = [for (final a in sample['anchors'] is List ? sample['anchors'] as List : const []) '$a'];
  return [
    captureRuleApp(sample),
    if (title.isNotEmpty) title,
    if (words.isNotEmpty) words.take(3).join('、'),
  ].join(' · ');
}

extension AssistantSteps on AssistantApp {
  /// 分类、标签、成员的编号换成名字，给冲突记录用。
  Future<Map<String, String>> namesByUuid() async {
    final db = ref.read(ledgerManagerProvider).active.db;
    return {
      for (final c in await db.select(db.categories).get()) c.uuid: c.name,
      for (final t in await db.select(db.tags).get()) t.uuid: t.name,
      for (final m in await db.select(db.members).get()) m.uuid: m.name,
      for (final t in await db.select(db.itemTypes).get()) t.uuid: t.name,
    };
  }

  Future<AgentPreparedAction> prepareStep(AgentAction action, String what) async {
    final args = action.arguments;
    final manager = ref.read(ledgerManagerProvider);
    final capture = ref.read(screenshotCaptureServiceProvider);
    AgentPreparedAction card(
      String summary,
      String preview, {
      List<AgentDiffLine> diff = const [],
      Map<String, dynamic> data = const {},
      bool canUndo = false,
      String warning = '',
    }) => AgentPreparedAction(
      action: action,
      summary: summary,
      preview: preview,
      diff: diff,
      normalized: {'do': what, ...data},
      canUndo: canUndo,
      warning: warning,
    );

    switch (what) {
      case 'ledger.create':
        final name = _ledgerName(args['name']);
        return card(
          '新建账本「$name」',
          '只在这台手机上。建好后会切换过去，对话也换成那本账的；现在这本账不受影响。',
          data: {'name': name, 'leaves': true},
        );
      case 'ledger.rename':
        final ledger = args['ledger'] == null
            ? manager.ledgers.firstWhere((l) => l.localId == manager.current.localId)
            : _ledger(manager, args['ledger']);
        final name = _ledgerName(args['name']);
        if (name == ledger.name) throw const AgentActionException('名字没有变化');
        return card(
          '修改账本名称',
          ledger.mode == LedgerMode.local ? '' : '一起用这本账的人也会看到新名字。',
          diff: [AgentDiffLine('账本名', ledger.name, name)],
          data: {'id': ledger.localId, 'old': ledger.name, 'name': name},
          canUndo: true,
        );
      case 'ledger.switch':
        final ledger = _ledger(manager, args['ledger']);
        if (ledger.localId == manager.current.localId) throw AgentActionException('现在用的就是「${ledger.name}」');
        if (ledger.state != LedgerState.ready && ledger.state != LedgerState.archived) {
          throw AgentActionException('「${ledger.name}」还没弄好，请用户到「我的账本」里看看');
        }
        return card(
          '切换到「${ledger.name}」',
          '以后记账都记到那本，对话也换成那本账的。${ledger.writable ? '' : '那本账只能看，不能记。'}',
          data: {'id': ledger.localId, 'name': ledger.name, 'leaves': true},
        );
      case 'conflict.restore':
        final entry = _conflict(ref.read(p2pLedgerServiceProvider), args['id']);
        final names = await namesByUuid();
        return card(
          entry.keptDeleted ? '恢复「${conflictTitle(entry)}」' : '换回「${conflictTitle(entry)}」的另一版',
          entry.keptDeleted ? '这条已经被删除。恢复后会重新出现，并同步到其他设备。' : '整条记录会换成被盖掉的那一版，并同步到其他设备。',
          diff: [for (final f in conflictFields(entry, (id) => names[id]).fields) AgentDiffLine(f.label, f.kept, f.lost)],
          data: {'id': entry.id},
        );
      case 'trigger.add' when args['page_id'] != null:
        final id = _number(args['page_id'], 'page_id');
        final page = (await capture.getManualPages()).where((p) => p['id'] == id).firstOrNull;
        if (page == null) throw const AgentActionException('没有这个页面，先用 app.get 看 capture');
        if (page['state'] == 'auto') throw const AgentActionException('这类页面本来就会自动弹');
        if (page['state'] == 'thin') throw const AgentActionException('这个页面文字太少，认不出来，换一个');
        return card('添加触发页', '以后到这个页面会自动弹出悬浮球。', diff: [
          AgentDiffLine('页面', '', captureSampleName(page)),
        ], data: {'id': id, 'taken': true});
      case 'trigger.add':
        final id = _number(args['sample_id'], 'sample_id');
        final sample = (await capture.getPageSamples()).where((s) => s['id'] == id).firstOrNull;
        if (sample == null) throw const AgentActionException('没有这个页面，先用 app.get 看 capture');
        if (sample['inRules'] == true) throw const AgentActionException('这个页面已经是触发页了');
        final anchors = sample['anchors'];
        if ('${sample['activity'] ?? ''}'.isEmpty && (anchors is! List || anchors.isEmpty)) {
          throw const AgentActionException('这个页面没有能认出来的特征，换一个');
        }
        return card('添加触发页', '以后到这个页面会自动弹出悬浮球。', diff: [
          AgentDiffLine('页面', '', captureSampleName(sample)),
        ], data: {'id': id});
      case 'trigger.remove':
        final id = _number(args['rule_id'], 'rule_id');
        final rule = (await capture.getTriggerRules()).where((r) => r['id'] == id).firstOrNull;
        if (rule == null) throw const AgentActionException('没有这个触发页，先用 app.get 看 capture');
        final diff = [AgentDiffLine('页面', captureSampleName(rule), '删除')];
        if (rule['mute'] == true) return card('这类页面恢复弹出', '以后到这类页面又会弹出悬浮球。', diff: diff, data: {'id': id});
        return card('删除触发页', '以后到这个页面不再弹出悬浮球。', diff: diff, data: {'id': id}, warning: '删除后不能撤销，要重新采样再添加。');
      case 'taken.clear':
        final n = (await capture.getManualPages()).length;
        if (n == 0) throw const AgentActionException('没有记录，不用清空');
        return card('清空自己截过的页面', '删掉存在本机的 $n 条页面记录，已经设成自动弹的不受影响。', warning: '清空后不能恢复。');
      default:
        final n = (await capture.getPageSamples()).length;
        if (n == 0) throw const AgentActionException('没有记录，不用清空');
        return card('清空最近打开的页面', '删掉存在本机的 $n 条页面记录，已经设好的触发页不受影响。', warning: '清空后不能恢复。');
    }
  }

  Future<AgentExecution> executeStep(Map<String, dynamic> v) async {
    final manager = ref.read(ledgerManagerProvider);
    final capture = ref.read(screenshotCaptureServiceProvider);
    AgentExecution done(String text, [Map<String, dynamic> undo = const {}]) =>
        AgentExecution(cardSummary: text, observationSummary: text, undo: undo);
    // 切换以后这个对话页就关了，所以先把结果记好再切。
    void leave(String id) => Timer(_switchDelay, () => unawaited(manager.activate(id).catchError((Object _) {})));

    switch (v['do'] as String) {
      case 'ledger.create':
        final ledger = await manager.create(name: v['name'] as String, mode: LedgerMode.local);
        leave(ledger.localId);
        return done('已建好，正在打开「${ledger.name}」');
      case 'ledger.rename':
        final id = v['id'] as String;
        await manager.rename(id, v['name'] as String);
        return done('账本已改名为「${v['name']}」', {'action': 'app.run', 'id': id, 'old': v['old'], 'name': v['name']});
      case 'ledger.switch':
        final id = v['id'] as String;
        await manager.open(id); // 先确认打得开，打不开就留在这本。
        leave(id);
        return done('正在打开「${v['name']}」');
      case 'conflict.restore':
        final p2p = ref.read(p2pLedgerServiceProvider);
        final entry = _conflict(p2p, v['id']);
        await p2p!.restoreConflict(entry.id);
        return done(entry.keptDeleted ? '已恢复' : '已换回那一版');
      case 'trigger.add' when v['taken'] == true:
        if (!await capture.autoShowManualPage(v['id'] as int)) {
          throw const AgentActionException('没有加成功，请到「截屏记账」里试试');
        }
        return done('已设为触发页');
      case 'trigger.add':
        // 说过「不弹」的同一类页面会被换掉，所以只数会弹的。
        int count(List<Map<String, dynamic>> rules) => rules.where((r) => r['mute'] != true).length;
        final before = count(await capture.getTriggerRules());
        if (count(await capture.addTriggerRuleFromSample(v['id'] as int)) <= before) {
          throw const AgentActionException('没有加成功，请到「截屏记账」里试试');
        }
        return done('已设为触发页');
      case 'trigger.remove':
        await capture.removeTriggerRule(v['id'] as int);
        return done('已删除');
      case 'taken.clear':
        await capture.clearManualPages();
        return done('已清空');
      default:
        await capture.clearPageSamples();
        return done('已清空');
    }
  }

  /// 能撤销的只有改名；期间又改过名字的不动。
  Future<String> undoStep(Map<String, dynamic> undo) async {
    final manager = ref.read(ledgerManagerProvider);
    final id = undo['id'] as String;
    final now = manager.ledgers.where((l) => l.localId == id).firstOrNull;
    if (now == null) throw const AgentActionException('这本账已经不在这台手机上了');
    if (now.name != undo['name']) return '账本后来又改过名字，没有动';
    await manager.rename(id, undo['old'] as String);
    return '账本名改回「${undo['old']}」';
  }
}
