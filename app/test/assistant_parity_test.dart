import 'dart:io';

import 'package:chengtuan_ledger/ai/agent_actions.dart';
import 'package:chengtuan_ledger/ai/agent_ledger_actions.dart';
import 'package:chengtuan_ledger/ai/agent_icon_actions.dart';
import 'package:chengtuan_ledger/ai/agent_look_actions.dart';
import 'package:chengtuan_ledger/ai/agent_pending_actions.dart';
import 'package:chengtuan_ledger/ai/assistant_api.dart';
import 'package:chengtuan_ledger/ai/assistant_app.dart';
import 'package:chengtuan_ledger/ai/assistant_pages.dart';
import 'package:flutter_test/flutter_test.dart';

/// 核心要点：AI 助手能做的事、能改的设置，要大于人手动操作。
///
/// 扫描界面里所有会改数据、改设置的调用，每一个都要在下面说清楚助手怎么做到。
/// 新功能加了按钮却没想过助手，这里就不通过。

/// 助手直接能做。值的写法：动作名、`config:` 加 do、`setting:` 加 key、`app.run:` 加 do。
const _byAssistant = {
  // 账单
  'createBill': 'bill.create',
  'updateBill': 'bill.update',
  'updateTexts': 'bill.update',
  'batchDeleteBills': 'bill.delete',
  'batchAddTags': 'bill.batch_update',
  'batchRemoveTags': 'bill.batch_update',
  'batchSetAccount': 'bill.batch_update',
  'batchSetCategory': 'bill.batch_update',
  'batchSetMember': 'bill.batch_update',
  'batchSetReimbursement': 'bill.batch_update',
  // 不计入收支、主从账单、从回收站放回：config.update 里 bill. 开头的几样，写法在 config.get 的 bills 里。
  'setExcluded': 'config:bill.exclude',
  'linkSubBills': 'config:bill.link',
  'unlinkSubBills': 'config:bill.unlink',
  'restoreBills': 'config:bill.restore',
  // 待核对的不要了：进回收站留三天。
  'discard': 'app.run:pending.drop',
  'updateReimbursement': 'reimburse.update',
  'addRefund': 'refund.create',
  'updateRefund': 'refund.update',
  'softDeleteRefund': 'refund.delete',
  'removeAttachment': 'bill.images',
  'reorderAttachments': 'bill.images',
  // 分类、标签、账户、预算、周期
  'createCategory': 'config:category.add',
  'updateCategory': 'config:category.rename',
  'deleteCategoryTree': 'config:category.delete',
  'reorderSiblings': 'config:category.sort',
  'setSortOrder': 'config:category.sort',
  'createTag': 'config:tag.add',
  'renameTag': 'config:tag.rename',
  'reparentTag': 'config:tag.move',
  'deleteTag': 'config:tag.delete',
  'createAccount': 'config:account.add',
  'updateAccount': 'config:account.update',
  'setArchived': 'config:account.update',
  'migrateAccount': 'config:account.delete',
  'reorderAccounts': 'config:account.sort',
  'createBudget': 'budget.set',
  'updateBudget': 'budget.set',
  'deleteBudget': 'config:budget.delete',
  'createRule': 'config:recurring.add',
  'updateRule': 'config:recurring.update',
  'setRuleEnabled': 'config:recurring.pause',
  'softDeleteRule': 'config:recurring.delete',
  // 存钱、物品
  'createGoal': 'config:savings.add',
  'updateGoal': 'config:savings.update',
  'deleteGoal': 'config:savings.delete',
  'addEntry': 'config:savings.deposit',
  // 时光
  'createMoment': 'config:moment.add',
  'updateMoment': 'config:moment.update',
  'deleteMoment': 'config:moment.delete',
  'createEvent': 'config:event.add',
  'renameEvent': 'config:event.rename',
  'deleteEvent': 'config:event.delete',
  'attach': 'config:event.attach',
  'detach': 'config:event.detach',
  'deleteEntry': 'config:savings.entry_delete',
  'createItem': 'config:item.add',
  'updateItem': 'config:item.update',
  'deleteItem': 'config:item.delete',
  'addBuy': 'config:item.buy',
  'addUse': 'config:item.use',
  'createType': 'config:item_type.add',
  'renameType': 'config:item_type.rename',
  'deleteType': 'config:item_type.delete',
  'reorderTypes': 'config:item_type.sort',
  // AI 习惯
  'saveRule': 'memory.add',
  'deleteRule': 'memory.remove',
  'deleteMemory': 'memory.remove',
  'saveProfile': 'prompt.set',
  'savePrivateWords': 'config:word.add',
  'runNow': 'app.run:reflect',
  // 设置
  'setTheme': 'setting:theme',
  'setFollowSystem': 'setting:theme_follow_system',
  'saveMine': 'app.run:theme.create',
  'setLauncherIcon': 'app.run:app.icon',
  'setLayout': 'app.run:look.reset',
  'setBubbleLook': 'app.run:look.reset',
  'deleteMine': 'app.run:theme.delete',
  'setCaptureEnabled': 'setting:capture_enabled',
  'setOcrOnly': 'setting:capture_ocr_only',
  'setAlwaysShow': 'setting:capture_always_show',
  'setAutoHideSeconds': 'setting:capture_auto_hide',
  'setByDefault': 'setting:trash_originals',
  'setShotsByDefault': 'setting:trash_system_shots',
  'updateSettings': 'setting:p2p_keep_alive',
  'renameThisDevice': 'setting:device_name',
  'removeTriggerRule': 'app.run:trigger.remove',
  'setShotWatch': 'setting:capture_system_shots',
  'autoShowManualPage': 'app.run:trigger.add',
  'clearManualPages': 'app.run:taken.clear',
  'addCaptureTile': 'app.run:capture_tile',
  // 同步和账本
  'syncNow': 'app.run:sync',
  'check': 'app.run:check_update',
  'download': 'app.run:update_app',
  'setAuto': 'setting:auto_check_update',
  'rename': 'app.run:ledger.rename',
  'activate': 'app.run:ledger.switch',
  'restoreConflict': 'app.run:conflict.restore',
};

/// 同名方法在界面里有好几种用法，按出现的文件分开说；空的表示不是给用户的操作。
const _byFile = {
  // 旧版交接的预览、缓存读取和完成标记都是内部步骤。pending 是页面构造函数。
  'preview': {'legacy_import_page.dart': ''},
  'takeFile': {'legacy_import_page.dart': ''},
  'setBool': {'legacy_import_page.dart': '', 'handoff_page.dart': ''},
  'status': {'handoff_page.dart': ''},
  'discardCancelledHandoff': {'handoff_page.dart': ''},
  'previewHandoff': {'handoff_page.dart': ''},
  // 旧包移交后的独立启动页，那里没有助手；文件存到哪也要人来选。
  'books': {'handoff_page.dart': ''},
  'export': {'handoff_page.dart': ''},
  'pending': {'home_page.dart': '', 'ai_import_page.dart': ''},
  // 首页多选合并已经记下的账单；核对清单里合并的是还没记下的草稿，助手用 pending.merge。
  'merge': {
    'batch_more_actions.dart': 'config:bill.merge',
    'bill_review_page.dart': 'app.run:pending.merge',
    // 其余几处是把几个监听合在一起、把文字样式叠起来。
    'settings_page.dart': '',
    'new_ledger_page.dart': '',
    'ledger_entries.dart': '',
    'sync_mode_page.dart': '',
    'journal_widgets.dart': '',
    'diagnostics_page.dart': '',
  },
  // 生理期是私人健康记录，只由本人填写；助手只管把页面打开，内容不经过它。
  'setString': {'period_store.dart': 'page:生理期'},
  'create': {
    'new_ledger_page.dart': 'app.run:ledger.create',
    // 其他几处是建临时文件夹、建网络连接。
    'backup_settings_page.dart': '',
    'account_page.dart': '',
    'cloud_backup_page.dart': '',
    'ai_advanced_settings_page.dart': '',
    'migration_page.dart': '',
  },
  'setEnabled': {
    'ai_settings_page.dart': 'setting:ai_daily_reflect',
    'cloud_backup_page.dart': 'setting:cloud_backup',
  },
  'run': {'cloud_backup_page.dart': 'app.run:cloud_backup', 'ledger_import_page.dart': 'page:并入账本'},
  // 贴纸抠得对不对、边多粗要人看着图改，没有助手能替的。
  'save': {'moment_editor.dart': '', 'photo_sticker.dart': '', 'bill_review_page.dart': 'app.run:pending.save', 'background_capture.dart': 'app.run:pending.save', 'ai_advanced_settings_page.dart': 'setting:ai_channel'},
};

/// 最后一步要人来做：助手打开页面，说清点哪里。值是页面名和原因。
const _byHuman = {
  'shareCaptureLog': ('截屏记账', '发给谁要人选'),
  'clearCaptureLog': ('截屏记账', '查团子为什么没弹用的运行记录，留不留由人定'),
  'install': ('版本更新', '装不装由系统问用户'),
  'addAttachments': ('账单', '图片要人选'),
  'setImages': ('首页', '图片要人选，从「待核对」里点开那一笔'),
  'importBytes': ('账单', '图片要人选'),
  'importFile': ('备份恢复', '备份文件要人选，恢复会覆盖数据'),
  'exportTo': ('备份恢复', '存到哪里要人选'),
  'publish': ('我的', '在旧版过渡页亲自选择暂停记账并准备快照'),
  'cancelHandoff': ('我的', '只能由用户在旧版取消交接'),
  'openNew': ('我的', '打开独立新版接管账本'),
  'openOld': ('我的', '打开旧版过渡页确认交接'),
  'acceptHandoff': ('我的', '用户在从旧版导入页面确认接管，旧版将停止记账'),
  'resumeHandoff': ('账本设置', '核对原账号并确认发送尚未同步的修改'),
  'releaseHandoff': ('账本设置', '接不回原来的同步时改成仅本机，之后不能再接回同一本'),
  'sendMigration': ('我的', '迁移数据由用户自己打包、自己交给新版'),
  'openOldApp': ('我的', '从旧版导入需要用户打开另一个应用，选择交接方式'),
  'pickBackupFile': ('我的', '迁移文件含私人设置，文件由用户自己选择'),
  'restore': ('我的', '用户先核对要新增的账本和缺图提示，再亲自确认导入'),
  'openNewApp': ('版本更新', '打开刚装好的独立新版'),
  'signIn': ('账号', '密码不经过 AI'),
  'register': ('账号', '密码不经过 AI'),
  'signOut': ('账号', '会停掉同步'),
  'deleteAccount': ('账号', '注销账号找不回来'),
  'changePassword': ('密码和设备', '密码不经过 AI'),
  'deleteLocal': ('账本设置', '删除账本找不回来'),
  'remove': ('我的账本', '退出和从服务器删除找不回来'),
  'join': ('扫码加入', '要扫码、输入邀请码'),
  'open': ('我的账本', '把别处的账本下载到这台手机'),
  'upload': ('同步方式', '换同步方式影响家人'),
  'shareCurrentLedger': ('账本设置', '邀请码只给人看'),
  'convert': ('同步方式', '换同步方式影响家人'),
  'abandon': ('同步方式', '换同步方式中途取消'),
  'claim': ('账本设置', '家人换了同步方式后跟过去，会自动弹出'),
  'invite': ('添加设备', '要当面扫码核对'),
  'approve': ('添加设备', '要当面核对数字'),
  'reject': ('添加设备', '要当面核对数字'),
  'removeDevice': ('设备', '移除后那台手机不能再同步'),
  'requestNotification': ('设备直连设置', '系统权限要人点'),
  'openBatterySettings': ('设备直连设置', '系统权限要人点'),
  'openAccessibilitySettings': ('截屏记账', '系统权限要人点'),
  'openOverlaySettings': ('截屏记账', '系统权限要人点'),
  'openAppDetailsSettings': ('截屏记账', '系统权限要人点'),
  'askSilentTrash': ('截屏记账', '系统权限要人点'),
  'saveConfig': ('网盘自动备份', '网盘密码不经过 AI'),
  'checkWritable': ('网盘自动备份', '网盘密码不经过 AI'),
  'checkKey': ('网盘自动备份', '备份密钥不经过 AI'),
  'downloadSnapshot': ('网盘自动备份', '恢复会覆盖数据'),
  'restoreImages': ('网盘自动备份', '恢复会覆盖数据'),
  'saveIconPng': ('分类', '自己上传的图标要人选图'),
  'restoreTrashed': ('回收站', '不要了的识别连着截图，只在这部手机上，放不放回去由本人点'),
};

/// 不是「能做的事」：界面自己的状态、撤销上一步、跟着别的操作一起发生的。
const _notActions = {
  'dispose', // 页面销毁和释放交接预览临时文件
  // 对话和识别自己的界面
  'confirmAction', 'undoAction', 'retry', 'saveDraft', 'draftEdited', 'pickActionBills',
  'pickIcons',
  'refreshAction', 'syncWithStorage', 'recognizeText', 'propose', 'setCategory', 'take', 'pick',
  'pickFromCamera', 'pickMultiple', 'consumePendingCapture', 'allow',
  // 存完时光、打开照片大图时自动在本机看照片，不用人点
  'analyze',
  // 照片编辑页里的预览，点「完成」、再保存整条时光才算数
  'cutout', 'drawSticker', 'apply', 'value',
  // 悬浮团子和 App 之间传话
  'takeOpenCapture', 'returnToPreviousApp', 'reportCapture', 'takeConfirmCapture', 'answerConfirm',
  // 悬浮卡片上记下以后，把截图留到下次打开 App 再移走。
  'later', 'flushLater',
  // 撤销刚做的
  'restoreAttachment', 'restoreDeletions', 'setMainUuids', 'undo',
  // 保存前只比较表单打开时的记录。
  'checkEditSource',
  // 打开「系统截图后问我」、头一次删截图时顺带问的那一句
  'offerSilent',
  // 记完账顺带学的、看过就算的
  'markNoticesRead', 'markUpdateSeen', 'skipNewer',
  'learnFromSavedBillId', 'record', 'markConflictsSeen',
  // 启动、等待、只是看，或和集合操作同名
  'add', 'bill',
  'init', 'visit', 'cancel', 'close', 'delete', 'push', 'refresh', 'leave', 'start', 'send', 'watch',
  'ensureOriginal', 'fetchOriginal', 'writeFile', 'plan', 'following', 'setState', 'openUrl', 'saveImageToAlbum',
  'complete', 'inspect', 'setInt', 'saveFileFromPath',
};

/// 助手后来才补的：手动能做，助手也能做，但用的是另一条路。
const _otherWay = {
  'setMemoryCategory': ('memory.add', '改「记住的店」的分类：直接教一条规则，规则优先'),
  'clear': ('page:我的', '清空对话和演示数据，会成批删除'),
};

final _reads = RegExp(r'^(get|is|has|can|list|count|read|load|find|exists|existing|privateWords|enabled|refundable|stored|snapshots$|ledgers$|devices$|serverPlan$|recentLogs$|_)');

final _verb = RegExp(
  r'^(add|batch|create|update|delete|remove|set|save|open|request|sync|sign|clear|restore|rename|reorder|migrate|download|install|skip|cancel)([A-Z]|$)',
);

void main() {
  final declared = <String>{};
  for (final f in Directory('lib').listSync(recursive: true).whereType<File>()) {
    if (!f.path.endsWith('.dart') || f.path.endsWith('.g.dart') || f.path.startsWith('lib/features/')) continue;
    for (final m in RegExp(r'^\s+(?:static )?(?:Future|Stream)<.*?>\s+(\w+)\(', multiLine: true).allMatches(f.readAsStringSync())) {
      declared.add(m[1]!);
    }
  }
  final calls = <String, Set<String>>{};
  for (final f in Directory('lib/features').listSync(recursive: true).whereType<File>()) {
    if (!f.path.endsWith('.dart')) continue;
    // 直接调用 `x.foo(`，或者当回调传 `onTap: x.openFoo`；后一种只认动词开头的，免得和字段重名。
    for (final m in RegExp(r'\.(\w+)(\(|(?=[),;]))').allMatches(f.readAsStringSync())) {
      if (!declared.contains(m[1]) || (m[2]!.isEmpty && !_verb.hasMatch(m[1]!))) continue;
      calls.putIfAbsent(m[1]!, () => {}).add(f.uri.pathSegments.last);
    }
  }

  test('界面上每个会改东西的操作，都说清了助手怎么做', () {
    expect(calls.length, greaterThan(120), reason: '扫描要真的扫到东西');
    final known = {
      ..._byAssistant.keys,
      ..._byFile.keys,
      ..._byHuman.keys,
      ..._otherWay.keys,
      ..._notActions,
    };
    final missing = {
      for (final e in calls.entries)
        if (!_reads.hasMatch(e.key) && !e.key.startsWith('watch') && !known.contains(e.key)) e.key: e.value,
    };
    expect(
      missing,
      isEmpty,
      reason: '界面里多了会改东西的操作。先想好助手怎么做到，再登记到这个文件：'
          '能做就加动作或设置；最后一步必须人来点的，写清打开哪个页面和原因。',
    );
  });

  test('登记的都还在用，指到的动作、设置、页面都真的有', () {
    final all = [..._byAssistant.keys, ..._byFile.keys, ..._byHuman.keys, ..._otherWay.keys, ..._notActions];
    expect(all.toSet(), hasLength(all.length), reason: '同一个方法登记了两次');
    expect([for (final k in all) if (!calls.containsKey(k)) k], isEmpty, reason: '界面已经不用了，删掉登记');
    expect([
      for (final e in _byFile.entries)
        for (final f in {...e.value.keys, ...calls[e.key]!})
          if (!calls[e.key]!.contains(f) || !e.value.containsKey(f)) '${e.key} 在 $f',
    ], isEmpty, reason: '同名的方法要按文件说清楚');

    final configDos = File('lib/ai/agent_config_actions.dart').readAsStringSync() +
        File('lib/ai/agent_config_more.dart').readAsStringSync() +
        File('lib/ai/agent_config_bills.dart').readAsStringSync();
    bool exists(String how) => switch (how.split(':')) {
      ['config', final what] => configDos.contains("case '$what':"),
      ['setting', final key] => assistantSettings.any((s) => s.key == key),
      ['app.run', final what] => assistantTasks.containsKey(what) || assistantSteps.contains(what) || assistantLooks.contains(what) || assistantPending.contains(what) || what == assistantIconTask,
      ['page', final name] => assistantPages.containsKey(name),
      [final name] => isAllowedAgentAction(name),
      _ => false,
    };
    final hows = [
      ..._byAssistant.values,
      for (final m in _byFile.values) ...m.values.where((v) => v.isNotEmpty),
      for (final v in _otherWay.values) v.$1,
      for (final v in _byHuman.values) 'page:${v.$1}',
    ];
    expect([for (final h in hows) if (!exists(h)) h], isEmpty);
  });

  test('改样子的每一种写法，都跟着 app.get 告诉了 AI', () {
    expect([for (final d in assistantLooks) if (!assistantLookHow.contains('"do":"$d"')) d], isEmpty);
  });

  test('处理待核对的每一种写法，都跟着 app.get 告诉了 AI', () {
    expect([for (final d in assistantPending) if (!assistantPendingHow.contains('"do":"$d"')) d], isEmpty);
  });

  test('config.update 支持的每一种改动，都在提示词或写法说明里告诉了 AI', () async {
    // 只写了代码、没告诉 AI，等于没有。
    final code = File('lib/ai/agent_config_actions.dart').readAsStringSync() +
        File('lib/ai/agent_config_more.dart').readAsStringSync() +
        File('lib/ai/agent_config_bills.dart').readAsStringSync();
    final dos = {
      for (final m in RegExp(r"'((?:category|tag|account|budget|recurring|savings|item|item_type|word)\.\w+)'").allMatches(code))
        m[1]!,
    };
    expect(dos.length, greaterThan(35));
    final told = File('lib/ai/brain/system_prompts.dart').readAsStringSync() + code;
    dos.remove('item.rename'); // 以前的写法，现在 item.update 也能改名
    expect([for (final d in dos) if (!told.contains('"do":"$d"') && !told.contains('用 $d')) d], isEmpty);
    expect(const AgentActionException('x').toString(), isNotEmpty);
  });
}
