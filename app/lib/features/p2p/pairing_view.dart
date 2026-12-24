import 'package:material_ui/material_ui.dart';

import '../../core/theme/app_colors.dart';
import '../../core/theme/app_tints.dart';
import '../../p2p/p2p_contracts.dart';
import '../ledgers/ledger_widgets.dart';

// 添加设备和扫码加入共用的配对过程。

/// 账本已经开始传了，离开页面也要继续；在这之前离开就取消。
bool pairingCancelable(PairingStep step) => switch (step) {
  PairingStep.waitingScan || PairingStep.connecting || PairingStep.confirmCode => true,
  PairingStep.syncing || PairingStep.done || PairingStep.failed => false,
};

String pairingErrorText(PairingStatus status) =>
    status.message ?? status.error?.text ?? '配对没有完成，请重试。';

/// 两台手机上都显示的 6 位校验码。
class PairingCode extends StatelessWidget {
  const PairingCode(this.code, {super.key});

  final String code;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final digits = code.length == 6 ? '${code.substring(0, 3)} ${code.substring(3)}' : code;
    return Semantics(
      label: '校验码 ${code.split('').join(' ')}',
      excludeSemantics: true,
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.symmetric(vertical: 16, horizontal: 12),
        decoration: BoxDecoration(
          color: c.pTint,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: c.pLine),
        ),
        // 大字体下也保持一行，方便两边对着看。
        child: FittedBox(
          fit: BoxFit.scaleDown,
          child: Text(
            digits,
            key: const ValueKey('pairing-code'),
            style: TextStyle(fontSize: 36, fontWeight: FontWeight.w900, letterSpacing: 4, color: c.pInk),
          ),
        ),
      ),
    );
  }
}

class PairingSyncing extends StatelessWidget {
  const PairingSyncing(this.status, {super.key, required this.text});

  final PairingStatus status;
  final String text;

  @override
  Widget build(BuildContext context) =>
      ProgressBlock(title: '正在传账本…', done: status.done, total: status.total, text: text);
}
