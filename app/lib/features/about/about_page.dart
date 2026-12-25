import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/services/app_info_service.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_tints.dart';
import '../../core/widgets/candy_widgets.dart';
import '../../core/widgets/themed_svg.dart';
import '../ledgers/ledger_widgets.dart' show NoticeBox, PageButton;
import '../settings/settings_widgets.dart';

/// 关于橙团记账：版本与更新、数据去向、项目链接和许可。
class AboutPage extends ConsumerStatefulWidget {
  const AboutPage({super.key});

  @override
  ConsumerState<AboutPage> createState() => _AboutPageState();
}

class _AboutPageState extends ConsumerState<AboutPage> {
  static const _checkHint = '到 GitHub 看看有没有新的安装包';

  bool _checking = false;
  String _updateStatus = _checkHint;
  AppRelease? _newer;

  Future<void> _open(String url) async {
    final opened = await ref.read(appInfoServiceProvider).openUrl(url);
    if (opened || !mounted) return;
    await Clipboard.setData(ClipboardData(text: url));
    if (mounted) showAppSnack(context, '打不开浏览器，网址已复制');
  }

  Future<void> _checkUpdate() async {
    if (_checking) return;
    final newer = _newer;
    if (newer != null) return _open(newer.url);
    setState(() {
      _checking = true;
      _updateStatus = '正在检查…';
    });
    final service = ref.read(appInfoServiceProvider);
    AppRelease? found;
    String status;
    try {
      final info = await ref.read(appInfoProvider.future);
      final latest = await service.latestRelease();
      if (latest == null) {
        status = '还没有发布过安装包';
      } else if (latest.isNewerThan(info.version)) {
        found = latest;
        status = '有新版本 v${latest.version}，点这里去下载';
      } else if (info.version.isEmpty) {
        status = '最新的是 v${latest.version}';
      } else {
        status = '已经是最新版本';
      }
    } catch (_) {
      status = '没连上 GitHub，点这里再试一次';
    }
    if (!mounted) return;
    setState(() {
      _checking = false;
      _newer = found;
      _updateStatus = status;
    });
  }

  Future<void> _copyVersion(AppInfo info) async {
    await Clipboard.setData(ClipboardData(text: '橙团记账 ${info.fullLabel}'));
    if (mounted) showAppSnack(context, '版本号已复制，反馈问题时可以贴上');
  }

  void _showQr(_QrCode qr) => showCandySheet<void>(
    context,
    builder: (_) =>
        _QrSheet(qr: qr, onSave: () => ref.read(appInfoServiceProvider).saveImageToAlbum(qr.asset, qr.fileName)),
  );

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final info = ref.watch(appInfoProvider).value ?? const AppInfo();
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
                    CandyIconButton(icon: Icons.chevron_left_rounded, tooltip: '返回', onTap: () => context.pop()),
                    Expanded(
                      child: Center(
                        child: Text(
                          '关于橙团记账',
                          style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800, color: c.text),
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
                  _Hero(info: info, onCopyVersion: () => _copyVersion(info)),
                  const SizedBox(height: 16),
                  const SettingsSectionTitle('版本'),
                  SettingsMenuGroup(
                    children: [
                      SettingsMenuRow(
                        key: const ValueKey('about-check-update'),
                        icon: _newer == null ? Icons.refresh_rounded : Icons.download_rounded,
                        title: '检查更新',
                        subtitle: _updateStatus,
                        onTap: _checking ? null : _checkUpdate,
                      ),
                      SettingsMenuRow(
                        key: const ValueKey('about-changelog'),
                        icon: Icons.history_rounded,
                        title: '更新内容',
                        subtitle: '每个版本加了什么、修了什么',
                        onTap: () => _open(ProjectLinks.changelog),
                      ),
                    ],
                  ),
                  const SizedBox(height: 14),
                  const SettingsSectionTitle('你的数据去了哪里'),
                  SettingsMenuGroup(
                    children: [
                      const _DataFacts(),
                      SettingsMenuRow(
                        key: const ValueKey('about-privacy'),
                        icon: Icons.shield_outlined,
                        title: '完整的隐私说明',
                        subtitle: '各项权限的用途，以及每种数据会发到哪里',
                        onTap: () => _open(ProjectLinks.privacy),
                      ),
                    ],
                  ),
                  const SizedBox(height: 14),
                  const SettingsSectionTitle('项目'),
                  SettingsMenuGroup(
                    children: [
                      SettingsMenuRow(
                        key: const ValueKey('about-guide'),
                        icon: Icons.auto_stories_outlined,
                        title: '它是怎么工作的',
                        subtitle: '图记、助手、文件导入和同步的图解',
                        onTap: () => _open(ProjectLinks.guide),
                      ),
                      SettingsMenuRow(
                        key: const ValueKey('about-repo'),
                        icon: Icons.code_rounded,
                        title: '源代码',
                        subtitle: ProjectLinks.repo.replaceFirst('https://', ''),
                        onTap: () => _open(ProjectLinks.repo),
                      ),
                      SettingsMenuRow(
                        key: const ValueKey('about-issues'),
                        icon: Icons.chat_bubble_outline_rounded,
                        title: '反馈问题',
                        subtitle: '内容所有人可见，截图前请遮住金额和个人信息',
                        onTap: () => _open(ProjectLinks.issues),
                      ),
                    ],
                  ),
                  const SizedBox(height: 14),
                  const SettingsSectionTitle('联系与支持'),
                  SettingsMenuGroup(
                    children: [
                      SettingsMenuRow(
                        key: const ValueKey('about-contact'),
                        icon: Icons.person_add_alt_rounded,
                        title: '联系作者',
                        subtitle: '加微信聊聊建议和问题',
                        onTap: () => _showQr(_contactQr),
                      ),
                      SettingsMenuRow(
                        key: const ValueKey('about-donate'),
                        icon: Icons.local_cafe_outlined,
                        title: '请作者喝杯奶茶',
                        subtitle: '自愿捐赠，不捐也能用全部功能',
                        onTap: () => _showQr(_donateQr),
                      ),
                    ],
                  ),
                  const SizedBox(height: 14),
                  const SettingsSectionTitle('许可'),
                  SettingsMenuGroup(
                    children: [
                      SettingsMenuRow(
                        key: const ValueKey('about-license'),
                        icon: Icons.balance_rounded,
                        title: '使用许可',
                        subtitle: '个人和家庭免费使用，商用需要作者授权',
                        onTap: () => _open(ProjectLinks.license),
                      ),
                      SettingsMenuRow(
                        key: const ValueKey('about-third-party'),
                        icon: Icons.extension_outlined,
                        title: '第三方组件',
                        subtitle: '用到的开源组件和它们的许可',
                        onTap: () => showLicensePage(
                          context: context,
                          applicationName: '橙团记账',
                          applicationVersion: info.fullLabel,
                          applicationIcon: const Padding(padding: EdgeInsets.all(8), child: ChengtuanLogo(size: 56)),
                          applicationLegalese: '文字识别使用百度 PP-OCRv6 模型（Apache-2.0）和 ONNX Runtime（MIT）。配对扫码使用 Google ML Kit，它不是开源组件，适用 Google 的条款。',
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 18),
                  Text(
                    '为自己和家人记账而做，也送给需要它的你',
                    textAlign: TextAlign.center,
                    style: TextStyle(fontSize: 10, fontWeight: FontWeight.w600, color: c.text2),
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

/// 打开「联系作者」的二维码。
Future<void> showContactSheet(BuildContext context, WidgetRef ref) => showCandySheet<void>(
  context,
  builder: (_) => _QrSheet(
    qr: _contactQr,
    onSave: () => ref.read(appInfoServiceProvider).saveImageToAlbum(_contactQr.asset, _contactQr.fileName),
  ),
);

/// 打开「请作者喝杯奶茶」的收款码。别的页面提到开发者自费提供的服务时也用它。
Future<void> showDonateSheet(BuildContext context, WidgetRef ref) => showCandySheet<void>(
  context,
  builder: (_) => _QrSheet(
    qr: _donateQr,
    onSave: () => ref.read(appInfoServiceProvider).saveImageToAlbum(_donateQr.asset, _donateQr.fileName),
  ),
);

/// 作者自费提供的服务：说明一句，再给联系和捐赠的入口。
class SponsorNote extends ConsumerWidget {
  const SponsorNote(this.text, {super.key, this.buttonKey, this.contactKey});

  final String text;
  final Key? buttonKey;
  final Key? contactKey;

  @override
  Widget build(BuildContext context, WidgetRef ref) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      NoticeBox('$text\n如果它帮到了你，欢迎请作者喝杯奶茶，帮忙分担一点开销。不捐也照常能用。'),
      const SizedBox(height: 8),
      PageButton(
        key: contactKey,
        label: '联系作者',
        icon: Icons.person_add_alt_rounded,
        onTap: () => showContactSheet(context, ref),
      ),
      const SizedBox(height: 8),
      PageButton(
        key: buttonKey,
        label: '请作者喝杯奶茶',
        icon: Icons.local_cafe_outlined,
        onTap: () => showDonateSheet(context, ref),
      ),
    ],
  );
}

class _QrCode {
  const _QrCode({required this.asset, required this.fileName, required this.title, required this.note});

  final String asset;
  final String fileName;
  final String title;
  final String note;
}

// 作者本人的二维码。自己改版发布时请换成自己的，或去掉「联系与支持」。
const _contactQr = _QrCode(
  asset: 'assets/about/wechat_contact.jpg',
  fileName: '橙团记账-联系作者.jpg',
  title: '联系作者',
  note: '加好友时请注明「橙团记账」',
);
const _donateQr = _QrCode(
  asset: 'assets/about/wechat_donate.jpg',
  fileName: '橙团记账-捐赠.jpg',
  title: '请作者喝杯奶茶',
  note: '金额随意，全凭心意。捐赠不会解锁额外功能，谢谢你！',
);

class _QrSheet extends StatefulWidget {
  const _QrSheet({required this.qr, required this.onSave});

  final _QrCode qr;
  final Future<bool> Function() onSave;

  @override
  State<_QrSheet> createState() => _QrSheetState();
}

class _QrSheetState extends State<_QrSheet> {
  static const _howTo = '用微信扫一扫；如果就在这台手机上，先保存，再到微信「扫一扫」里从相册选图';

  bool _saving = false;
  String _hint = _howTo;

  Future<void> _save() async {
    if (_saving) return;
    setState(() => _saving = true);
    final saved = await widget.onSave();
    if (!mounted) return;
    setState(() {
      _saving = false;
      _hint = saved ? '已存到相册，打开微信「扫一扫」，从相册里选这张图' : '没能存到相册，请截屏后在微信「扫一扫」里选图';
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            widget.qr.title,
            style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800, color: c.text),
          ),
          const SizedBox(height: 4),
          Text(
            widget.qr.note,
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: c.text2),
          ),
          const SizedBox(height: 14),
          // 深色主题下也垫白底，保证扫得出来。
          Container(
            padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(18),
              border: Border.all(color: c.border),
            ),
            child: Image.asset(widget.qr.asset, width: 240, height: 240, semanticLabel: '${widget.qr.title}的微信二维码'),
          ),
          const SizedBox(height: 12),
          Text(
            _hint,
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 11, height: 1.5, fontWeight: FontWeight.w600, color: c.text2),
          ),
          const SizedBox(height: 14),
          CandyPillButton(
            key: const ValueKey('about-save-qr'),
            label: _saving ? '正在保存…' : '保存到相册',
            height: 40,
            padding: const EdgeInsets.symmetric(horizontal: 22),
            onTap: _save,
          ),
        ],
      ),
    );
  }
}

class _Hero extends StatelessWidget {
  const _Hero({required this.info, required this.onCopyVersion});

  final AppInfo info;
  final VoidCallback onCopyVersion;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Container(
      padding: const EdgeInsets.fromLTRB(16, 20, 16, 16),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(20),
        gradient: LinearGradient(begin: Alignment.topLeft, end: Alignment.bottomRight, colors: [c.pTint, c.pTint2]),
        border: Border.all(color: c.pLine),
      ),
      child: Column(
        children: [
          const ChengtuanLogo(size: 76),
          const SizedBox(height: 10),
          Text(
            '橙团记账',
            style: TextStyle(fontSize: 20, fontWeight: FontWeight.w800, color: c.text),
          ),
          const SizedBox(height: 4),
          Text(
            '把每一笔小日子，都收进圆滚滚的罐子里',
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: c.text2),
          ),
          const SizedBox(height: 10),
          Material(
            color: c.surface,
            shape: StadiumBorder(side: BorderSide(color: c.pLine)),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              key: const ValueKey('about-version'),
              onTap: onCopyVersion,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      info.fullLabel,
                      style: TextStyle(fontSize: 11, fontWeight: FontWeight.w800, color: c.text),
                    ),
                    const SizedBox(width: 6),
                    Icon(Icons.copy_rounded, size: 12, color: c.text2),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _DataFacts extends StatelessWidget {
  const _DataFacts();

  static const _facts = [
    (Icons.smartphone_rounded, '账本存在这台手机上。用服务器同步后，才会传到你登录的那台服务器。'),
    (Icons.image_search_rounded, '截图先在手机上认成文字。认不出来时，可能会传到你登录的服务器再认一次，图片不会发给 AI。'),
    (Icons.visibility_off_outlined, '发给 AI 之前，会遮住手机号、订单号、收货信息这些记账用不到的内容，家人名字和打车地点换成代号。这是按规则识别的，可能有遗漏；买了什么、花了多少会照常发送。'),
    (Icons.bar_chart_rounded, '橙团没有广告，也不收集你的使用数据。截图认字全在手机上完成，不联网。只有配对扫码用的 Google ML Kit 会向 Google 发送设备型号、用时这类统计，不含画面内容。'),
  ];

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 4),
      child: Column(
        children: [
          for (final (icon, text) in _facts)
            Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(icon, size: 16, color: c.primary),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      text,
                      style: TextStyle(fontSize: 11, height: 1.5, fontWeight: FontWeight.w600, color: c.text),
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}
