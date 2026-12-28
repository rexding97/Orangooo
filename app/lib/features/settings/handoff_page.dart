import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/services/app_info_service.dart';
import '../../core/services/backup_file_service.dart';
import '../../data/backup/handoff.dart';
import '../../data/backup/handoff_rescue.dart';
import '../../data/ledgers/ledger_contracts.dart';
import '../../data/ledgers/ledger_manager.dart';
import '../../data/ledgers/ledger_storage.dart';
import '../ledgers/ledger_widgets.dart';

const _channel = HandoffChannel();

String _failure(Object error) => switch (error) {
  HandoffError(:final message) => message,
  PlatformException(code: 'space') => '手机空间不足，请腾出空间后重试。',
  PlatformException(code: 'identity') => '安装包身份不匹配，请核对两个版本的来源。',
  PlatformException(code: 'unavailable') => '请先安装旧包的过渡版和支持本机交接的新版。旧格式文件仍可导入本机副本。',
  FormatException() => '账本、图片或草稿校验失败。请保留旧版，检查原文件。',
  _ => '交接未完成。请保留两边数据，检查剩余空间后重新检查交接状态。',
};

/// 旧包每个进程只允许在这里二选一，常规账本启动后不能在该进程中创建快照。
class BridgeApp extends StatefulWidget {
  const BridgeApp({
    super.key,
    required this.startLedger,
    this.storage = const DeviceLedgerStorage(),
    this.saveFile = BackupFileService.saveFileFromPath,
    this.info = const AppInfoService(),
  });
  final Future<void> Function() startLedger;
  final LedgerStorage storage;
  final AppInfoService info;
  final Future<bool> Function({required String name, required String sourcePath, String mimeType}) saveFile;

  @override
  State<BridgeApp> createState() => _BridgeAppState();
}

class _BridgeAppState extends State<BridgeApp> with WidgetsBindingObserver {
  JsonObject? _status;
  String _error = '';
  String _note = '';
  bool _busy = false;
  bool _hasNew = false;
  // 只在移交后使用；点开说明并读到账本后才列出。
  List<RescueBook>? _rescue;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_run());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) unawaited(_run());
  }

  Future<void> _run([Future<void> Function()? action]) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = '';
    });
    try {
      await action?.call();
    } catch (e) {
      _error = _failure(e);
    }
    try {
      _hasNew = await widget.info.isPackageInstalled('cn.rexding.orangooo');
      _status = await _channel.status();
    } catch (e) {
      _status = null;
      _error = _failure(e);
    }
    if (mounted) setState(() => _busy = false);
  }

  Future<void> _continue() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      if ((await _channel.status())['phase'] != 'idle') throw const HandoffError('已开始交接，请先检查当前状态。');
      await widget.startLedger();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _status = null;
        _error = _failure(e);
        _busy = false;
      });
    }
  }

  Future<void> _getNew() async {
    if (!await widget.info.openUrl(ProjectLinks.siteDownload)) {
      throw const HandoffError('没能打开浏览器。请在浏览器里访问 orangooo.rexding.cn 下载新版。');
    }
  }

  Future<HandoffRescue> _rescuer() async =>
      HandoffRescue(await SharedPreferences.getInstance(), storage: widget.storage);

  Future<void> _openRescue() => _run(() async {
        try {
          _rescue = await (await _rescuer()).books();
        } catch (_) {
          throw const HandoffError('读不到旧版账本。请不要卸载或清除旧版，重启手机后再试。');
        }
      });

  Future<void> _export(RescueBook book) => _run(() async {
        void note(String text) {
          if (mounted) setState(() => _note = text);
        }

        note('正在打包「${book.name}」，请不要关闭 App');
        final RescueResult result;
        try {
          result = await (await _rescuer()).export(
            book,
            onProgress: (done, total) {
              if (done % 10 == 0 || done == total) note('正在打包「${book.name}」的图片 $done / $total');
            },
            save: (file) {
              note('打包好了，选一个地方保存');
              return widget.saveFile(
                name: '橙团记账-旧版副本-${book.name.replaceAll(RegExp(r'[\\/:*?"<>|\s]+'), '_')}.zip',
                sourcePath: file.path,
                mimeType: 'application/zip',
              );
            },
          );
        } catch (_) {
          _note = '';
          throw HandoffError('「${book.name}」没有导出。旧版数据没有改动，请检查剩余空间后重试。');
        }
        if (!result.saved) {
          _note = '「${book.name}」没有保存，可能取消了选择，或所选位置写不进去。';
          return;
        }
        final missing = result.export.missingOriginals;
        _note = '已保存「${book.name}」，共 ${result.export.recordCount} 条记录、${result.export.imageCount} 张图片。'
            '${missing > 0 ? '其中 $missing 张没有完好的原图。' : ''}'
            '${result.drafts > 0 ? '还有 ${result.drafts} 份没确认的识别草稿不在副本里。' : ''}';
      });

  @override
  Widget build(BuildContext context) {
    final phase = _status?['phase'];
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      home: Scaffold(
        backgroundColor: const Color(0xFFFFF9F2),
        body: SafeArea(
          child: ListView(
            padding: const EdgeInsets.fromLTRB(24, 64, 24, 24),
            children: [
              const Icon(Icons.phone_android_rounded, size: 48, color: Color(0xFFE16E49)),
              const SizedBox(height: 20),
              const Text('橙团记账 · 旧版', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 23)),
              const SizedBox(height: 14),
              Text(switch (phase) {
                'idle' when !_hasNew => '橙团记账换了新的安装包，新版会和旧版同时装在手机上。先下载并安装新版，再回到这里把账本交过去。不要卸载旧版，账本还在这里。',
                'idle' => '新版已经装好。准备本机交接会暂停旧版记账，无需下载服务器账单和图片。确认接管前可以取消。直连账本需有另一台受信设备协助配对。',
                'ready' => '本机快照已准备好，旧版已暂停记账。请在新版「我的 › 从旧版导入」检查并接管。取消后要重新准备快照。',
                'committed' => '已将记账权交给新版，旧版数据仍保留。若新版上次意外关闭，请回到新版继续交接。核对前不要卸载或清除任何一边的数据。',
                _ => '正在核对交接状态。请保留旧版数据。',
              }, style: const TextStyle(fontSize: 16, height: 1.65)),
              if (_error.isNotEmpty) Text(_error, style: const TextStyle(color: Color(0xFFAD3427))),
              const SizedBox(height: 20),
              if (_busy) const LinearProgressIndicator()
              else if (phase == 'idle') ...[
                if (!_hasNew) FilledButton(onPressed: () => _run(_getNew), child: const Text('去官网下载新版'))
                else FilledButton(
                  onPressed: () => _run(() async => _channel.publish(await SharedPreferences.getInstance())),
                  child: const Text('暂停旧版并准备本机交接'),
                ),
                TextButton(onPressed: _continue, child: const Text('暂不迁移，继续使用旧版')),
                const Text('继续使用后，如需再次交接，请从系统设置中停止旧版再打开。'),
              ] else ...[
                if (phase != null) FilledButton(
                  onPressed: _hasNew ? () => _run(_channel.openNew) : () => _run(_getNew),
                  child: Text(_hasNew ? '打开新版' : '去官网下载新版'),
                ),
                if (phase == 'ready') TextButton(
                  onPressed: () => _run(() => _channel.cancelHandoff(_status!['session'] as String)),
                  child: const Text('取消交接，恢复旧版'),
                ),
                TextButton(onPressed: _run, child: const Text('重新检查状态')),
                if (phase == 'committed') ...[
                  const Divider(height: 32),
                  if (_rescue == null)
                    TextButton(onPressed: _openRescue, child: const Text('新版的账本找不回来了？导出旧版副本'))
                  else ...[
                    const Text(
                      '只在新版被卸载、清除数据，或账本打不开时使用。副本停在移交那一刻，不含之后在新版记的账和没确认的识别草稿。\n'
                      '在新版「我的 › 备份恢复」里恢复成一本新的仅本机账本。它不会接上原来的同步，也不会和新版已有的账本合并，请避免重复记账。\n'
                      '导出后旧版仍不能记账。文件没有加密，请妥善保管。',
                      style: TextStyle(height: 1.6),
                    ),
                    const SizedBox(height: 12),
                    for (final book in _rescue!)
                      OutlinedButton(
                        onPressed: () => _export(book),
                        child: Text('导出「${book.name}」${book.archived ? '（归档）' : ''}'),
                      ),
                  ],
                ],
              ],
              if (_note.isNotEmpty) Padding(
                padding: const EdgeInsets.only(top: 12),
                child: Text(_note, style: const TextStyle(height: 1.6)),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class HandoffPage extends StatefulWidget {
  const HandoffPage({super.key, required this.manager});
  final DriftLedgerManager manager;

  @override
  State<HandoffPage> createState() => _HandoffPageState();
}

class _HandoffPageState extends State<HandoffPage> with WidgetsBindingObserver {
  bool _busy = false, _idle = false, _committed = false, _needBridge = false;
  String _text = '';
  HandoffPreview? _preview;
  List<LocalLedger> _added = const [];

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_run(_check));
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    unawaited(_preview?.dispose());
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && _added.isEmpty) unawaited(_run(_check));
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await action();
    } catch (e) {
      _text = _failure(e);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _check() async {
    final manager = widget.manager;
    final prior = _preview;
    _preview = null;
    _idle = false;
    _needBridge = false;
    await prior?.dispose();
    await manager.discardCancelledHandoff(_channel);
    final JsonObject status;
    try {
      status = await _channel.status();
    } on PlatformException catch (e) {
      if (e.code != 'unavailable') rethrow;
      _needBridge = true;
      _text = '旧版还不支持交接。请先把旧版更新到过渡版 v0.6.9，直接覆盖安装，不要卸载旧版。装好后打开旧版准备交接，再回到这里。';
      return;
    }
    _idle = status['phase'] == 'idle';
    _committed = status['phase'] == 'committed';
    if (_idle) {
      _text = '请在旧版过渡页点「暂停旧版并准备本机交接」，完成后回到这里。';
      return;
    }
    final ticket = HandoffTicket(status['session'] as String, status['digest'] as String);
    if (await manager.hasHandoff(ticket.session)) {
      _text = '本次交接已经完成。请在「我的账本」逐本核对，服务器账本需登录核验，直连账本需重新配对。';
      return;
    }
    final preview = await manager.previewHandoff(_channel, ticket);
    if (!mounted) return preview.dispose();
    _preview = preview;
    _text = _committed
        ? '旧版已确认移交，请继续完成登记。'
        : '请核对下方账本。确认后旧版将停止记账，原有数据保留。新版已有账本不会合并或覆盖。若已导入过本机副本，请先核对差异。';
  }

  Future<void> _accept() async {
    final preview = _preview!;
    final manager = widget.manager;
    final added = await manager.acceptHandoff(_channel, preview);
    final current = preview.manifest['active'];
    final index = preview.books.indexWhere((b) => b['sourceId'] == current);
    _added = [...added];
    if (index > 0) _added.insert(0, _added.removeAt(index));
    _preview = null;
    _text = '本机账本已接管。请逐本核对金额、图片和草稿，保留旧版。服务器账本需登录后核对，直连账本需扫码配对。';
    await preview.dispose();
    await manager.prefs.setBool('legacy_imported_v1', true);
  }

  @override
  Widget build(BuildContext context) {
    final preview = _preview;
    return PopScope(
      canPop: !_busy,
      child: LedgerPageShell(
        title: '同机交接',
        onBack: _busy ? () {} : () => Navigator.of(context).pop(),
        children: [
          if (_busy) const LinearProgressIndicator(),
          if (_text.isNotEmpty) NoticeBox(_text),
          if (preview != null) ...[
            for (final b in preview.books)
              Padding(
                padding: const EdgeInsets.only(top: 12),
                child: LedgerCard(child: _BookSummary(book: b)),
              ),
            const SizedBox(height: 12),
            PageButton(
              primary: true, label: _committed ? '继续完成接管' : '确认接管，停用旧版记账',
              onTap: _busy ? null : () => _run(_accept),
            ),
          ],
          if (_needBridge)
            PageButton(
              label: '去官网下载旧版过渡包',
              primary: true,
              onTap: _busy ? null : () => _run(() async {
                    if (!await const AppInfoService().openUrl(ProjectLinks.siteUpgrade)) {
                      throw const HandoffError('没能打开浏览器。请在浏览器里访问 orangooo.rexding.cn 下载过渡包。');
                    }
                  }),
            ),
          if (_idle) PageButton(label: '前往旧版准备', primary: true, onTap: _busy ? null : () => _run(_channel.openOld)),
          if (_added.isEmpty)
            PageButton(label: '重新检查交接状态', onTap: _busy ? null : () => _run(_check)),
          for (final ledger in _added)
            PageButton(
              label: '打开「${ledger.name}」${ledger.writable ? '' : '（只读）'}',
              onTap: _busy ? null : () => _run(() => widget.manager.activate(ledger.localId)),
            ),
        ],
      ),
    );
  }
}

class _BookSummary extends StatelessWidget {
  const _BookSummary({required this.book});
  final JsonObject book;

  @override
  Widget build(BuildContext context) {
    final data = book['summary'] as JsonObject;
    final mode = LedgerMode.values.byName(book['mode'] as String);
    final amount = ((data['netCents'] as int) / 100).toStringAsFixed(2);
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      CardTitle('${book['name']} · ${ledgerModeLabel(mode)}${book['state'] == 'archived' ? '（归档）' : ''}'),
      BodyText('${data['bills']} 笔 · 收支净额 $amount 元 · ${data['drafts']} 份草稿'),
      BodyText('本机原图 ${data['originals']} 张 · 待核对原图 ${data['missing']} 张'),
      if (mode == LedgerMode.server) BodyText('待同步记录 ${data['pending']} 条，需重新登录原账号。'),
      if (mode == LedgerMode.p2p) const BodyText('请确认另一台受信设备可协助重新配对。'),
    ]);
  }
}
