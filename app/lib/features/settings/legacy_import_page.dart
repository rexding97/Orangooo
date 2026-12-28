import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/services/app_info_service.dart';
import '../../core/services/backup_file_service.dart';
import '../../core/theme/app_themes.dart';
import '../../core/theme/theme_controller.dart';
import '../../data/backup/ledger_backup.dart';
import '../../data/backup/legacy_import.dart';
import '../../data/ledgers/ledger_contracts.dart';
import '../../data/ledgers/ledger_manager.dart';
import '../../data/ledgers/ledger_providers.dart';
import '../ledgers/ledger_widgets.dart';
import 'handoff_page.dart';

class LegacyImportPage extends ConsumerStatefulWidget {
  const LegacyImportPage({super.key});

  @override
  ConsumerState<LegacyImportPage> createState() => _LegacyImportPageState();
}

class _LegacyImportPageState extends ConsumerState<LegacyImportPage> with WidgetsBindingObserver {
  LegacyImport? _preview;
  bool _busy = false;
  bool _appearance = false;
  String _message = '';
  bool _done = false;
  List<LocalLedger> _imported = const [];

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_receive());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) unawaited(_receive());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    if (!_busy) unawaited(_remove(_preview?.file));
    super.dispose();
  }

  static Future<void> _remove(File? file) async {
    try {
      await file?.delete();
    } on FileSystemException {
      // 仅处理系统选择器或接收通道返回的缓存副本。
    }
  }

  Future<void> _receive({bool pick = false}) async {
    if (_busy) return;
    setState(() => _busy = true);
    File? file;
    try {
      final path = pick
          ? (await BackupFileService.pickBackupFile())?.path
          : await LegacyHandoff.takeFile();
      if (path == null) return;
      file = File(path);
      if (!mounted) return;
      final preview = await LegacyImport.preview(
        file, existingNames: ref.read(ledgerManagerProvider).ledgers.map((e) => e.name),
      );
      if (!mounted) return;
      final old = _preview;
      _preview = preview;
      _done = false;
      _message = '';
      _appearance = false;
      if (old?.file.path != path) await _remove(old?.file);
    } catch (e) {
      _message = e is LedgerBackupFormatException ? e.message : '读取失败，请重新交给新版或选择迁移文件。';
      _done = false;
      await _remove(file);
      await _remove(_preview?.file);
      _preview = null;
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      } else {
        await _remove(file);
        await _remove(_preview?.file);
      }
    }
  }

  Future<void> _restore(LegacyImport preview) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _message = '';
    });
    try {
      final manager = ref.read(ledgerManagerProvider) as DriftLedgerManager;
      final (:bills, :imported) = await preview.restore(manager);
      _imported = imported;
      _done = true;
      _preview = null;
      _message = '已导入 ${preview.entries.length} 本账、$bills 笔账单。核对金额和图片后再考虑卸载旧版。';
      if (preview.skipped.isNotEmpty || preview.entries.any((e) => e.missing > 0)) {
        _message += '仍有跳过的账本或缺失的原图，请保留旧版。';
      }
      await _remove(preview.file);
      try {
        await manager.prefs.setBool('legacy_imported_v1', true);
        if (mounted) ref.invalidate(legacyInstalledProvider);
        if (mounted && _appearance) {
          final controller = ref.read(themeControllerProvider.notifier);
          if (appThemeSpecs.containsKey(preview.theme)) await controller.setTheme(preview.theme!);
          if (preview.followSystem != null) await controller.setFollowSystem(preview.followSystem!);
        }
      } catch (_) {
        _message += '部分设置没有保存，账本已导入。';
      }
    } catch (e) {
      _message = e is LedgerBackupFormatException ? e.message
          : e is StateError && e.message.startsWith('这份文件已经导入过')
          ? e.message : '导入失败，请核对迁移文件和手机剩余空间，现有账本不受影响。';
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      } else {
        await _remove(preview.file);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final preview = _preview;
    return PopScope(
      canPop: !_busy,
      child: LedgerPageShell(
        title: '从旧版导入',
        onBack: _busy ? () {} : null,
        children: [
          if (preview == null && !_done && ref.watch(ledgerManagerProvider) is DriftLedgerManager) ...[
            const CardTitle('同机交接'),
            const BodyText('需要旧版过渡包。保留账本编号、未同步改动和草稿，本机搬运无需联网。'),
            PageButton(
              label: '检查旧版并接管账本',
              primary: true,
              onTap: _busy ? null : () => Navigator.of(context).push(MaterialPageRoute<void>(
                builder: (_) => HandoffPage(manager: ref.read(ledgerManagerProvider) as DriftLedgerManager),
              )),
            ),
            const SizedBox(height: 20),
          ],
          const CardTitle('导入旧格式副本'),
          const NoticeBox('每本账都会新增为仅本机账本。旧版数据保留，服务器同步、设备直连和系统权限需重新设置。请先在旧版处理未入账的草稿。'),
          const SizedBox(height: 12),
          if (_message.isNotEmpty) ...[
            NoticeBox(_message, tone: _done ? NoticeTone.success : NoticeTone.warning),
            const SizedBox(height: 12),
          ],
          if (_done)
            for (final ledger in _imported.where((e) => e.writable)) ...[
              PageButton(
                label: '打开「${ledger.name}」',
                primary: true,
                onTap: _busy ? null : () async {
                  setState(() => _busy = true);
                  try {
                    await ref.read(ledgerManagerProvider).activate(ledger.localId);
                  } catch (_) {
                    _message = '已导入，暂时无法打开。可在「我的账本」里重试。';
                  } finally {
                    if (mounted) setState(() => _busy = false);
                  }
                },
              ),
              const SizedBox(height: 10),
            ],
          if (preview != null) ...[
            LedgerCard(
              highlight: true,
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                CardTitle('将新增 ${preview.entries.length} 本账'),
                for (final e in preview.entries) ...[
                  const SizedBox(height: 8),
                  BodyText('${e.name}${e.archived ? '（归档）' : ''} · ${e.records} 条记录 · ${e.images} 张图'
                      '${e.missing == 0 ? '' : '，缺 ${e.missing} 张原图'}'),
                ],
                if (preview.skipped.isNotEmpty)
                  NoticeBox('旧版未打包：${preview.skipped.join('、')}', tone: NoticeTone.warning),
                if (preview.followSystem != null || appThemeSpecs.containsKey(preview.theme))
                  CheckboxListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('同时应用旧版内置主题和跟随系统设置'),
                    value: _appearance,
                    onChanged: _busy ? null : (v) => setState(() => _appearance = v ?? false),
                  ),
                const SizedBox(height: 12),
                PageButton(
                  key: const ValueKey('legacy-confirm'),
                  label: _busy ? '正在导入…' : '确认导入',
                  primary: true,
                  onTap: _busy ? null : () => _restore(preview),
                ),
              ]),
            ),
            const SizedBox(height: 12),
          ],
          if (ref.watch(legacyInstalledProvider).value ?? false) ...[
            PageButton(
              label: '打开旧版，打包并交给新版',
              primary: preview == null,
              onTap: _busy ? null : () async {
                if (!await LegacyHandoff.openOldApp() && mounted) {
                  setState(() {
                    _done = false;
                    _message = '无法打开旧版，请改为选择迁移文件。';
                  });
                }
              },
            ),
            const SizedBox(height: 8),
          ],
          PageButton(
            label: '选择旧版保存的迁移文件',
            icon: Icons.folder_open_rounded,
            onTap: _busy ? null : () => _receive(pick: true),
          ),
          const SizedBox(height: 12),
          const BodyText('只选择自己从旧版导出的迁移文件。文件可能含私人配置，请妥善保管。登录信息和 AI 密钥不会自动导入。'),
        ],
      ),
    );
  }
}
