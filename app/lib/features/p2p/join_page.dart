import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mobile_scanner/mobile_scanner.dart';

import '../../core/router/app_router.dart';
import '../../core/theme/app_colors.dart';
import '../../core/widgets/candy_widgets.dart';
import '../../data/ledgers/ledger_providers.dart';
import '../../p2p/p2p_contracts.dart';
import '../ledgers/ledger_widgets.dart';
import 'pairing_view.dart';

enum ScanProblem { noPermission, unavailable }

typedef QrScannerBuilder =
    Widget Function({
      required ValueChanged<String> onCode,
      required Widget Function(ScanProblem problem) onProblem,
    });

/// 取景框；测试里换成假的，不碰相机。
final qrScannerBuilderProvider = Provider<QrScannerBuilder>(
  (ref) =>
      ({required onCode, required onProblem}) => MobileScanner(
        onDetect: (capture) {
          for (final barcode in capture.barcodes) {
            final text = barcode.rawValue;
            if (text != null && text.isNotEmpty) return onCode(text);
          }
        },
        errorBuilder: (_, error) => onProblem(
          error.errorCode == MobileScannerErrorCode.permissionDenied
              ? ScanProblem.noPermission
              : ScanProblem.unavailable,
        ),
      ),
);

/// 扫码加入别人的直连账本；会新建一本账，不碰已有的。
class JoinPage extends ConsumerStatefulWidget {
  const JoinPage({super.key});

  @override
  ConsumerState<JoinPage> createState() => _JoinPageState();
}

class _JoinPageState extends ConsumerState<JoinPage> {
  PairingSession? _session;
  bool _joining = false;
  bool _opening = false;
  String? _error;

  /// 刚扫过、内容不对的码；镜头还对着它时不反复提示。
  String? _badCode;

  @override
  void dispose() {
    _drop();
    super.dispose();
  }

  void _drop() {
    final session = _session;
    _session = null;
    if (session == null) return;
    session.removeListener(_changed);
    if (pairingCancelable(session.status.step)) unawaited(session.cancel().catchError((_) {}));
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  Future<void> _onCode(String text) async {
    if (_joining || _session != null || _error != null || text == _badCode) return;
    setState(() {
      _joining = true;
      _badCode = null;
    });
    try {
      final session = await ref.read(p2pNodeServiceProvider).join(text);
      if (!mounted) {
        unawaited(session.cancel().catchError((_) {}));
        return;
      }
      session.addListener(_changed);
      _session = session;
    } on FormatException {
      _badCode = text;
    } catch (e) {
      _error = friendlyError(e, '没能加入，请让对方重新生成二维码再试。');
    } finally {
      if (mounted) setState(() => _joining = false);
    }
  }

  void _restart() => setState(() {
    _drop();
    _error = null;
    _badCode = null;
  });

  Future<void> _openLedger(String localId) async {
    if (_opening) return;
    setState(() => _opening = true);
    try {
      await ref.read(ledgerManagerProvider).activate(localId);
      if (mounted) context.go(AppRoutes.home);
    } catch (e) {
      if (mounted) showAppSnack(context, friendlyError(e, '没能打开，请到「我的账本」里再试。'));
    } finally {
      if (mounted) setState(() => _opening = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final session = _session;
    return LedgerPageShell(
      title: '扫码加入',
      children: _error != null
          ? [_failed(_error!)]
          : _joining
          ? const [ProgressBlock(title: '正在读取二维码…')]
          : session == null
          ? _scanner()
          : _pairing(session),
    );
  }

  List<Widget> _scanner() {
    final build = ref.watch(qrScannerBuilderProvider);
    return [
      const BodyText('在对方手机上打开：我的 › 设备 › 添加设备，然后扫对方屏幕上的二维码。'),
      const SizedBox(height: 12),
      ClipRRect(
        borderRadius: BorderRadius.circular(18),
        child: AspectRatio(
          aspectRatio: 1,
          child: build(onCode: _onCode, onProblem: (problem) => _ScanProblemView(problem)),
        ),
      ),
      if (_badCode != null) ...[
        const SizedBox(height: 10),
        const NoticeBox('这不是橙团记账的配对二维码，请扫对方「添加设备」页面上的码。', tone: NoticeTone.warning),
      ],
      const SizedBox(height: 12),
      const NoticeBox('加入后会多出一本账，你原来的账本不受影响。两台手机连同一个 Wi-Fi 时最容易成功。'),
    ];
  }

  List<Widget> _pairing(PairingSession session) {
    final status = session.status;
    final name = status.remoteName?.trim().isNotEmpty ?? false ? '「${status.remoteName!.trim()}」' : '对方';
    return switch (status.step) {
      PairingStep.waitingScan || PairingStep.connecting => [
        ProgressBlock(title: '正在连接$name…', text: '两台手机都先不要离开这个页面。'),
        const SizedBox(height: 10),
        PageButton(label: '取消', onTap: _restart),
      ],
      PairingStep.confirmCode => [
        LedgerCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const CardTitle('核对数字'),
              const SizedBox(height: 6),
              BodyText('请核对两台手机上的数字。完全一样，就请$name点「同意」；不一样请取消。'),
              const SizedBox(height: 12),
              PairingCode(status.code ?? ''),
            ],
          ),
        ),
        const SizedBox(height: 12),
        PageButton(key: const ValueKey('join-cancel'), label: '取消', onTap: _restart),
      ],
      PairingStep.syncing => [
        PairingSyncing(status, text: '传完之前不能在这本账里记账。可以离开这个页面，中途断了，下次连上会接着传。'),
      ],
      PairingStep.done => [
        StatusBlock(
          icon: Icons.check_circle_outline_rounded,
          color: context.colors.success,
          title: '已加入',
          text: '这本账已经在「我的账本」里了。',
          children: [
            if (session.joinedLedgerId case final id?)
              PageButton(
                key: const ValueKey('join-open'),
                label: _opening ? '正在打开…' : '打开这本账',
                primary: true,
                onTap: _opening ? null : () => _openLedger(id),
              ),
            PageButton(label: '以后再说', onTap: () => leavePage(context)),
          ],
        ),
      ],
      PairingStep.failed => [_failed(pairingErrorText(status))],
    };
  }

  Widget _failed(String text) => StatusBlock(
    icon: Icons.error_outline_rounded,
    color: context.colors.danger,
    title: '没有加入成功',
    text: text,
    children: [
      PageButton(key: const ValueKey('join-retry'), label: '重新扫码', primary: true, onTap: _restart),
    ],
  );
}

class _ScanProblemView extends StatelessWidget {
  const _ScanProblemView(this.problem);

  final ScanProblem problem;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return ColoredBox(
      color: c.surface2,
      child: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.no_photography_outlined, size: 36, color: c.text2),
              const SizedBox(height: 10),
              CardTitle(problem == ScanProblem.noPermission ? '没有相机权限' : '相机打不开'),
              const SizedBox(height: 6),
              BodyText(
                problem == ScanProblem.noPermission
                    ? '请到手机的「设置 › 应用 › 橙团记账 › 权限」允许使用相机，再回到这里。'
                    : '请关掉其他正在用相机的 App，返回后再进来试一次。',
              ),
            ],
          ),
        ),
      ),
    );
  }
}
