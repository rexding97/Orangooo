import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/services/app_news.dart';
import '../core/services/gallery_service.dart';
import '../core/services/screenshot_capture_service.dart';
import '../core/theme/app_themes.dart';
import '../core/theme/theme_controller.dart';
import '../data/cloud_backup/cloud_backup_controller.dart';
import '../data/ledgers/ledger_contracts.dart';
import '../data/ledgers/ledger_providers.dart';
import '../data/providers.dart';
import '../p2p/conflict_fields.dart';
import '../p2p/p2p_contracts.dart';
import '../sync/sync_backend.dart';
import '../sync/sync_providers.dart';
import 'agent_actions.dart';
import 'agent_ledger_actions.dart';
import 'ai_channel.dart';
import 'ai_import_models.dart';
import 'ai_preferences.dart';
import 'ai_reflection.dart';
import 'ai_trial.dart';

/// 助手能看、能改的一项设置。界面上加了新设置，也要加到 [assistantSettings]。
class AssistantSetting {
  const AssistantSetting(
    this.key,
    this.name, {
    required this.read,
    required this.write,
    this.choices,
    this.choicesNow,
    this.maxLength = 0,
    this.direct = false,
    this.note = '',
    this.unavailable,
  });

  final String key;
  final String name;

  /// 能选的值，写给人看的那种说法；空表示是开关（[maxLength] 大于 0 时是文字）。
  final List<String>? choices;

  /// 能选的值会变时用它，例如自己配的主题。
  final List<String> Function(Ref ref)? choicesNow;
  final int maxLength;

  /// true：改错了点一下就能改回，不用先确认。
  final bool direct;

  /// 告诉 AI 和用户这一项管什么。
  final String note;

  /// 现在不能改的原因；能改时返回空。
  final String? Function(Ref ref)? unavailable;
  final Future<Object> Function(Ref ref) read;

  /// 返回的话会接在结果后面，例如还差哪一步。
  final Future<String?> Function(Ref ref, Object value) write;

  List<String>? options(Ref ref) => choicesNow?.call(ref) ?? choices;

  /// 把 AI 给的值变成 true / false、[choices] 里的一个或一段文字。
  Object parse(Object? raw, Ref ref) {
    final text = '${raw ?? ''}'.trim();
    if (options(ref) case final list?) {
      for (final c in list) {
        if (c == text) return c;
      }
      throw AgentActionException('「$name」只能选：${list.join('、')}');
    }
    if (maxLength > 0) {
      if (text.isEmpty || text.length > maxLength) {
        throw AgentActionException('「$name」要写 1 到 $maxLength 个字');
      }
      return text;
    }
    if (raw is bool) return raw;
    if (text == 'true') return true;
    if (text == 'false') return false;
    throw AgentActionException('「$name」只能是 true 或 false');
  }

  static String show(Object value) => value == true ? '开' : (value == false ? '关' : '$value');
}

const _hideSeconds = {5: '5 秒', 10: '10 秒', 15: '15 秒', 30: '30 秒', 60: '60 秒', 0: '不隐藏'};

String? _needCapture(Ref ref) =>
    ref.read(screenshotCaptureServiceProvider).isSupported ? null : '截屏记账只有安卓手机能用';

Future<String?> _capture(Future<bool> change, Object value) async =>
    await change == value ? null : throw const AgentActionException('手机没有改成，请到「截屏记账」里试试');

({AiPreferencesRepository repo, String owner}) _habits(Ref ref) => (
  repo: AiPreferencesRepository(ref.read(appDatabaseProvider)),
  owner: ref.read(ledgerIdentityProvider).ownerKey,
);

Future<AiProfileData> _profile(Ref ref) async {
  final (:repo, :owner) = _habits(ref);
  final ledger = await ref.read(ledgerRepositoryProvider).getDefaultLedger();
  return repo.readProfile(ledgerId: ledger.id, owner: owner);
}

Future<String?> _saveProfile(Ref ref, AiProfileData Function(AiProfileData) change) async {
  final (:repo, :owner) = _habits(ref);
  final ledger = await ref.read(ledgerRepositoryProvider).getDefaultLedger();
  final now = await repo.readProfile(ledgerId: ledger.id, owner: owner);
  await repo.saveProfile(ledgerId: ledger.id, owner: owner, data: change(now));
  return null;
}

Future<String?> _saveP2p(Ref ref, P2pSettings Function(P2pSettings) change) async {
  final node = ref.read(p2pNodeServiceProvider);
  await node.updateSettings(change(node.settings));
  return null;
}

String _signalName(P2pSettings s) => s.signalUrl.isEmpty ? '不用' : (s.builtInSignal ? '作者的' : '自己填的');

/// 助手能改的设置。每次由手机现查现发，不写在提示词里。
final List<AssistantSetting> assistantSettings = [
  AssistantSetting(
    'theme',
    '主题',
    direct: true,
    choicesNow: (ref) => [
      for (final t in appThemes) t.name,
      for (final t in ref.read(themeControllerProvider).mine) t.name,
    ],
    note: '想要这里没有的颜色，看 app.get 的 look，可以配一套新的',
    read: (ref) async => ref.read(themeControllerProvider).spec.name,
    write: (ref, v) async {
      final id =
          appThemes.where((t) => t.name == v).firstOrNull?.id ??
          ref.read(themeControllerProvider).mine.firstWhere((t) => t.name == v).id;
      await ref.read(themeControllerProvider.notifier).setTheme(id);
      return ref.read(themeControllerProvider).followSystem ? '现在跟随系统深色，系统是深色时看不出变化' : null;
    },
  ),
  AssistantSetting(
    'theme_follow_system',
    '跟随系统深色模式',
    direct: true,
    read: (ref) async => ref.read(themeControllerProvider).followSystem,
    write: (ref, v) async {
      await ref.read(themeControllerProvider.notifier).setFollowSystem(v as bool);
      return null;
    },
  ),
  AssistantSetting(
    'capture_enabled',
    '截屏记账',
    note: '在微信、支付宝等应用的账单页显示悬浮球，点一下截图记账',
    unavailable: _needCapture,
    read: (ref) => ref.read(screenshotCaptureServiceProvider).isCaptureEnabled(),
    write: (ref, v) async {
      final service = ref.read(screenshotCaptureServiceProvider);
      await _capture(service.setCaptureEnabled(v as bool), v);
      return v && !await service.isAccessibilityEnabled() ? '还要在系统设置里打开无障碍权限才会出现悬浮球' : null;
    },
  ),
  AssistantSetting(
    'capture_ocr_only',
    '截屏记账只用本机认字',
    note: '开：不读其他应用页面上的文字，只看截图；关：读页面文字来判断是不是账单页，更快',
    unavailable: _needCapture,
    read: (ref) => ref.read(screenshotCaptureServiceProvider).isOcrOnly(),
    write: (ref, v) => _capture(ref.read(screenshotCaptureServiceProvider).setOcrOnly(v as bool), v),
  ),
  AssistantSetting(
    'capture_always_show',
    '悬浮球一直显示',
    direct: true,
    note: '开：在支持的应用里一直显示；关：只在账单页出现',
    unavailable: _needCapture,
    read: (ref) => ref.read(screenshotCaptureServiceProvider).isAlwaysShow(),
    write: (ref, v) => _capture(ref.read(screenshotCaptureServiceProvider).setAlwaysShow(v as bool), v),
  ),
  AssistantSetting(
    'capture_auto_hide',
    '悬浮球多久没点就隐藏',
    direct: true,
    choices: [..._hideSeconds.values],
    unavailable: _needCapture,
    read: (ref) async {
      final s = await ref.read(screenshotCaptureServiceProvider).getAutoHideSeconds();
      return _hideSeconds[s] ?? '$s 秒';
    },
    write: (ref, v) async {
      final s = _hideSeconds.entries.firstWhere((e) => e.value == v).key;
      final done = await ref.read(screenshotCaptureServiceProvider).setAutoHideSeconds(s);
      if (done != s) throw const AgentActionException('手机没有改成，请到「截屏记账」里试试');
      return null;
    },
  ),
  AssistantSetting(
    'capture_system_shots',
    '系统截图后问我要不要记',
    note: '开：平时怎么截图都行，截完团子会问要不要记，长截图也可以；要「所有照片」权限，系统会弹窗问用户。支付、购物类应用里都问，别的应用先在手机上认字，像账单才问',
    unavailable: _needCapture,
    read: (ref) async => (await ref.read(screenshotCaptureServiceProvider).getShotWatch()).on,
    write: (ref, v) async {
      final now = await ref.read(screenshotCaptureServiceProvider).setShotWatch(v as bool);
      if (now.on != v) throw AgentActionException(v ? now.problem : '手机没有改成，请到「截屏记账」里试试');
      return v && !await ref.read(screenshotCaptureServiceProvider).isCaptureEnabled() ? '还要打开「截屏记账」才会问' : null;
    },
  ),
  AssistantSetting(
    'capture_sampling',
    '记录最近打开的页面',
    note: '用来挑选悬浮球的触发页，会把支持的应用里打开过的页面文字存在本机',
    unavailable: _needCapture,
    read: (ref) => ref.read(screenshotCaptureServiceProvider).isSamplingEnabled(),
    write: (ref, v) => _capture(ref.read(screenshotCaptureServiceProvider).setSamplingEnabled(v as bool), v),
  ),
  AssistantSetting(
    'auto_check_update',
    '自动检查更新和公告',
    direct: true,
    note: '打开 App 时到官网看有没有新版本和公告，一天最多一次',
    read: (ref) async => ref.read(appNewsProvider).auto,
    write: (ref, v) async {
      await ref.read(appNewsProvider).setAuto(v as bool);
      return null;
    },
  ),
  AssistantSetting(
    'trash_originals',
    '存好后把相册原图移到回收站',
    direct: true,
    note: '从相册选的、分享进来的图，确认页上默认勾好；系统每次还会再问一次。系统截图另看 trash_system_shots',
    unavailable: _needCapture,
    read: (ref) async => TrashOriginals.byDefault(ref.read(sharedPreferencesProvider)),
    write: (ref, v) async {
      if (v == true && !await ref.read(galleryServiceProvider).canTrash()) {
        throw const AgentActionException('要安卓 11 或更新的手机才行');
      }
      await TrashOriginals.setByDefault(ref.read(sharedPreferencesProvider), v as bool);
      return null;
    },
  ),
  AssistantSetting(
    'trash_system_shots',
    '用系统截图记好后删掉截图',
    direct: true,
    note: '本来就开着：确认页上默认勾好，记下后移到相册回收站，系统会再问一次；关掉就默认不勾',
    unavailable: _needCapture,
    read: (ref) async => TrashOriginals.shotsByDefault(ref.read(sharedPreferencesProvider)),
    write: (ref, v) async {
      await TrashOriginals.setShotsByDefault(ref.read(sharedPreferencesProvider), v as bool);
      return null;
    },
  ),
  AssistantSetting(
    'ai_note_level',
    '备注写多细',
    direct: true,
    choices: [for (final l in aiLevels) aiLevelLabel(l)],
    note: '截图记账时 AI 写备注的详细程度',
    read: (ref) async => aiLevelLabel((await _profile(ref)).level),
    write: (ref, v) => _saveProfile(
      ref,
      (p) => p.copyWith(level: aiLevels.firstWhere((l) => aiLevelLabel(l) == v)),
    ),
  ),
  AssistantSetting(
    'ai_use_memory',
    '参考以前的账',
    direct: true,
    note: '识别时带上记住的店和几笔相似的旧账',
    read: (ref) async => (await _profile(ref)).memoryOn,
    write: (ref, v) => _saveProfile(ref, (p) => p.copyWith(memoryOn: v as bool)),
  ),
  AssistantSetting(
    'ai_daily_reflect',
    '每天总结我的修改',
    direct: true,
    note: '把用户改过的 AI 账单归纳成经验',
    read: (ref) => ref.read(aiReflectionProvider.notifier).enabled(),
    write: (ref, v) async {
      await ref.read(aiReflectionProvider.notifier).setEnabled(v as bool);
      return null;
    },
  ),
  AssistantSetting(
    'ai_channel',
    '用哪个 AI',
    choices: ['服务器的 AI', '自己的 AI'],
    note: '自己的 AI 要用户先在「AI 渠道」页面填好密钥',
    read: (ref) async =>
        AiChannelSettings.load(ref.read(sharedPreferencesProvider)).isCustom ? '自己的 AI' : '服务器的 AI',
    write: (ref, v) async {
      final prefs = ref.read(sharedPreferencesProvider);
      final next = AiChannelSettings.load(prefs).copyWith(mode: v == '自己的 AI' ? 'custom' : 'server');
      if (next.isCustom && !next.customConfigured) {
        throw const AgentActionException('还没填自己的 AI 密钥，请用户到「AI 渠道」页面填好');
      }
      await next.save(prefs);
      ref.invalidate(aiChannelSettingsProvider);
      return null;
    },
  ),
  AssistantSetting(
    'p2p_originals_on_wifi',
    '连 Wi-Fi 时自动传原图',
    direct: true,
    note: '设备直连的账本用',
    read: (ref) async => ref.read(p2pNodeServiceProvider).settings.originalsOnWifi,
    write: (ref, v) => _saveP2p(ref, (s) => s.copyWith(originalsOnWifi: v as bool)),
  ),
  AssistantSetting(
    'p2p_keep_alive',
    '在后台保持同步',
    note: '设备直连的账本用；开着时通知栏会一直有一条通知',
    read: (ref) async => ref.read(p2pNodeServiceProvider).settings.keepAlive,
    write: (ref, v) => _saveP2p(ref, (s) => s.copyWith(keepAlive: v as bool)),
  ),
  AssistantSetting(
    'p2p_start_on_boot',
    '开机后自动开始同步',
    note: '设备直连的账本用，要先打开后台同步',
    read: (ref) async => ref.read(p2pNodeServiceProvider).settings.startOnBoot,
    write: (ref, v) => _saveP2p(ref, (s) => s.copyWith(startOnBoot: v as bool)),
  ),
  AssistantSetting(
    'p2p_signal',
    '发现服务',
    choices: ['作者的', '不用'],
    note: '不在同一个 Wi-Fi 时帮两台手机找到对方；不用的话只能在同一个 Wi-Fi 下同步。填自己搭的要用户到「设备直连设置」页面',
    read: (ref) async => _signalName(ref.read(p2pNodeServiceProvider).settings),
    write: (ref, v) {
      final url = v == '不用' ? '' : ref.read(p2pNodeServiceProvider).builtInSignalUrl;
      if (v != '不用' && url.isEmpty) throw const AgentActionException('这个安装包没有自带发现服务');
      return _saveP2p(ref, (s) => s.copyWith(signalUrl: url, signalAccessKey: ''));
    },
  ),
  AssistantSetting(
    'device_name',
    '这台手机的名字',
    direct: true,
    maxLength: 20,
    note: '配对过的手机会看到',
    unavailable: (ref) => ref.read(p2pLedgerServiceProvider) == null ? '这本账没有用设备直连' : null,
    read: (ref) async =>
        ref.read(p2pLedgerServiceProvider)!.devices.where((d) => d.isSelf).firstOrNull?.name ?? '',
    write: (ref, v) async {
      await ref.read(p2pLedgerServiceProvider)!.renameThisDevice(v as String);
      return null;
    },
  ),
  AssistantSetting(
    'cloud_backup',
    '网盘自动备份这本账',
    note: '打开 App 时每天自动备份一次',
    read: (ref) async => (await ref.read(cloudBackupProvider.notifier).refresh()).on,
    write: (ref, v) async {
      final backup = ref.read(cloudBackupProvider.notifier);
      if (v == true && (await backup.refresh()).config == null) {
        throw const AgentActionException('还没连接网盘，请用户到「网盘自动备份」页面填好');
      }
      await backup.setEnabled(v as bool);
      return null;
    },
  ),
];

AssistantSetting assistantSetting(Object? key) =>
    assistantSettings.where((s) => s.key == '${key ?? ''}'.trim()).firstOrNull ??
    (throw AgentActionException('没有「$key」这项设置，先用 app.get 看看有哪些'));

/// 助手能直接替用户按下的按钮；没有可撤销的内容。
const Map<String, String> assistantTasks = {
  'sync': '立即同步',
  'cloud_backup': '备份到网盘',
  'check_update': '检查更新',
  'update_app': '下载新版本',
  'reflect': '总结我的修改',
  'capture_tile': '把截屏记账放进下拉快捷开关',
};

/// 助手和 App 本身打交道的地方：设置、状态、立即执行的事。
class AssistantApp {
  const AssistantApp(this.ref);

  final Ref ref;

  static String _time(DateTime? t) {
    if (t == null) return '还没有过';
    String two(int n) => '$n'.padLeft(2, '0');
    return '${t.year}-${two(t.month)}-${two(t.day)} ${two(t.hour)}:${two(t.minute)}';
  }

  List<String>? optionsOf(AssistantSetting s) => s.options(ref);

  Future<Object?> value(AssistantSetting s) async =>
      s.unavailable?.call(ref) == null ? await s.read(ref) : null;

  Future<List<Map<String, dynamic>>> settings() async => [
    for (final s in assistantSettings)
      if (await value(s) case final now?)
        {
          'key': s.key,
          'name': s.name,
          'value': now,
          'choices': ?s.options(ref),
          if (s.note.isNotEmpty) 'about': s.note,
          if (!s.direct) 'confirm': true,
        },
  ];

  /// 同步：每本账怎么同步，正在用的这本现在什么情况。
  Future<Map<String, dynamic>> sync() async {
    final manager = ref.read(ledgerManagerProvider);
    final status = ref.read(syncBackendProvider).status;
    final p2p = ref.read(p2pLedgerServiceProvider);
    final names = p2p == null || p2p.conflicts.isEmpty ? const <String, String>{} : await namesByUuid();
    return {
      'ledgers': [
        for (final l in manager.ledgers)
          {
            'name': l.name,
            'mode': ledgerModeLabel(l.mode),
            if (l.localId == manager.current.localId) 'in_use': true,
            if (!l.writable) 'read_only': true,
          },
      ],
      'this_ledger': {
        'state': syncPhaseLabel(status.phase),
        'last_sync': _time(status.lastSyncAt),
        'waiting_to_sync': status.pendingCount,
        if ((status.message ?? '').isNotEmpty) 'reason': status.message,
      },
      if (p2p != null) ...{
        'devices': [
          for (final d in p2p.devices)
            {
              'name': d.name,
              if (d.isSelf) 'this_phone': true else ...{'online': d.online, 'last_sync': _time(d.lastSyncAt)},
            },
        ],
        'conflicts': [
          for (final c in p2p.conflicts.take(20))
            {
              'id': c.id,
              'what': conflictTitle(c),
              'at': _time(c.createdAt),
              'from': c.lostDeviceName,
              if (c.keptDeleted) 'deleted': true,
              if (c.state == ConflictState.fresh) 'new': true,
              if (c.state == ConflictState.restored) 'restored': true,
              'differs': [
                for (final f in conflictFields(c, (id) => names[id]).fields) '${f.label}：现在 ${f.kept}，另一版 ${f.lost}',
              ],
            },
        ],
        if (p2p.conflicts.length > 20) 'conflicts_more': p2p.conflicts.length - 20,
      },
      'how': assistantStepHow['sync'],
    };
  }

  /// 截屏记账里弹和不弹的页面，和采样记下的页面。标题和特征词都是屏幕上的文字，不给 AI，只说是哪个应用、什么时候。
  Future<Map<String, dynamic>> capture() async {
    final service = ref.read(screenshotCaptureServiceProvider);
    if (!service.isSupported) throw const AgentActionException('截屏记账只有安卓手机能用');
    String at(Map<String, dynamic> m) => _time(DateTime.fromMillisecondsSinceEpoch((m['at'] as num?)?.toInt() ?? 0));
    final rules = await service.getTriggerRules();
    List<Map<String, dynamic>> pages({required bool mute}) => [
      for (final r in rules)
        if ((r['mute'] == true) == mute) {'rule_id': r['id'], 'app': captureRuleApp(r), 'added_at': at(r)},
    ];
    return {
      'permission': await service.isAccessibilityEnabled(),
      'quick_tile_added': await service.isCaptureTileAdded(),
      'trigger_pages': pages(mute: false),
      'never_pages': pages(mute: true),
      'taken_pages': [
        for (final p in await service.getManualPages())
          {
            'page_id': p['id'],
            'app': captureRuleApp(p),
            'at': at(p),
            'by': p['how'] == 'tile' ? '下拉开关' : '系统截图',
            'times': p['count'],
            'state': switch (p['state']) {
              'auto' => '会自动弹',
              'never' => '用户说过不弹',
              'thin' => '文字太少，认不出',
              _ => '不会自动弹',
            },
          },
      ],
      'recent_pages': [
        for (final s in await service.getPageSamples())
          {
            'sample_id': s['id'],
            'app': captureAppName('${s['pkg'] ?? ''}'),
            'at': at(s),
            if (s['inRules'] == true) 'already_trigger': true,
          },
      ],
      'how': assistantStepHow['capture'],
    };
  }

  Future<Map<String, dynamic>> backup() async {
    final status = await ref.read(cloudBackupProvider.notifier).refresh();
    final others = await AiPreferencesRepository(ref.read(appDatabaseProvider)).otherBackups();
    final s = status.state;
    return {
      'cloud_connected': status.config != null,
      'cloud_auto': status.on,
      if (status.on) ...{
        'cloud_last_ok': _time(s?.lastOk),
        'images_waiting': s?.pending ?? 0,
        if ((s?.lastError ?? '').isNotEmpty) 'cloud_last_error': s!.lastError,
      },
      if (others.isNotEmpty)
        'other_phones': [
          for (final o in others) {'who': o.who, 'last_ok': _time(o.at)},
        ],
    };
  }

  Future<Map<String, dynamic>> account() async {
    final account = ref.read(serverAccountProvider);
    final news = ref.read(appNewsProvider);
    await news.load();
    final credentials = account.credentials;
    final data = <String, dynamic>{
      'version': news.version.isEmpty ? '开发版' : 'v${news.version}',
      if (news.newer case final r?) 'new_version': 'v${r.version}',
      if (news.newerNotes.isNotEmpty)
        'new_version_changes': [for (final n in news.newerNotes.take(3)) 'v${n.version}\n${n.body}'],
      if (news.changelog.where((n) => n.version == news.version).firstOrNull case final n?) 'this_version_changes': n.body,
      if (news.notices.isNotEmpty)
        'notices': [for (final n in news.notices.take(5)) {'date': n.date, 'title': n.title, 'body': n.body}],
      'signed_in': credentials != null && !account.expired,
      if (account.expired) 'expired': true,
    };
    if (credentials != null && !account.expired) {
      final api = ref.read(syncApiFactoryProvider).create(baseUrl: credentials.serverUrl, token: credentials.token);
      try {
        final plan = await api.serverPlan();
        if (plan.aiLimit > 0) {
          data['ai_tokens_today'] = {'used': plan.aiUsed, 'limit': plan.aiLimit, 'shared': plan.aiShared};
        }
        if (plan.storageLimit > 0) {
          data['image_space_mb'] = {
            'used': plan.storageUsed ~/ (1024 * 1024),
            'limit': plan.storageLimit ~/ (1024 * 1024),
          };
        }
      } catch (_) {
        data['plan'] = '服务器没有回应';
      } finally {
        api.close();
      }
    } else if (await ref.read(aiTrialStatusProvider.future) case final trial?) {
      data['free_trial'] = {'left': trial.left, 'total': trial.limit};
    }
    return data;
  }

  /// 做一件马上能做的事，返回给用户看的结果。
  Future<String> run(String task) async {
    switch (task) {
      case 'sync':
        final backend = ref.read(syncBackendProvider);
        if (backend.mode == LedgerMode.local) throw const AgentActionException('这本账只在这台手机上，不用同步');
        try {
          await backend.syncNow().timeout(const Duration(seconds: 20));
        } on TimeoutException {
          return '还在同步，可以先做别的';
        }
        final status = backend.status;
        final why = status.message ?? '';
        return '${syncPhaseLabel(status.phase)}${why.isEmpty ? '' : '：$why'}'
            '${status.pendingCount > 0 ? '，还有 ${status.pendingCount} 条没同步' : ''}';
      case 'cloud_backup':
        final backup = ref.read(cloudBackupProvider.notifier);
        final status = await backup.refresh();
        if (status.config == null) throw const AgentActionException('还没连接网盘，请用户到「网盘自动备份」页面填好');
        if (!status.on) throw const AgentActionException('这本账还没打开网盘自动备份，要先改设置 cloud_backup');
        if (status.running) return '正在备份，不用再点';
        final wifi = await ref.read(unmeteredNetworkProvider)();
        // 图片多时要好几分钟，让它在后台做；失败会记下来，下次问状态能看到。
        unawaited(backup.run(withImages: wifi).catchError((Object _) {}));
        return wifi ? '已经开始备份，账单和图片都传' : '已经开始备份。现在用的是流量，只传账单，图片等连上 Wi-Fi 再传';
      case 'check_update':
        final news = ref.read(appNewsProvider);
        await news.check();
        if (news.checkError.isNotEmpty) throw AgentActionException(news.checkError);
        final newer = news.newer;
        return newer == null ? '已经是最新版本 v${news.version}' : '有新版本 v${newer.version}，说「更新」就开始下载';
      case 'update_app':
        final news = ref.read(appNewsProvider);
        if (news.newAppInstalled) return '新版已经装好了，请到「版本更新」里点「迁移数据到新版」';
        if (news.newer == null) await news.check();
        final newer = news.newer;
        if (newer == null) {
          if (news.checkError.isNotEmpty) throw AgentActionException(news.checkError);
          return '已经是最新版本 v${news.version}';
        }
        if (!newer.hasPackage) throw const AgentActionException('官网没连上，请用户到「版本更新」里用浏览器下载');
        if (news.step == UpdateStep.downloading) return '正在下载 v${newer.version}，不用再点';
        // 要下好一会儿，让它在后台做；进度在首页和「版本更新」里。
        unawaited(news.download());
        return '开始下载 v${newer.version}（${newer.sizeLabel}），下好了会打开安装界面，点「安装」就行';
      case 'reflect':
        try {
          final done = await ref.read(aiReflectionProvider.notifier).runNow();
          if (done == null) return '还没有新的修改可以总结';
          return done.added == 0 ? '看了 ${done.changes} 笔修改，没发现新规律' : '看了 ${done.changes} 笔修改，学到 ${done.added} 条';
        } on AiImportException catch (e) {
          throw AgentActionException(e.message);
        }
      case 'capture_tile':
        final service = ref.read(screenshotCaptureServiceProvider);
        if (!service.isSupported) throw const AgentActionException('截屏记账只有安卓手机能用');
        if (await service.isCaptureTileAdded()) return '下拉快捷开关里已经有「截屏记账」了';
        return switch (await service.addCaptureTile()) {
          CaptureTileResult.added => '好了，下拉就能点「截屏记账」',
          CaptureTileResult.refused => '没有添加',
          CaptureTileResult.manual => captureTileByHand,
        };
      default:
        throw AgentActionException('没有「$task」这件事，只能是 ${assistantTasks.keys.join('、')}');
    }
  }
}
