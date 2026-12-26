import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/router/app_router.dart';
import '../../core/services/app_info_service.dart';
import '../../core/services/app_news.dart';
import '../../core/theme/app_colors.dart';
import '../../core/widgets/candy_widgets.dart';
import '../ledgers/ledger_widgets.dart';
import '../settings/settings_widgets.dart';
import 'note_body.dart';

/// 版本更新：看新版本改了什么，在 App 里下载安装，也能翻以前的更新。
class UpdatePage extends ConsumerStatefulWidget {
  const UpdatePage({super.key});

  @override
  ConsumerState<UpdatePage> createState() => _UpdatePageState();
}

class _UpdatePageState extends ConsumerState<UpdatePage> {
  late final AppNews _news = ref.read(appNewsProvider);

  /// 点开看内容的版本；没动过时只展开现在这一版。
  final _toggled = <String>{};

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      await _news.load();
      await _news.markUpdateSeen();
      // 进来就是想看有没有新的：没有内容可看，或上次没查成，就查一次。
      if (mounted && (_news.feed == null || _news.checkedAt == null)) await _news.check();
    });
  }

  Future<void> _open(String url) async {
    if (await ref.read(appInfoServiceProvider).openUrl(url) || !mounted) return;
    await Clipboard.setData(ClipboardData(text: url));
    if (mounted) showAppSnack(context, '打不开浏览器，网址已复制');
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: _news,
    builder: (context, _) {
      final newer = _news.newer;
      final older = [
        for (final n in _news.changelog)
          if (!_news.newerNotes.contains(n)) n,
      ];
      return LedgerPageShell(
        title: '版本更新',
        children: [
          newer == null ? _upToDate() : _newVersion(newer),
          const SizedBox(height: 14),
          SettingsMenuGroup(children: [_autoRow()]),
          if (older.isNotEmpty) ...[
            const SizedBox(height: 14),
            const SettingsSectionTitle('更新记录'),
            for (final n in older) Padding(padding: const EdgeInsets.only(bottom: 8), child: _note(n)),
            Center(
              child: TextButton(
                key: const ValueKey('update-older'),
                onPressed: () => _open(ProjectLinks.changelog),
                child: const Text('更早的版本'),
              ),
            ),
          ],
        ],
      );
    },
  );

  Widget _upToDate() {
    final version = _news.version.isEmpty ? '开发版' : 'v${_news.version}';
    final failed = _news.checkError.isNotEmpty;
    return StatusBlock(
      icon: failed ? Icons.cloud_off_rounded : Icons.verified_outlined,
      title: _news.checking
          ? '正在检查…'
          : failed
          ? _news.checkError
          : _news.checkedAt == null
          ? '现在是 $version'
          : '已经是最新版本 $version',
      text: _news.checkedAt == null ? null : '上次检查：${_when(_news.checkedAt!)}',
      children: [
        PageButton(
          key: const ValueKey('update-check'),
          label: '检查更新',
          icon: Icons.refresh_rounded,
          onTap: _news.checking ? null : _news.check,
        ),
      ],
    );
  }

  static String _when(DateTime t) {
    final now = DateTime.now();
    String two(int n) => '$n'.padLeft(2, '0');
    final time = '${two(t.hour)}:${two(t.minute)}';
    return DateUtils.isSameDay(t, now) ? '今天 $time' : '${t.month}月${t.day}日 $time';
  }

  Widget _newVersion(AppRelease release) {
    final c = context.colors;
    final notes = _news.newerNotes;
    return LedgerCard(
      highlight: true,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  '新版本 v${release.version}',
                  style: TextStyle(fontSize: 18, fontWeight: FontWeight.w900, color: c.text),
                ),
              ),
              if (release.date.isNotEmpty) BodyText(release.date),
            ],
          ),
          BodyText('现在是 v${_news.version}'),
          for (final n in notes) ...[
            if (notes.length > 1) ...[
              const SizedBox(height: 10),
              BodyText('v${n.version}', strong: true),
            ],
            const SizedBox(height: 4),
            NoteBody(n.body),
          ],
          const SizedBox(height: 14),
          ..._actions(release),
        ],
      ),
    );
  }

  List<Widget> _actions(AppRelease release) {
    if (!release.hasPackage) {
      return [
        PageButton(
          key: const ValueKey('update-browser'),
          label: '去下载页面',
          primary: true,
          onTap: () => _open(release.url),
        ),
      ];
    }
    final c = context.colors;
    final skipped = _news.toAnnounce == null;
    return switch (_news.step) {
      UpdateStep.downloading => [
        Row(
          children: [
            Expanded(
              child: ClipRRect(
                borderRadius: BorderRadius.circular(99),
                child: LinearProgressIndicator(
                  minHeight: 8,
                  value: _news.progress,
                  color: c.primary,
                  backgroundColor: c.surface2,
                ),
              ),
            ),
            const SizedBox(width: 10),
            BodyText('${(_news.progress * 100).floor()}%', strong: true),
          ],
        ),
        const SizedBox(height: 6),
        const BodyText('可以先去记账，下好了会打开安装界面。'),
        const SizedBox(height: 10),
        PageButton(key: const ValueKey('update-cancel'), label: '取消下载', onTap: _news.cancelDownload),
      ],
      UpdateStep.ready || UpdateStep.waitingPermission => [
        NoticeBox(
          _news.step == UpdateStep.waitingPermission
              ? '请在系统页面里打开「允许来自此来源的应用」，回来会接着安装。'
              : _news.isCrossPackage
              ? '下好了。这是独立安装的新版本，会保留旧版，装好后按提示把账本迁过去。'
              : '下好了。安装时系统会再问一次，账本和设置都留着。',
          tone: _news.step == UpdateStep.ready
              ? NoticeTone.success
              : NoticeTone.warning,
        ),
        const SizedBox(height: 10),
        PageButton(
          key: const ValueKey('update-install'),
          label: _news.isCrossPackage ? '安装新版' : '安装',
          primary: true,
          onTap: _news.install,
        ),
      ],
      UpdateStep.newAppInstalled => [
        const NoticeBox(
          '新版已经装好了。它是独立的 App，旧版里的账本不会自动过去；点下面把账本和图片一次交给新版，导入成功后就可以卸载旧版。',
          tone: NoticeTone.success,
        ),
        const SizedBox(height: 10),
        PageButton(
          key: const ValueKey('update-migrate'),
          label: '迁移数据到新版',
          icon: Icons.move_up_rounded,
          primary: true,
          onTap: () => context.push(AppRoutes.settingsMigrate),
        ),
        const SizedBox(height: 8),
        PageButton(
          key: const ValueKey('update-open-new'),
          label: '打开新版',
          icon: Icons.open_in_new_rounded,
          onTap: () => _news.openNewApp(),
        ),
      ],
      UpdateStep.idle || UpdateStep.failed => [
        if (_news.step == UpdateStep.failed) ...[
          NoticeBox(_news.failure, tone: NoticeTone.warning),
          const SizedBox(height: 10),
        ],
        PageButton(
          key: const ValueKey('update-download'),
          label: '下载并安装（${release.sizeLabel}）',
          primary: true,
          onTap: _news.download,
        ),
        const SizedBox(height: 8),
        if (_news.step == UpdateStep.failed)
          PageButton(key: const ValueKey('update-site'), label: '用浏览器下载', onTap: () => _open(release.url))
        else if (!skipped)
          PageButton(key: const ValueKey('update-skip'), label: '这一版先不提醒', onTap: _news.skipNewer),
      ],
    };
  }

  Widget _autoRow() {
    final c = context.colors;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '自动检查更新和公告',
                  style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w800, color: c.text),
                ),
                const SizedBox(height: 2),
                Text(
                  '打开 App 时到官网看一眼，一天最多一次，不带任何账单和身份信息',
                  style: TextStyle(fontSize: 9.5, fontWeight: FontWeight.w600, color: c.text2),
                ),
              ],
            ),
          ),
          const SizedBox(width: 10),
          CandySwitch(
            key: const ValueKey('update-auto'),
            label: '自动检查更新和公告',
            value: _news.auto,
            onChanged: _news.setAuto,
          ),
        ],
      ),
    );
  }

  Widget _note(ReleaseNote n) {
    final c = context.colors;
    final current = n.version == _news.version;
    final open = current != _toggled.contains(n.version);
    return LedgerCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Semantics(
            button: true,
            expanded: open,
            child: InkWell(
              key: ValueKey('update-note-${n.version}'),
              onTap: () => setState(() => _toggled.remove(n.version) || _toggled.add(n.version)),
              child: Row(
                children: [
                  CardTitle('v${n.version}'),
                  const SizedBox(width: 8),
                  if (current) const CandyTag('现在用的'),
                  const Spacer(),
                  BodyText(n.date),
                  Icon(open ? Icons.expand_less_rounded : Icons.expand_more_rounded, size: 20, color: c.text2),
                ],
              ),
            ),
          ),
          if (open) ...[const SizedBox(height: 4), NoteBody(n.body)],
        ],
      ),
    );
  }
}
