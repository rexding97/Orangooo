import 'package:material_ui/material_ui.dart';

import '../theme/app_colors.dart';
import '../theme/app_tints.dart';
import 'candy_widgets.dart';

/// 底部单选弹层：点一项就返回，取消返回 null。
Future<T?> showOptionSheet<T>(
  BuildContext context, {
  required String title,
  required List<T> options,
  required String Function(T) keyOf,
  required String Function(T) labelOf,
  String Function(T)? subtitleOf,
  Widget Function(T, AppColors)? leadingOf,
  bool Function(T)? selected,
}) {
  return showCandySheet<T>(
    context,
    builder: (ctx) {
      final c = ctx.colors;
      return ConstrainedBox(
        constraints: const BoxConstraints(maxHeight: 460),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(4, 0, 4, 8),
              child: Text(
                title,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w800,
                  color: c.text,
                ),
              ),
            ),
            Flexible(
              child: ListView(
                shrinkWrap: true,
                children: [
                  for (final opt in options)
                    InkWell(
                      key: ValueKey(keyOf(opt)),
                      onTap: () => Navigator.of(ctx).pop(opt),
                      borderRadius: BorderRadius.circular(12),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          vertical: 9,
                          horizontal: 6,
                        ),
                        child: Row(
                          children: [
                            if (leadingOf != null) ...[
                              leadingOf(opt, c),
                              const SizedBox(width: 8),
                            ],
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    labelOf(opt),
                                    style: TextStyle(
                                      fontSize: 12.5,
                                      fontWeight: FontWeight.w700,
                                      color: c.text,
                                    ),
                                  ),
                                  if (subtitleOf != null &&
                                      subtitleOf(opt).isNotEmpty) ...[
                                    const SizedBox(height: 1),
                                    Text(
                                      subtitleOf(opt),
                                      style: TextStyle(
                                        fontSize: 9.5,
                                        fontWeight: FontWeight.w600,
                                        color: c.text2,
                                      ),
                                    ),
                                  ],
                                ],
                              ),
                            ),
                            if (selected?.call(opt) ?? false)
                              Icon(
                                Icons.check_rounded,
                                size: 18,
                                color: c.pInk,
                              ),
                          ],
                        ),
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(height: 6),
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: Text(
                '取消',
                style: TextStyle(color: c.text2, fontWeight: FontWeight.w700),
              ),
            ),
          ],
        ),
      );
    },
  );
}
