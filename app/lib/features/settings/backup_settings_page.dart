import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';

import '../../core/router/app_router.dart';
import '../../core/services/backup_file_service.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_tints.dart';
import '../../core/utils/format.dart';
import '../../core/widgets/candy_widgets.dart';
import '../../ai/ai_preferences.dart';
import '../../data/backup/backup_time.dart';
import '../../data/backup/ledger_backup.dart';
import '../../data/cloud_backup/cloud_backup_controller.dart';
import '../../data/ledgers/ledger_contracts.dart';
import '../../data/ledgers/ledger_providers.dart';
import '../../data/providers.dart';
import '../../sync/convert/auto_backup.dart';
import '../../sync/sync_providers.dart';
import '../ledgers/ledger_widgets.dart';

/// 选备份文件；测试里换成假的，不弹系统选择框。
final backupFilePickerProvider = Provider<Future<({String name, String path})?> Function()>(
  (ref) => BackupFileService.pickBackupFile,
);

/// 把文件存到用户选的位置；测试里换成假的。
final backupFileSaverProvider =
    Provider<Future<bool> Function({required String name, required String sourcePath, String mimeType})>(
      (ref) => BackupFileService.saveFileFromPath,
    );

/// 当前账本转化、并入前的自动备份；没有接入多账本时为空。
final autoBackupsProvider = FutureProvider.autoDispose<List<AutoBackupFile>>((ref) async {
  final LedgerRuntime runtime;
  try {
    runtime = ref.watch(ledgerManagerProvider).active;
  } catch (_) {
    return const [];
  }
  return AutoBackup.list(runtime);
});

/// 一本账的备份与恢复：导出/导入（可选图片）；只有仅本机的账本能被覆盖。
class BackupSettingsPage extends ConsumerStatefulWidget {
  const BackupSettingsPage({super.key});

  @override
  ConsumerState<BackupSettingsPage> createState() => _BackupSettingsPageState();
}

class _BackupSettingsPageState extends ConsumerState<BackupSettingsPage> {
  bool _busy = false;
  String _status = '';

  LedgerBackupService _service() => LedgerBackupService(
        db: ref.read(appDatabaseProvider),
        mediaStore: ref.read(mediaStoreProvider),
      );

  /// 图片多时每十张刷新一次就够了。
  void _progress(String what, int done, int total) {
    if (!mounted || total == 0 || (done % 10 != 0 && done != total)) return;
    setState(() => _status = '$what $done / $total，请不要关闭 App');
  }

  Future<void> _export({required bool includeImages}) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _status = includeImages ? '正在打包账本与图片…' : '正在打包账本数据…';
    });
    // 直连账本缺的原图向其他设备要，不能去找服务器。
    final devices = ref.read(p2pLedgerServiceProvider) == null ? null : ref.read(syncBackendProvider);
    File? tmp;
    final dir = await getTemporaryDirectory();
    final sync = ref.read(syncServiceProvider);
    await sync.init();
    final remote = sync.openOriginalFetcher(dir);
    try {
      final now = DateTime.now();
      String two(int n) => n.toString().padLeft(2, '0');
      final stamp = '${now.year}${two(now.month)}${two(now.day)}-${two(now.hour)}${two(now.minute)}';
      tmp = File(p.join(dir.path, 'orangooo-backup-$stamp.zip'));
      final exported = await _service().exportTo(
        tmp,
        includeImages: includeImages,
        fetchOriginal: devices == null ? remote.fetch : (sha) => devices.fetchOriginal(sha, dir),
        onProgress: (done, total) => _progress('正在打包图片', done, total),
      );
      if (!mounted) return;
      setState(() => _status = '打包好了，选一个地方保存…');
      final saved = await BackupFileService.saveFileFromPath(
        name: includeImages ? '橙团记账-完整备份-$stamp.zip' : '橙团记账-数据备份-$stamp.zip',
        sourcePath: tmp.path,
        mimeType: 'application/zip',
      );
      if (!mounted) return;
      if (!saved) {
        setState(() => _status = Platform.isAndroid ? '没有保存（可能取消了选择）。' : '当前平台不支持保存文件。');
        showAppSnack(context, _status);
        return;
      }
      final missing = exported.missingOriginals;
      if (includeImages && missing == 0) {
        await saveLastFullBackup(ref.read(appDatabaseProvider), now);
        if (!mounted) return;
        ref.invalidate(lastFullBackupProvider);
      }
      setState(() {
        _status = '已导出 ${exported.recordCount} 条记录'
            '${includeImages ? '、${exported.imageCount} 张图片' : '（不含图片）'}'
            '，共 ${(exported.bytes / 1024 / 1024).toStringAsFixed(1)} MB。'
            '${missing > 0 ? '\n有 $missing 张图没拿到原图，只备份了缩略图，这次不算完整备份；${devices == null ? '连上家里的服务器' : '等有原图的手机上线后'}再导一次就能补全。' : ''}';
      });
      showAppSnack(context, missing > 0 ? '备份已保存，但有 $missing 张缺原图' : '备份已保存');
    } catch (e) {
      if (mounted) {
        setState(() => _status = '导出失败：$e');
        showAppSnack(context, '导出失败：$e');
      }
    } finally {
      remote.close();
      try {
        if (tmp != null && await tmp.exists()) await tmp.delete();
      } catch (_) {}
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 恢复成一本新账本；现有账本一律不碰。
  Future<void> _restoreAsNew() async {
    if (_busy) return;
    final LedgerManager manager;
    try {
      manager = ref.read(ledgerManagerProvider);
    } catch (_) {
      showAppSnack(context, '现在还不能恢复为新账本，请重启 App 再试');
      return;
    }
    final picked = await ref.read(backupFilePickerProvider)();
    if (!mounted) return;
    if (picked == null) {
      showAppSnack(context, '没有选择备份文件（或当前平台不支持文件选择）');
      return;
    }
    final file = File(picked.path);
    try {
      await _restoreFile(manager, file);
    } finally {
      try {
        await file.delete();
      } catch (_) {}
    }
  }

  Future<void> _restoreFile(LedgerManager manager, File file) async {
    try {
      final backupName = await LedgerBackupService.readLedgerName(file);
      if (!mounted) return;
      final name = await askName(
        context,
        title: '恢复为一本新账本',
        confirmLabel: '恢复',
        initial: '${backupName.isEmpty ? '我的账本' : backupName}（恢复）',
        message: '会新建一本只存在本机的账本，现有账本都不受影响。如果没有恢复成功，会自动删掉这本没建完的新账本。',
      );
      if (name == null || !mounted) return;
      setState(() {
        _busy = true;
        _status = '正在恢复备份…';
      });
      await _restoreInto(manager, file, name);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 自动备份原件留着，只复制或读取。
  Future<void> _saveAuto(AutoBackupFile backup) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _status = '选一个地方保存…';
    });
    try {
      final at = backup.createdAt;
      String two(int n) => n.toString().padLeft(2, '0');
      final saved = await ref.read(backupFileSaverProvider)(
        name: '橙团记账-自动备份-${at.year}${two(at.month)}${two(at.day)}-${two(at.hour)}${two(at.minute)}.zip',
        sourcePath: backup.file.path,
        mimeType: 'application/zip',
      );
      if (mounted) setState(() => _status = saved ? '自动备份已保存。' : '没有保存（可能取消了选择）。');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Widget _autoCard(AppColors c, List<AutoBackupFile> backups) => _card(
    c,
    Column(
      key: const ValueKey('auto-backups'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '3. 自动备份',
          style: TextStyle(fontSize: 13, fontWeight: FontWeight.w800, color: c.text),
        ),
        const SizedBox(height: 6),
        Text(
          '改同步方式、并入账本之前会自动备份这本账，保留最近 ${AutoBackup.keep} 份。',
          style: TextStyle(fontSize: 11.5, color: c.text2, height: 1.5),
        ),
        for (final (i, b) in backups.indexed) ...[
          const SizedBox(height: 12),
          Text(
            '${fullDateLabel(b.createdAt)} ${timeLabel(b.createdAt)} · ${_size(b.bytes)}',
            style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: c.text),
          ),
          const SizedBox(height: 6),
          PageButton(
            key: ValueKey('auto-restore-$i'),
            label: '恢复为一本新账本',
            icon: Icons.library_add_outlined,
            onTap: _busy ? null : () => _restoreFile(ref.read(ledgerManagerProvider), b.file),
          ),
          const SizedBox(height: 8),
          PageButton(
            key: ValueKey('auto-save-$i'),
            label: '保存到手机文件',
            icon: Icons.save_alt_rounded,
            onTap: _busy ? null : () => _saveAuto(b),
          ),
        ],
      ],
    ),
  );

  static String _size(int bytes) => bytes < 1024 * 1024
      ? '${(bytes / 1024).ceil()} KB'
      : '${(bytes / 1024 / 1024).toStringAsFixed(1)} MB';

  Future<void> _restoreInto(LedgerManager manager, File file, String name) async {
    String? created;
    final LedgerBackupImportResult result;
    try {
      final uuid = const Uuid().v4();
      // 恢复完之前标成「正在加入」，中途被杀也不会当成一本完整的账。
      final ledger = await manager.create(
        name: name,
        mode: LedgerMode.local,
        ledgerUuid: uuid,
        state: LedgerState.joining,
        seed: false,
      );
      created = ledger.localId;
      final runtime = await manager.open(ledger.localId);
      result = await LedgerBackupService(db: runtime.db, mediaStore: runtime.mediaStore).importFile(
        file,
        asNew: RestoreAsNew(ledgerUuid: uuid, name: name),
        onProgress: (done, total) => _progress('正在恢复图片', done, total),
      );
      await manager.setState(ledger.localId, LedgerState.ready);
    } catch (e) {
      if (created != null) {
        try {
          await manager.deleteLocal(created);
        } catch (_) {}
      }
      if (!mounted) return;
      final reason = e is LedgerBackupFormatException ? e.message : '请确认文件完整、手机还有空间，再试一次';
      setState(() => _status = '恢复失败：$reason。现有账本没有变化。');
      showAppSnack(context, '恢复失败：$reason');
      return;
    }
    // 到这里账本已经恢复好了：后面再出什么错，都不能删掉它，也不能说恢复失败。
    if (!mounted) return;
    setState(() {
      _status = '已恢复为新账本「$name」：${result.recordCount} 条记录、${result.imageCount} 张图片。'
          '${result.damagedImages > 0 ? '有 ${result.damagedImages} 个图片文件已损坏，没有恢复。' : ''}';
    });
    final open = await confirmAction(
      context,
      title: '现在打开「$name」？',
      message: '以后也可以在「我的账本」里切换。',
      confirmLabel: '打开',
      danger: false,
    );
    if (!open || !mounted) return;
    try {
      await manager.activate(created);
      if (mounted) context.go(AppRoutes.home);
    } catch (_) {
      if (mounted) showAppSnack(context, '没能打开，请到「我的账本」里再试');
    }
  }

  Future<void> _import() async {
    if (_busy) return;
    if (ref.read(p2pLedgerServiceProvider) != null) {
      showAppSnack(context, '设备直连的账本不能被覆盖，请用「恢复为一本新账本」');
      return;
    }
    final sync = ref.read(syncServiceProvider);
    await sync.init();
    if (!mounted) return;
    if (sync.isServerLedger) {
      showAppSnack(context, '服务器同步的账本不能被覆盖，请用「恢复为一本新账本」');
      return;
    }
    final picked = await ref.read(backupFilePickerProvider)();
    if (!mounted) return;
    if (picked == null) {
      showAppSnack(context, '没有选择备份文件（或当前平台不支持文件选择）');
      return;
    }
    final c = context.colors;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: c.surface,
        title: const Text('导入备份？'),
        content: Text(
          '文件：${picked.name}\n\n'
          '导入会覆盖本机当前的账本记录和 AI 规则/偏好，且无法撤销。\n'
          '建议先导出一份当前数据的备份。\n\n'
          '要继续吗？',
          style: TextStyle(color: c.text, height: 1.5),
        ),
        actions: [
          TextButton(
            key: const ValueKey('backup-import-cancel'),
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const ValueKey('backup-import-confirm'),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('覆盖并导入'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) {
      try {
        await File(picked.path).delete();
      } catch (_) {}
      return;
    }
    setState(() {
      _busy = true;
      _status = '正在恢复备份…';
    });
    // 只有 importFile 本身出错才算导入失败：它返回时账本已经换掉了。
    final LedgerBackupImportResult result;
    try {
      result = await _service().importFile(
        File(picked.path),
        onProgress: (done, total) => _progress('正在恢复图片', done, total),
      );
    } on LedgerBackupFormatException catch (e) {
      if (!mounted) return;
      setState(() => _status = '导入失败：${e.message}');
      showAppSnack(context, '导入失败：${e.message}');
      return;
    } catch (e) {
      if (mounted) {
        setState(() => _status = '导入失败：$e');
        showAppSnack(context, '导入失败：$e');
      }
      return;
    } finally {
      if (mounted) setState(() => _busy = false);
    }
    try {
      await File(picked.path).delete();
    } catch (_) {}
    if (!mounted) return;
    setState(() {
      _status = '已恢复 ${result.recordCount} 条记录、${result.imageCount} 张图片。'
          '${result.damagedImages > 0 ? '有 ${result.damagedImages} 个图片文件已损坏，没有恢复。' : ''}';
    });
    showAppSnack(context, '备份导入完成');
    context.go(AppRoutes.home);
  }

  Widget _card(AppColors c, Widget child) => Container(
        width: double.infinity,
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: c.surface,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: c.border),
          boxShadow: c.shadow1,
        ),
        child: child,
      );

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final autoBackups = ref.watch(autoBackupsProvider).value ?? const <AutoBackupFile>[];
    return Scaffold(
      backgroundColor: c.bg,
      body: SafeArea(
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14),
              child: SizedBox(
                height: 46,
                child: Row(
                  children: [
                    CandyIconButton(
                      icon: Icons.chevron_left_rounded,
                      tooltip: '返回',
                      onTap: () => context.pop(),
                    ),
                    Expanded(
                      child: Center(
                        child: Text(
                          '数据备份与恢复',
                          style: TextStyle(
                            fontSize: 17,
                            fontWeight: FontWeight.w800,
                            color: c.text,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 36),
                  ],
                ),
              ),
            ),
            Expanded(
              child: ListView(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
                children: [
                  Padding(
                    padding: const EdgeInsets.only(bottom: 12),
                    child: PageButton(
                      key: const ValueKey('backup-cloud'),
                      label: '网盘自动备份',
                      icon: Icons.cloud_sync_outlined,
                      primary: true,
                      onTap: () => context.push(AppRoutes.settingsCloudBackup),
                    ),
                  ),
                  // 共用这本账的其他手机在备份时，在这里就能看到。
                  for (final n in ref.watch(otherBackupsProvider).value ?? const <BackupNote>[])
                    Padding(
                      padding: const EdgeInsets.fromLTRB(4, 0, 4, 12),
                      child: Text(
                        n.at == null
                            ? '${n.label}在备份这本账，还没有成功过'
                            : '${n.label}在备份这本账 · 上次成功 ${fullDateLabel(n.at!)} ${timeLabel(n.at!)}',
                        key: ValueKey('backup-other-${n.deviceId}'),
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w700,
                          color: n.stale(DateTime.now()) ? c.warning : c.text2,
                          height: 1.5,
                        ),
                      ),
                    ),
                  _card(
                    c,
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '1. 导出备份',
                          style: TextStyle(fontSize: 13, fontWeight: FontWeight.w800, color: c.text),
                        ),
                        const SizedBox(height: 6),
                        Text(
                          '备份文件包含账本、分类、预算、AI 规则/偏好等数据，可保存到手机文件或网盘。'
                          '完整备份还会包含全部图片；这台手机上没有的原图会从家里的服务器取，图片多时要等几分钟。',
                          style: TextStyle(fontSize: 11.5, color: c.text2, height: 1.5),
                        ),
                        const SizedBox(height: 10),
                        SizedBox(
                          width: double.infinity,
                          child: FilledButton.icon(
                            key: const ValueKey('backup-export-full'),
                            onPressed: _busy ? null : () => _export(includeImages: true),
                            icon: const Icon(Icons.archive_outlined, size: 18),
                            label: const Text('导出完整备份（含图片）'),
                          ),
                        ),
                        const SizedBox(height: 8),
                        SizedBox(
                          width: double.infinity,
                          child: OutlinedButton.icon(
                            key: const ValueKey('backup-export-data'),
                            onPressed: _busy ? null : () => _export(includeImages: false),
                            icon: const Icon(Icons.description_outlined, size: 18),
                            label: const Text('只导出账本数据（不含图片）'),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 12),
                  _card(
                    c,
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '2. 从备份恢复',
                          style: TextStyle(fontSize: 13, fontWeight: FontWeight.w800, color: c.text),
                        ),
                        const SizedBox(height: 6),
                        Text(
                          '一般选「恢复为一本新账本」，现有账本不受影响。',
                          style: TextStyle(fontSize: 11.5, color: c.text2, height: 1.5),
                        ),
                        const SizedBox(height: 10),
                        SizedBox(
                          width: double.infinity,
                          child: FilledButton.icon(
                            key: const ValueKey('backup-restore-new'),
                            onPressed: _busy ? null : _restoreAsNew,
                            icon: const Icon(Icons.library_add_outlined, size: 18),
                            label: const Text('恢复为一本新账本'),
                          ),
                        ),
                        const SizedBox(height: 12),
                        Text(
                          '也可以覆盖这本账，用于换机：会换掉这本账现在的全部数据，只有仅本机的账本可以这样做。'
                          '服务器同步的账本换手机时，登录同一个账号再下载就行，不用备份。',
                          style: TextStyle(fontSize: 11.5, color: c.text2, height: 1.5),
                        ),
                        const SizedBox(height: 10),
                        SizedBox(
                          width: double.infinity,
                          child: OutlinedButton.icon(
                            key: const ValueKey('backup-import'),
                            onPressed: _busy ? null : _import,
                            icon: const Icon(Icons.restore_rounded, size: 18),
                            label: const Text('覆盖这本账'),
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (autoBackups.isNotEmpty) ...[
                    const SizedBox(height: 12),
                    _autoCard(c, autoBackups),
                  ],
                  if (_status.isNotEmpty) ...[
                    const SizedBox(height: 12),
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: c.pTint,
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(color: c.pLine),
                      ),
                      child: Row(
                        children: [
                          if (_busy)
                            const Padding(
                              padding: EdgeInsets.only(right: 8),
                              child: SizedBox(
                                width: 14,
                                height: 14,
                                child: CircularProgressIndicator(strokeWidth: 2),
                              ),
                            ),
                          Expanded(
                            child: Text(
                              _status,
                              key: const ValueKey('backup-status'),
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w700,
                                color: c.pInk,
                                height: 1.45,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                  const SizedBox(height: 12),
                  Text(
                    '提示：备份文件未加密，包含你的账单和图片，请妥善保管，不要发给不可信的人。',
                    style: TextStyle(fontSize: 11, color: c.text2, height: 1.5),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
