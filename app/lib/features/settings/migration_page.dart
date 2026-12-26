import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../../core/services/app_info_service.dart';
import '../../core/services/app_news.dart';
import '../../core/services/backup_file_service.dart';
import '../../core/theme/theme_controller.dart';
import '../../data/backup/ledger_migration.dart';
import '../../data/ledgers/ledger_preferences.dart';
import '../../data/ledgers/ledger_providers.dart';
import '../ledgers/ledger_widgets.dart';

/// 换独立新版本时，一次把全部账本和图片打包出来。
///
/// 旧版自动更新下载到新包时，新包会作为另一个 App 并行安装，旧版数据不会自动带过去；
/// 这个页面负责生成迁移包并交给新版。新版要登记
/// `cn.rexding.tuantuan.action.RECEIVE_MIGRATION` 才收得到，见 PackageUpdate.kt。
class MigrationPage extends ConsumerStatefulWidget {
  const MigrationPage({super.key});

  @override
  ConsumerState<MigrationPage> createState() => _MigrationPageState();
}

class _MigrationPageState extends ConsumerState<MigrationPage> {
  bool _busy = false;
  String _status = '';
  String _tone = '';

  Future<void> _run({required bool saveOnly}) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _status = '正在准备全部账本和图片…';
      _tone = '';
    });
    File? target;
    var sent = false;
    try {
      final service = ref.read(appInfoServiceProvider);
      final next = ref.read(appNewsProvider).nextPackage;
      // 先看有没有新版，免得打包半天才发现没处可交。
      if (!saveOnly && !await service.canReceiveMigration(next)) {
        if (!mounted) return;
        setState(() {
          _status = '这台手机上还没有装能接收账本的新版。装好后再点，或者先「保存迁移文件到手机」。';
          _tone = 'warn';
        });
        return;
      }
      final info = await service.load();
      final manager = ref.read(ledgerManagerProvider);
      final prefs = LedgerPreferences.baseOf(
        ref.read(sharedPreferencesProvider),
      );
      final dir = Directory(
        p.join((await getTemporaryDirectory()).path, 'migration'),
      );
      if (await dir.exists()) {
        // 上次交出去的临时文件已经没用；系统缓存也可能被清过。
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      }
      await dir.create(recursive: true);
      final now = DateTime.now();
      String two(int n) => n.toString().padLeft(2, '0');
      final stamp =
          '${now.year}${two(now.month)}${two(now.day)}-${two(now.hour)}${two(now.minute)}';
      target = File(p.join(dir.path, 'orangooo-migration-$stamp.zip'));
      final export =
          await LedgerMigrationService(
            manager: manager,
            prefs: prefs,
            sourcePackage: info.packageName,
            sourceVersion: info.version,
          ).exportTo(
            target,
            onProgress: (ledgerDone, ledgerTotal, name, imageDone, imageTotal) {
              if (!mounted) return;
              final images = imageTotal > 0
                  ? '，图片 $imageDone / $imageTotal'
                  : '';
              setState(
                () => _status =
                    '正在打包「$name」· 账本 $ledgerDone / $ledgerTotal$images',
              );
            },
          );
      if (!mounted) return;
      final summary =
          '已打包 ${export.ledgerCount} 本账、${export.recordCount} 条记录、${export.imageCount} 张图片，'
          '共 ${(export.bytes / 1024 / 1024).toStringAsFixed(1)} MB。'
          '${export.skippedLedgers.isEmpty ? '' : '\n有 ${export.skippedLedgers.length} 本还没传完或正在处理，这次没有打包：${export.skippedLedgers.join('、')}。'}'
          '${export.missingOriginals > 0 ? '\n有 ${export.missingOriginals} 张原图这台手机上没有，只带了缩略图；连上家里的服务器或等有原图的手机上线后再试一次可以补全。' : ''}';

      if (saveOnly) {
        setState(() => _status = '打包好了，正在让你选择保存位置…');
        final saved = await BackupFileService.saveFileFromPath(
          name: '橙团记账-迁移备份-$stamp.zip',
          sourcePath: target.path,
          mimeType: 'application/zip',
        );
        if (!mounted) return;
        setState(() {
          _status = saved
              ? '$summary\n已保存迁移文件。新版安装后，在它的「从旧版导入」里选这个文件。'
              : '没有保存（可能取消了选择）。';
          _tone = saved ? 'ok' : 'warn';
        });
        return;
      }

      setState(() => _status = '打包好了，正在交给新版…');
      sent = await service.sendMigration(path: target.path, packageName: next);
      if (!mounted) return;
      setState(() {
        _status = sent
            ? '$summary\n已交给新版。在新版里核对账目无误后，再卸载旧版。'
            : '$summary\n没能交给新版。可以改用「保存迁移文件到手机」，再在新版里选这个文件导入。';
        _tone = sent ? 'ok' : 'warn';
      });
    } catch (e) {
      if (mounted) {
        setState(() {
          _status = '打包失败：$e';
          _tone = 'warn';
        });
      }
    } finally {
      // 里面有账单和 AI 密钥，除了新版正要读的那份，都不留在缓存里。
      if (!sent) {
        try {
          await target?.delete();
        } catch (_) {}
      }
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final news = ref.watch(appNewsProvider);
    final ledgerCount = ref.watch(ledgerManagerProvider).ledgers.length;
    return ListenableBuilder(
      listenable: news,
      builder: (context, _) {
        final tone = _tone == 'ok'
            ? NoticeTone.success
            : _tone == 'warn'
            ? NoticeTone.warning
            : NoticeTone.info;
        return LedgerPageShell(
          title: '迁移到新版',
          children: [
            LedgerCard(
              highlight: true,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const CardTitle('把账本带到新版'),
                  const SizedBox(height: 6),
                  BodyText(
                    '新版会以独立的 App 安装，和现在这个旧版并存，不会自动读到旧版里的账本。'
                    '点下面的按钮会把本机全部账本、图片和部分设置打包成一个迁移文件，交给新版导入；'
                    '导入完成后新版会提示卸载旧版。',
                  ),
                  const SizedBox(height: 8),
                  BodyText(
                    '当前本机有 $ledgerCount 本账。迁移文件里包含账单、图片和你的设置（包括自己填的 AI 密钥），只交给新版或自己保存，不要发给别人。',
                  ),
                  const SizedBox(height: 14),
                  if (_status.isNotEmpty) ...[
                    NoticeBox(_status, tone: tone),
                    const SizedBox(height: 10),
                  ],
                  PageButton(
                    key: const ValueKey('migration-share'),
                    label: _busy ? '正在打包…' : '打包全部账本并交给新版',
                    icon: Icons.send_rounded,
                    primary: true,
                    onTap: _busy ? null : () => _run(saveOnly: false),
                  ),
                  const SizedBox(height: 8),
                  PageButton(
                    key: const ValueKey('migration-save'),
                    label: '保存迁移文件到手机',
                    icon: Icons.save_alt_rounded,
                    onTap: _busy ? null : () => _run(saveOnly: true),
                  ),
                  if (news.newAppInstalled) ...[
                    const SizedBox(height: 8),
                    PageButton(
                      key: const ValueKey('migration-open-new'),
                      label: '打开新版',
                      icon: Icons.open_in_new_rounded,
                      onTap: () => news.openNewApp(),
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(height: 14),
            const NoticeBox(
              '如果新版已经装好但还没迁移：先在这里打包并交给新版，等新版显示导入成功、账目核对无误，再卸载旧版。旧版卸载后本机数据会一起删掉。',
            ),
          ],
        );
      },
    );
  }
}
