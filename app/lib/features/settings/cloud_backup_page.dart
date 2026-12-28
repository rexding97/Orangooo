import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:uuid/uuid.dart';

import '../../core/router/app_router.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_tints.dart';
import '../../core/utils/format.dart';
import '../../core/widgets/candy_widgets.dart';
import '../../ai/ai_preferences.dart';
import '../../data/backup/ledger_backup.dart';
import '../../data/cloud_backup/backup_crypto.dart';
import '../../data/cloud_backup/cloud_backup.dart';
import '../../data/cloud_backup/cloud_backup_controller.dart';
import '../../data/cloud_backup/webdav_client.dart';
import '../../data/ledgers/ledger_contracts.dart';
import '../../data/ledgers/ledger_providers.dart';
import '../ledgers/ledger_widgets.dart';

enum _Step { form, newCode, enterCode }

/// 自动备份到 WebDAV 网盘：设置、状态、从网盘恢复。
class CloudBackupPage extends ConsumerStatefulWidget {
  const CloudBackupPage({super.key});

  @override
  ConsumerState<CloudBackupPage> createState() => _CloudBackupPageState();
}

class _CloudBackupPageState extends ConsumerState<CloudBackupPage> {
  final _url = TextEditingController();
  final _user = TextEditingController();
  final _password = TextEditingController();
  final _code = TextEditingController();

  bool _loading = true;
  bool _busy = false;
  String _note = '';

  /// 正在做的事做了多少（0 到 1）；说不准时为空，进度条来回动。
  double? _fraction;

  /// 最近一条出错的说明；页面上的说明和它一样时按出错的样子显示。
  String _failed = '';

  void _fail(String why) => setState(() => _note = _failed = why);
  _Step _step = _Step.form;
  BackupKey? _fresh;
  List<CloudLedger>? _found;

  CloudBackupController get _ctl => ref.read(cloudBackupProvider.notifier);

  @override
  void initState() {
    super.initState();
    _ctl.refresh().whenComplete(() {
      if (mounted) setState(() => _loading = false);
    });
  }

  @override
  void dispose() {
    for (final c in [_url, _user, _password, _code]) {
      c.dispose();
    }
    super.dispose();
  }

  String _why(Object e) => switch (e) {
    WebDavException() => e.message,
    BackupCryptoException() => '恢复码不对',
    CloudBackupException() => e.message,
    LedgerBackupFormatException() => e.message,
    _ => '没有成功，请再试一次',
  };

  /// 做一件要等的事；出错把原因写在页面上。
  Future<void> _do(String doing, Future<void> Function() work) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _note = doing;
      _fraction = null;
    });
    try {
      await work();
    } catch (e) {
      if (mounted) _fail(_why(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  CloudBackupConfig _typed(String code) => CloudBackupConfig(
    url: _url.text.trim(),
    username: _user.text.trim(),
    password: _password.text,
    code: code,
  );

  // ---------------------------------------------------------------------------
  // 设置
  // ---------------------------------------------------------------------------

  Future<void> _connect() async {
    if (!WebDavClient.looksValid(_url.text)) {
      _fail('地址要以 http:// 或 https:// 开头');
      return;
    }
    await _do('正在连接…', () async {
      final dav = _typed('').dav();
      try {
        if (await dav.list('') == null) throw const WebDavException(WebDavProblem.notFound);
        // 能看到目录不等于能存文件，现在就试一次，别等到备份时才报错。
        await dav.checkWritable();
        final used = await dav.get('${CloudBackup.root}/key.check') != null;
        if (!mounted) return;
        setState(() {
          _note = '';
          _code.clear();
          _fresh = used ? null : BackupKey.generate();
          _step = used ? _Step.enterCode : _Step.newCode;
        });
      } finally {
        dav.close();
      }
    });
  }

  /// 新开的备份：填回第 2、4 组才算抄好了。
  Future<void> _confirmNewCode() async {
    final key = _fresh!;
    final groups = key.shown.split('-');
    final typed = _code.text.toUpperCase().replaceAll(RegExp(r'[^A-Z0-9]'), '');
    if (typed != '${groups[1]}${groups[3]}') {
      _fail('和恢复码对不上，再看一眼第 2 组和第 4 组');
      return;
    }
    // 只连上、把恢复码定下来；要不要自动备份由用户自己打开开关。
    await _do('正在保存…', () async {
      final config = _typed(key.code);
      final dav = config.dav();
      try {
        await config.open(dav).checkKey();
      } finally {
        dav.close();
      }
      await _ctl.saveConfig(config);
      if (mounted) setState(() => _note = '已连上。打开下面的开关，这本账才会开始备份。');
    });
  }

  /// 网盘上已经有备份：要原来的恢复码。
  Future<void> _useExistingCode() async {
    final key = BackupKey.parse(_code.text);
    if (key == null) {
      _fail('恢复码是 ${BackupKey.length} 个字母和数字，再核对一下');
      return;
    }
    await _do('正在核对恢复码…', () async {
      final config = _typed(key.code);
      final dav = config.dav();
      try {
        await config.open(dav).checkKey(create: false);
      } finally {
        dav.close();
      }
      await _ctl.saveConfig(config);
      if (mounted) setState(() => _note = '已连上。可以恢复网盘上的账本；打开下面的开关，这本账才会开始备份。');
    });
  }

  Future<void> _disconnect() async {
    final ok = await confirmAction(
      context,
      title: '不再用这个网盘？',
      message: '这部手机会忘掉网盘账号和恢复码，网盘上已有的备份不会删。恢复码请先抄好，以后恢复要用。',
      confirmLabel: '不再使用',
    );
    if (!ok) return;
    await _ctl.setEnabled(false);
    await _ctl.saveConfig(null);
    if (mounted) {
      setState(() {
        _step = _Step.form;
        _found = null;
        _note = '';
      });
    }
  }

  // ---------------------------------------------------------------------------
  // 备份、恢复
  // ---------------------------------------------------------------------------

  Future<void> _backupNow() async {
    final withImages = await _askImages();
    if (withImages == null || !mounted) return;
    await _do('', () async {
      await _ctl.run(withImages: withImages);
      if (mounted) setState(() => _note = '');
    });
  }

  /// 这次传不传图片：连着 Wi-Fi 直接传，用流量时先问；没选就关掉时返回空。
  Future<bool?> _askImages() async {
    if (await ref.read(unmeteredNetworkProvider)()) return true;
    if (!mounted) return null;
    return showDialog<bool>(
      context: context,
      builder: (ctx) {
        final c = ctx.colors;
        Widget button(String key, String label, bool value) => TextButton(
          key: ValueKey(key),
          onPressed: () => Navigator.of(ctx).pop(value),
          child: Text(label, style: TextStyle(color: c.pInk, fontWeight: FontWeight.w800)),
        );
        return AlertDialog(
          backgroundColor: c.surface,
          scrollable: true,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
          title: Text(
            '现在用的是流量',
            style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: c.text),
          ),
          content: Text(
            '账单数据很小，图片可能要用几百 MB。只传账单的话，图片等连上 Wi-Fi 再传。',
            style: TextStyle(fontSize: 12.5, color: c.text2, height: 1.55),
          ),
          actions: [
            button('cloud-with-images', '连图片一起传', true),
            button('cloud-bills-only', '只传账单', false),
          ],
        );
      },
    );
  }

  Future<void> _showCode(CloudBackupConfig config) => showDialog<void>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: const Text('恢复码'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SelectableText(
            BackupKey.parse(config.code)!.shown,
            key: const ValueKey('cloud-code-shown'),
            style: const TextStyle(fontSize: 19, fontWeight: FontWeight.w800, letterSpacing: 1),
          ),
          const SizedBox(height: 10),
          const Text('换手机恢复时要用。丢了它，备份就解不开，谁也帮不了。', style: TextStyle(fontSize: 13)),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Clipboard.setData(ClipboardData(text: BackupKey.parse(config.code)!.shown)),
          child: const Text('复制'),
        ),
        FilledButton(onPressed: () => Navigator.of(ctx).pop(), child: const Text('好了')),
      ],
    ),
  );

  Future<void> _findLedgers(CloudBackupConfig config) => _do('正在看网盘上有哪些账本…', () async {
    final dav = config.dav();
    try {
      final found = await config.open(dav).ledgers();
      if (!mounted) return;
      setState(() {
        _found = found;
        _note = found.isEmpty ? '网盘上还没有备份好的账本' : '';
      });
    } finally {
      dav.close();
    }
  });

  String _snapshotLabel(String name) {
    final time = CloudBackup.snapshotLocalTime(name);
    if (time == null) return name;
    return '${time.year}-${two(time.month)}-${two(time.day)} ${timeLabel(time)}:${two(time.second)}';
  }

  Future<String?> _chooseSnapshot(List<String> names) => showDialog<String>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: const Text('选择恢复时间'),
      content: SizedBox(
        width: double.maxFinite,
        child: ListView.builder(
          shrinkWrap: true,
          itemCount: names.length,
          itemBuilder: (_, i) => ListTile(
            key: ValueKey('cloud-snapshot-${names[i]}'),
            contentPadding: EdgeInsets.zero,
            title: Text(_snapshotLabel(names[i])),
            subtitle: i == 0 ? const Text('最新备份') : null,
            onTap: () => Navigator.of(ctx).pop(names[i]),
          ),
        ),
      ),
      actions: [
        TextButton(
          key: const ValueKey('cloud-snapshot-cancel'),
          onPressed: () => Navigator.of(ctx).pop(),
          child: const Text('取消'),
        ),
      ],
    ),
  );

  Future<void> _restore(CloudBackupConfig config, CloudLedger ledger) {
    return _do('正在查看备份…', () async {
      final dav = config.dav();
      final cloud = config.open(dav);
      final manager = ref.read(ledgerManagerProvider);
      String? created;
      File? zip;
      try {
        final snapshots = await cloud.snapshots(ledger.uuid);
        if (snapshots.isEmpty) throw const CloudBackupException('网盘上找不到这本账的备份');
        if (!mounted) return;
        setState(() => _note = '');
        final selected = snapshots.length == 1 ? snapshots.single : await _chooseSnapshot(snapshots);
        if (selected == null || !mounted) return;
        final name = await askName(
          context,
          title: '恢复为一本新账本',
          confirmLabel: '恢复',
          initial: '${ledger.name.isEmpty ? '我的账本' : ledger.name}（恢复）',
          message: '将恢复 ${_snapshotLabel(selected)} 的备份。新账本只存在本机，现有账本不受影响。先恢复账单，再补图片。',
        );
        if (name == null || !mounted) return;
        setState(() => _note = '正在取回账单…');
        final uuid = const Uuid().v4();
        zip = File('${(await ref.read(cloudBackupTempDirProvider)()).path}/cloud-restore-$uuid.zip');
        try {
          await cloud.downloadSnapshot(ledger.uuid, selected, zip);
        } on BackupCryptoException {
          throw CloudBackupException(snapshots.length > 1
              ? '这份备份无法读取，请核对恢复码或重新选择其他时间的备份'
              : '这份备份无法读取，请核对恢复码和网盘文件');
        }
        // 恢复完之前标成「正在加入」，中途被杀也不会当成一本完整的账。
        final made = await manager.create(
          name: name,
          mode: LedgerMode.local,
          ledgerUuid: uuid,
          state: LedgerState.joining,
          seed: false,
        );
        created = made.localId;
        final runtime = await manager.open(made.localId);
        final imported = await LedgerBackupService(
          db: runtime.db,
          mediaStore: runtime.mediaStore,
        ).importFile(zip, asNew: RestoreAsNew(ledgerUuid: uuid, name: name));
        await manager.setState(made.localId, LedgerState.ready);
        created = null;
        // 账单已经能用了；图片补不完也不算失败，之后可以接着补。
        var images = CloudImagesResult();
        var imageError = '';
        try {
          images = await cloud.restoreImages(
            db: runtime.db,
            mediaStore: runtime.mediaStore,
            onProgress: throttledProgress((p) {
              if (!mounted) return;
              setState(() {
                _note = '账单已恢复，${p.label('下载')}';
                _fraction = p.fraction;
              });
            }),
          );
        } catch (e) {
          imageError = _why(e);
        }
        if (!mounted) return;
        setState(() {
          _note = [
            '已恢复为新账本「$name」：${imported.billCount} 笔账单。',
            if (imageError.isNotEmpty) '图片没有补完（$imageError），打开那本账后到这里点「补齐图片」。',
            if (images.missing > 0) '网盘缺少 ${images.missing} 个原图或图标文件。',
            if (images.missingThumbs > 0) '网盘缺少 ${images.missingThumbs} 张缩略图。',
            if (images.damaged > 0) '有 ${images.damaged} 个图片文件已损坏，未能恢复。',
          ].join('');
        });
        final open = await confirmAction(
          context,
          title: '现在打开「$name」？',
          message: '以后也可以在「我的账本」里切换。',
          confirmLabel: '打开',
          danger: false,
        );
        if (!open || !mounted) return;
        // 账本已经恢复好了，打不开不能报成恢复失败，不然会再恢复出一本。
        try {
          await manager.activate(made.localId);
          if (mounted) context.go(AppRoutes.home);
        } catch (_) {
          if (mounted) showAppSnack(context, '没能打开，请到「我的账本」里再试');
        }
      } catch (_) {
        if (created != null) {
          try {
            await manager.deleteLocal(created);
          } catch (_) {}
        }
        rethrow;
      } finally {
        dav.close();
        try {
          await zip?.delete();
        } catch (_) {}
      }
    });
  }

  Future<void> _fillImages(CloudBackupConfig config) => _do('正在补图片…', () async {
    final dav = config.dav();
    try {
      final runtime = ref.read(ledgerManagerProvider).active;
      final r = await config
          .open(dav)
          .restoreImages(
            db: runtime.db,
            mediaStore: runtime.mediaStore,
            onProgress: throttledProgress((p) {
              if (!mounted) return;
              setState(() {
                _note = p.label('下载');
                _fraction = p.fraction;
              });
            }),
          );
      if (mounted) {
        setState(
          () => _note = r.restored == 0 && r.missing == 0 && r.missingThumbs == 0 && r.damaged == 0
              ? '图片都在，不用补'
              : [
                  '补回 ${r.restored} 个文件',
                  if (r.missing > 0) '网盘缺少 ${r.missing} 个原图或图标文件',
                  if (r.missingThumbs > 0) '网盘缺少 ${r.missingThumbs} 张缩略图',
                  if (r.damaged > 0) '${r.damaged} 个文件已损坏，未能恢复',
                ].join('，'),
        );
      }
    } finally {
      dav.close();
    }
  });

  // ---------------------------------------------------------------------------
  // 界面
  // ---------------------------------------------------------------------------

  /// 共用这本账的其他手机在备份：让这部手机的人知道，不用两边都开。
  List<Widget> _others(AppColors c, CloudBackupStatus status) {
    final notes = ref.watch(otherBackupsProvider).value ?? const <BackupNote>[];
    if (notes.isEmpty) return const [];
    final now = DateTime.now();
    return [
      _card(c, [
        _title(c, '这本账已经有手机在备份'),
        const SizedBox(height: 4),
        for (final n in notes) ...[
          Text(
            n.at == null
                ? '${n.label} · 还没有备份成功过'
                : '${n.label} · 上次成功 ${_when(n.at!)}'
                      '${n.pending > 0 ? ' · 还有 ${n.pending} 张图没传完' : ''}',
            key: ValueKey('cloud-other-${n.deviceId}'),
            style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: c.text, height: 1.5),
          ),
          if (n.stale(now))
            Padding(
              padding: const EdgeInsets.only(top: 6, bottom: 4),
              child: NoticeBox(
                '超过 3 天没有备份成功了，提醒对方打开 App 看看',
                key: ValueKey('cloud-other-stale-${n.deviceId}'),
                tone: NoticeTone.warning,
              ),
            ),
        ],
        if (!status.on) ...[
          const SizedBox(height: 4),
          _hint(c, '一部手机备份就够了，这部手机可以不开。'),
        ],
      ]),
    ];
  }

  Widget _bar(AppColors c, double? fraction, Key key) => Row(
    children: [
      Expanded(
        child: ClipRRect(
          borderRadius: BorderRadius.circular(99),
          child: LinearProgressIndicator(
            key: key,
            minHeight: 6,
            value: fraction,
            color: c.primary,
            backgroundColor: c.surface2,
          ),
        ),
      ),
      if (fraction != null) ...[
        const SizedBox(width: 10),
        Text(
          '${(fraction * 100).floor()}%',
          style: TextStyle(fontSize: 12, fontWeight: FontWeight.w800, color: c.text2),
        ),
      ],
    ],
  );

  /// 进度和出错原因都放在页首，不用往下翻就能看到。
  Widget _noteBar(AppColors c) {
    final bad = _note == _failed;
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        color: (bad ? c.danger : c.text2).withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 2, right: 8),
            child: Icon(
              bad ? Icons.error_outline_rounded : Icons.info_outline_rounded,
              size: 16,
              color: bad ? c.danger : c.text2,
            ),
          ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  _note,
                  key: const ValueKey('cloud-note'),
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w700,
                    color: bad ? c.danger : c.text2,
                    height: 1.5,
                  ),
                ),
                if (_busy && !bad)
                  Padding(
                    padding: const EdgeInsets.only(top: 8, bottom: 2),
                    child: _bar(c, _fraction, const ValueKey('cloud-note-progress')),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _card(AppColors c, List<Widget> children) => Container(
    width: double.infinity,
    margin: const EdgeInsets.only(bottom: 12),
    padding: const EdgeInsets.all(14),
    decoration: BoxDecoration(
      color: c.surface,
      borderRadius: BorderRadius.circular(16),
      border: Border.all(color: c.border),
    ),
    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: children),
  );

  Text _title(AppColors c, String text) =>
      Text(text, style: TextStyle(fontSize: 14, fontWeight: FontWeight.w800, color: c.text));

  Text _hint(AppColors c, String text) =>
      Text(text, style: TextStyle(fontSize: 12, color: c.text2, height: 1.5));

  List<Widget> _setup(AppColors c) => switch (_step) {
    _Step.form => [
      _card(c, [
        _title(c, '连接网盘'),
        const SizedBox(height: 4),
        _hint(c, '支持 WebDAV 的网盘或 NAS 都可以。备份在手机上加密后再上传，网盘那边看不到内容。'),
        TextField(
          key: const ValueKey('cloud-url'),
          controller: _url,
          keyboardType: TextInputType.url,
          decoration: const InputDecoration(labelText: '地址', hintText: 'https://…/dav/文件夹/'),
        ),
        TextField(
          key: const ValueKey('cloud-user'),
          controller: _user,
          decoration: const InputDecoration(labelText: '账号'),
        ),
        TextField(
          key: const ValueKey('cloud-password'),
          controller: _password,
          obscureText: true,
          decoration: const InputDecoration(labelText: '密码', hintText: '有的网盘要用单独的应用密码'),
        ),
        const SizedBox(height: 12),
        PageButton(
          key: const ValueKey('cloud-connect'),
          label: '连接',
          primary: true,
          onTap: _busy ? null : _connect,
        ),
      ]),
    ],
    _Step.newCode => [
      _card(c, [
        _title(c, '抄下恢复码'),
        const SizedBox(height: 10),
        Center(
          child: SelectableText(
            _fresh!.shown,
            key: const ValueKey('cloud-new-code'),
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 20, fontWeight: FontWeight.w800, letterSpacing: 1, color: c.text),
          ),
        ),
        const SizedBox(height: 10),
        _hint(c, '抄在纸上，或截图存到别处，不要只留在这部手机上。换手机恢复时要用；丢了它，备份就解不开，谁也帮不了。'),
        TextField(
          key: const ValueKey('cloud-code-confirm'),
          controller: _code,
          textCapitalization: TextCapitalization.characters,
          decoration: const InputDecoration(labelText: '填回第 2 组和第 4 组', hintText: '共 8 个字符'),
        ),
        const SizedBox(height: 12),
        PageButton(
          key: const ValueKey('cloud-start'),
          label: '抄好了',
          primary: true,
          onTap: _busy ? null : _confirmNewCode,
        ),
      ]),
    ],
    _Step.enterCode => [
      _card(c, [
        _title(c, '这个位置已经有备份'),
        const SizedBox(height: 4),
        _hint(c, '填当时的恢复码，就能接着用，也能把里面的账本恢复到这部手机。'),
        TextField(
          key: const ValueKey('cloud-code-existing'),
          controller: _code,
          textCapitalization: TextCapitalization.characters,
          decoration: const InputDecoration(labelText: '恢复码'),
        ),
        const SizedBox(height: 12),
        PageButton(
          key: const ValueKey('cloud-use-code'),
          label: '继续',
          primary: true,
          onTap: _busy ? null : _useExistingCode,
        ),
      ]),
    ],
  };

  String _when(DateTime t) => '${fullDateLabel(t)} ${timeLabel(t)}';

  List<Widget> _main(AppColors c, CloudBackupStatus status) {
    final config = status.config!;
    final s = status.state;
    final lines = [
      if (status.running)
        status.progress?.label('备份') ?? '正在备份…'
      else if (s?.lastOk case final ok?)
        '上次备份：${_when(ok)}'
      else if (status.on)
        '还没有备份成功过',
      if (!status.running && s != null && status.on) ...[
        if (s.images > 0) '${s.images} 张图片${s.pending > 0 ? '，其中 ${s.pending} 张等连上 Wi-Fi 再传' : ''}',
        if (s.thumbOnly > 0) '${s.thumbOnly} 张图片这部手机上没有原图，拿到后会补上',
      ],
    ];
    return [
      _card(c, [
        Row(
          children: [
            Expanded(child: _title(c, '自动备份这本账')),
            Switch(
              key: const ValueKey('cloud-enabled'),
              value: status.on,
              onChanged: _busy || status.running
                  ? null
                  : (v) async {
                      await _ctl.setEnabled(v);
                      if (mounted) setState(() => _note = '');
                      if (v) await _backupNow();
                    },
            ),
          ],
        ),
        _hint(c, '打开 App 时，每天自动备份一次。账单随时传，图片只在连着 Wi-Fi 时传。'),
        if (lines.isNotEmpty) ...[
          const SizedBox(height: 8),
          for (final l in lines)
            Text(
              l,
              style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: c.text, height: 1.5),
            ),
        ],
        if (status.running) ...[
          const SizedBox(height: 8),
          _bar(c, status.progress?.fraction, const ValueKey('cloud-progress')),
        ],
        // 没开着也要显示：备份记录读不出来时，开关就是关着的。
        if (!status.running && (s?.lastError ?? '').isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: NoticeBox(
              status.on ? '上次没成功：${s!.lastError}' : s!.lastError,
              key: const ValueKey('cloud-error'),
              tone: NoticeTone.warning,
            ),
          ),
        if (status.on) ...[
          const SizedBox(height: 12),
          PageButton(
            key: const ValueKey('cloud-backup-now'),
            label: '现在备份',
            icon: Icons.cloud_upload_outlined,
            onTap: _busy || status.running ? null : _backupNow,
          ),
        ],
      ]),
      _card(c, [
        _title(c, '从网盘恢复'),
        const SizedBox(height: 4),
        _hint(c, '把网盘上的账本恢复成一本新账本，现有账本不受影响。'),
        const SizedBox(height: 10),
        PageButton(
          key: const ValueKey('cloud-find'),
          label: '看看网盘上有哪些账本',
          icon: Icons.cloud_download_outlined,
          onTap: _busy ? null : () => _findLedgers(config),
        ),
        for (final l in _found ?? const <CloudLedger>[])
          Material(
            type: MaterialType.transparency,
            child: ListTile(
              key: ValueKey('cloud-ledger-${l.uuid}'),
              contentPadding: EdgeInsets.zero,
              title: Text(
                l.infoUnavailable ? '账本信息不完整（${l.uuid}）' : l.name,
                style: TextStyle(fontSize: 14, fontWeight: FontWeight.w800, color: c.text),
              ),
              subtitle: Text(
                l.infoUnavailable ? '点此从历史备份恢复' : '${l.bills} 笔 · ${l.images} 张图 · ${_when(l.backedUpAt)}',
                style: TextStyle(fontSize: 12, color: c.text2),
              ),
              trailing: Icon(Icons.chevron_right_rounded, color: c.text2),
              onTap: _busy ? null : () => _restore(config, l),
            ),
          ),
        const SizedBox(height: 8),
        PageButton(
          key: const ValueKey('cloud-fill-images'),
          label: '补齐这本账的图片',
          icon: Icons.image_outlined,
          onTap: _busy ? null : () => _fillImages(config),
        ),
      ]),
      _card(c, [
        _title(c, '网盘'),
        const SizedBox(height: 4),
        _hint(c, '${config.url}\n账号 ${config.username}。账号和恢复码只存在这部手机上，这部手机上的账本共用一个恢复码。'),
        const SizedBox(height: 10),
        PageButton(
          key: const ValueKey('cloud-show-code'),
          label: '查看恢复码',
          icon: Icons.key_outlined,
          onTap: () => _showCode(config),
        ),
        const SizedBox(height: 8),
        PageButton(
          key: const ValueKey('cloud-disconnect'),
          label: '不再用这个网盘',
          danger: true,
          onTap: _busy || status.running ? null : _disconnect,
        ),
      ]),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final status = ref.watch(cloudBackupProvider);
    return Scaffold(
      backgroundColor: c.bg,
      appBar: AppBar(
        backgroundColor: c.bg,
        foregroundColor: c.text,
        title: const Text('网盘自动备份', style: TextStyle(fontWeight: FontWeight.w800)),
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 32),
              children: [
                if (_note.isNotEmpty) _noteBar(c),
                ..._others(c, status),
                ...status.config == null ? _setup(c) : _main(c, status),
              ],
            ),
    );
  }
}
