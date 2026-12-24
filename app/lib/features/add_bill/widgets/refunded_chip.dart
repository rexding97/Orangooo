import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/theme/app_colors.dart';
import '../../../core/theme/app_tints.dart';
import '../../../core/utils/money.dart';
import '../../../core/widgets/candy_widgets.dart';

/// 新账单里「已经退了多少」：AI 从截图认出来的，保存时自动记一笔退款。点一下可以改或去掉。
class RefundedChip extends StatelessWidget {
  const RefundedChip({
    super.key,
    required this.amountCents,
    required this.refundedCents,
    required this.onChanged,
  });

  /// 退款前的实付金额。
  final int amountCents;
  final int refundedCents;
  final ValueChanged<int> onChanged;

  Future<void> _edit(BuildContext context) async {
    final ctrl = TextEditingController(text: refundedCents > 0 ? formatCents(refundedCents) : '');
    final result = await showDialog<int>(
      context: context,
      builder: (ctx) {
        final c = ctx.colors;
        void submit() {
          final cents = ctrl.text.trim().isEmpty ? 0 : parseYuanToCents(ctrl.text);
          if (cents == null || cents < 0) {
            showAppSnack(ctx, '请输入正确的退款金额');
          } else if (cents > amountCents) {
            showAppSnack(ctx, '退款不能超过实付 ${formatCents(amountCents, withSymbol: true)}');
          } else {
            Navigator.of(ctx).pop(cents);
          }
        }

        return AlertDialog(
          backgroundColor: c.surface,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
          title: Text(
            '已经退了多少？',
            style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: c.text),
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              TextField(
                key: const ValueKey('refunded-field'),
                controller: ctrl,
                autofocus: true,
                keyboardType: const TextInputType.numberWithOptions(decimal: true),
                inputFormatters: [FilteringTextInputFormatter.allow(RegExp(r'^\d{0,7}(\.\d{0,2})?'))],
                decoration: const InputDecoration(prefixText: '¥ ', hintText: '0.00'),
                onSubmitted: (_) => submit(),
              ),
              const SizedBox(height: 8),
              Text(
                '实付 ${formatCents(amountCents, withSymbol: true)} 保持不变，保存时会另记一笔退款，按净额统计。',
                style: TextStyle(fontSize: 11.5, color: c.text2, height: 1.5),
              ),
            ],
          ),
          actions: [
            if (refundedCents > 0)
              TextButton(
                key: const ValueKey('refunded-clear'),
                onPressed: () => Navigator.of(ctx).pop(0),
                child: Text('没有退款', style: TextStyle(color: c.dangerInk)),
              ),
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: Text('取消', style: TextStyle(color: c.text2)),
            ),
            TextButton(
              key: const ValueKey('refunded-ok'),
              onPressed: submit,
              child: Text('确定', style: TextStyle(color: c.pInk, fontWeight: FontWeight.w800)),
            ),
          ],
        );
      },
    );
    if (result != null) onChanged(result);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final has = refundedCents > 0;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Center(
        child: GestureDetector(
          key: const ValueKey('refunded-chip'),
          behavior: HitTestBehavior.opaque,
          onTap: () => _edit(context),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
            decoration: BoxDecoration(
              color: has ? c.dangerTint : c.surface2,
              borderRadius: BorderRadius.circular(999),
              border: Border.all(color: has ? c.dangerInk.withValues(alpha: 0.25) : c.border),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.undo_rounded, size: 12, color: has ? c.dangerInk : c.text2),
                const SizedBox(width: 4),
                Text(
                  has
                      ? '已退款 ${formatCents(refundedCents, withSymbol: true)} · 净支出 ${formatCents(amountCents - refundedCents, withSymbol: true)}'
                      : '这笔已经退过款',
                  style: TextStyle(
                    fontSize: 10.5,
                    fontWeight: has ? FontWeight.w800 : FontWeight.w700,
                    color: has ? c.dangerInk : c.text2,
                  ),
                ),
                if (has) ...[
                  const SizedBox(width: 4),
                  Icon(Icons.edit_outlined, size: 11, color: c.dangerInk),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}
