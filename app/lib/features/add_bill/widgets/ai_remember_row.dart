import 'package:material_ui/material_ui.dart';

import '../../../core/theme/app_colors.dart';
import '../../../core/theme/app_tints.dart';

/// 「记住这家店」勾选行：确认页和多笔结果页共用，默认不勾。
class AiRememberRow extends StatelessWidget {
  const AiRememberRow({
    super.key,
    required this.name,
    required this.as,
    required this.value,
    required this.onChanged,
  });

  final String name;

  /// 会记成什么，例如「奶茶 · 微信支付」。
  final String as;
  final bool value;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) => CheckRow(
    '记住「$name」${as.isEmpty ? '' : '：$as'}',
    value: value,
    onChanged: onChanged,
  );
}

/// 确认页上的一行勾选。[onChanged] 为空时不能点。
class CheckRow extends StatelessWidget {
  const CheckRow(this.text, {super.key, required this.value, required this.onChanged});

  final String text;
  final bool value;
  final ValueChanged<bool>? onChanged;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Semantics(
      checked: value,
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: onChanged == null ? null : () => onChanged!(!value),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 9),
          child: Row(
            children: [
              Icon(
                value ? Icons.check_box_rounded : Icons.check_box_outline_blank_rounded,
                size: 19,
                color: value ? c.pInk : c.text2,
              ),
              const SizedBox(width: 7),
              Expanded(
                child: Text(
                  text,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w700,
                    color: value ? c.pInk : c.text2,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
